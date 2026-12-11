// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.0;
pragma abicoder v2;

import {SignatureValidator} from "@krystal/util-contracts/contracts/SignatureValidator.sol";
import {IRouterErrors} from "../IRouterErrors.sol";
import {OrderV6, OrderHashV6, OrderV6Enums} from "../order/OrderV6.sol";
import {AutoAction} from "../RouterTypes.sol";
import {RouterStorage} from "../RouterStorage.sol";

/// @notice The router's own order bookkeeping: EIP-712 digest, cancel / nonce / one-shot state, position lineage and
/// per-type supersede, and the checks that read them. Router-own storage: delegatecalled code never writes it.
abstract contract OrderAuth is IRouterErrors {
    bytes32 internal constant DOMAIN_TYPE_HASH =
        keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)");

    /// @notice EIP-712 domain separator of signed orders (name "V3UtilsRouter", version "1", this router).
    bytes32 public immutable DOMAIN_SEPARATOR;

    mapping(bytes32 => bool) private _cancelledOrder;
    mapping(bytes32 => bool) private _orderUsed;
    mapping(address => uint256) private _minNonce;
    address internal _orderValidator;

    /// @dev Where a position sits in a recurring rebalance chain. Unset (`seq == 0`) means root = the position itself.
    struct Link {
        uint224 root;
        uint32 seq;
    }

    /// @dev keccak256(abi.encode(account, nfpm, tokenId)) -> link. Written for the positions a rebalance through the
    /// router mints (automated, or the account's own `adjustRange`), so the chain a signed order covers is exactly
    /// what the router itself produced for that account.
    mapping(bytes32 => Link) private _link;
    /// @dev keccak256(abi.encode(account, nfpm, root, orderType, recurringOnly)) -> (seq << 64 | signatureTime) of the
    /// newest order of that type that ran on the chain (`recurringOnly`: the newest recurring rebalance that ran). An
    /// order older than its slot, in (seq, signatureTime) order, is superseded. A recurring rebalance reads the
    /// recurring slot, so a newer one-shot rebalance does not end it: lp-auto-txn keeps one recurring and up to three
    /// one-shot rebalances per position and carries the recurring one over whatever rebalance ran. Every other order
    /// reads the all-orders slot.
    mapping(bytes32 => uint96) private _latest;
    /// @dev Same key as `_link`: the position was already rebalanced into a linked child. A chain never forks (spec
    /// 11-25 §6.3), so it links no second one.
    mapping(bytes32 => bool) private _hasChild;

    event OrderValidatorSet(address validator);
    event NoncesInvalidated(address indexed account, uint256 newMinNonce);
    event PositionLinked(
        address indexed account, address indexed nfpm, uint256 oldTokenId, uint256 newTokenId, uint256 root, uint32 seq
    );
    event OrderExecuted(address indexed account, bytes32 indexed digest, address nfpm, uint256 tokenId, uint8 action);

    constructor() {
        DOMAIN_SEPARATOR = keccak256(
            abi.encode(DOMAIN_TYPE_HASH, keccak256("V3UtilsRouter"), keccak256("1"), block.chainid, address(this))
        );
    }

    /// @dev Chain, account, NFPM, expiry and nonce, then `account`'s signature, not cancelled, one-shot not yet used;
    /// then that `tokenId` is in the lineage of the order's position and the order is not superseded.
    function _authorize(address account, address nfpm, uint256 tokenId, bytes calldata order, bytes calldata signature)
        internal
        view
        returns (bytes32 digest)
    {
        OrderV6 memory o = abi.decode(order, (OrderV6));
        if (o.chainId != int64(int256(block.chainid))) revert WrongChainId();
        if (o.account != account) revert WrongAccount();
        if (o.nfpmAddress != nfpm) revert WrongPositionManager();
        if (o.expiration != 0 && block.timestamp > o.expiration) revert OrderExpired();
        if (o.nonce < _minNonce[account]) revert InvalidNonce();
        digest = _digest(o);
        if (!SignatureValidator.isValidSignatureNow(account, digest, signature)) revert InvalidSignature();
        bytes32 key = _key(account, digest);
        if (_cancelledOrder[key]) revert OrderCancelled();
        if (_orderUsed[key]) revert OrderUsed(); // only one-shot orders are ever marked
        _checkLineage(account, nfpm, tokenId, o);
    }

    /// @dev `Q = o.tokenId` must be `tokenId` or an ancestor of it in `account`'s chain, and no newer order of the same
    /// type on the chain may have run.
    function _checkLineage(address account, address nfpm, uint256 tokenId, OrderV6 memory o) private view {
        (uint256 root, uint32 seq) = _lineage(account, nfpm, tokenId);
        (uint256 qRoot, uint32 qSeq) = _lineage(account, nfpm, o.tokenId);
        if (qRoot != root || qSeq > seq) revert NotInLineage();
        if (_pack(qSeq, o.signatureTime) < _latest[_latestKey(account, nfpm, root, o.orderType, _isRecurring(o))]) {
            revert OrderSuperseded();
        }
    }

    /// @dev After a successful flow: marks a one-shot order used, records `o` as the newest of its type (and, for a
    /// recurring rebalance, the newest recurring one), and links the position an `adjustRange` minted
    /// (`mintedTokenId`, cleared here) into `tokenId`'s chain.
    function _finish(address account, address nfpm, uint256 tokenId, uint8 action, bytes calldata order, bytes32 digest)
        internal
    {
        OrderV6 memory o = abi.decode(order, (OrderV6));
        if (_isOneShot(o)) _orderUsed[_key(account, digest)] = true;
        (uint256 root, uint32 seq) = _lineage(account, nfpm, tokenId);
        (, uint32 qSeq) = _lineage(account, nfpm, o.tokenId);
        uint96 packed = _pack(qSeq, o.signatureTime);
        _raise(_latestKey(account, nfpm, root, o.orderType, false), packed);
        if (_isRecurring(o)) _raise(_latestKey(account, nfpm, root, o.orderType, true), packed);
        _linkMinted(account, nfpm, tokenId, action, root, seq);
    }

    function _linkMinted(address account, address nfpm, uint256 tokenId, uint8 action, uint256 root, uint32 seq)
        private
    {
        RouterStorage.Layout storage s = RouterStorage.layout();
        uint256 minted = s.mintedTokenId;
        if (minted == 0) return;
        s.mintedTokenId = 0;
        if (action != uint8(AutoAction.AUTO_ADJUST)) return;
        if (root > type(uint224).max) revert TokenIdTooLarge();
        if (_hasChild[_linkKey(account, nfpm, tokenId)]) revert AlreadyRebalanced();
        _writeLink(account, nfpm, tokenId, minted, root, seq);
    }

    /// @dev After a user's own flow (`execute`, so `account` is the caller): links the position its `adjustRange`
    /// minted into `account`'s chain of the position it replaced, exactly as an automated rebalance does, so the
    /// recurring orders keep following the position (lp-auto-txn copies them on the flow's event, as it did for
    /// V3Utils' manual `ChangeRange`). Clears the mint record and returns what was minted (`minted == 0`: nothing).
    /// A root too large to link, or a position that already has a linked child, is skipped rather than reverted:
    /// bookkeeping never blocks a user's own action (the minted position starts a chain of its own).
    function _linkUserMint(address account) internal returns (address nfpm, uint256 minted) {
        RouterStorage.Layout storage s = RouterStorage.layout();
        minted = s.mintedTokenId;
        if (minted == 0) return (address(0), 0);
        nfpm = s.mintedFromNfpm;
        uint256 from = s.mintedFromTokenId;
        s.mintedTokenId = 0;
        s.mintedFromNfpm = address(0);
        s.mintedFromTokenId = 0;
        (uint256 root, uint32 seq) = _lineage(account, nfpm, from);
        if (root <= type(uint224).max && !_hasChild[_linkKey(account, nfpm, from)]) {
            _writeLink(account, nfpm, from, minted, root, seq);
        }
    }

    function _writeLink(address account, address nfpm, uint256 from, uint256 minted, uint256 root, uint32 seq) private {
        seq += 1;
        _hasChild[_linkKey(account, nfpm, from)] = true;
        // forge-lint: disable-next-line(unsafe-typecast)
        _link[_linkKey(account, nfpm, minted)] = Link(uint224(root), seq);
        emit PositionLinked(account, nfpm, from, minted, root, seq);
    }

    function _lineage(address account, address nfpm, uint256 tokenId) internal view returns (uint256 root, uint32 seq) {
        Link storage l = _link[_linkKey(account, nfpm, tokenId)];
        if (l.seq == 0) return (tokenId, 0);
        return (l.root, l.seq);
    }

    function _pack(uint32 seq, uint64 signatureTime) private pure returns (uint96) {
        return (uint96(seq) << 64) | signatureTime;
    }

    function _linkKey(address account, address nfpm, uint256 tokenId) private pure returns (bytes32) {
        return keccak256(abi.encode(account, nfpm, tokenId));
    }

    function _raise(bytes32 key, uint96 packed) private {
        if (packed > _latest[key]) _latest[key] = packed;
    }

    function _latestKey(address account, address nfpm, uint256 root, uint8 orderType, bool recurringOnly)
        private
        pure
        returns (bytes32)
    {
        return keccak256(abi.encode(account, nfpm, root, orderType, recurringOnly));
    }

    function _isRecurring(OrderV6 memory o) private pure returns (bool) {
        return o.orderType == OrderV6Enums.ORDER_REBALANCE && o.config.rebalanceConfig.recurring;
    }

    /// @dev Rebalance without `recurring`, auto-exit and range order run once; compound, harvest and recurring
    /// rebalance are reusable.
    function _isOneShot(OrderV6 memory o) internal pure returns (bool) {
        uint8 t = o.orderType;
        return (t == OrderV6Enums.ORDER_REBALANCE && !o.config.rebalanceConfig.recurring)
            || t == OrderV6Enums.ORDER_AUTO_EXIT || t == OrderV6Enums.ORDER_RANGE_ORDER;
    }

    function _cancel(address account, bytes32 digest) internal {
        _cancelledOrder[_key(account, digest)] = true;
    }

    function _digest(OrderV6 memory o) internal view returns (bytes32) {
        return keccak256(abi.encodePacked("\x19\x01", DOMAIN_SEPARATOR, OrderHashV6.hash(o)));
    }

    /// @dev Keyed on the digest (not the signature bytes, which can be re-encoded) and scoped per actor.
    function _key(address actor, bytes32 digest) internal pure returns (bytes32) {
        return keccak256(abi.encode(actor, digest));
    }

    /// @notice EIP-712 digest of an abi-encoded `OrderV6`.
    function hashOrder(bytes calldata order) external view returns (bytes32) {
        return _digest(abi.decode(order, (OrderV6)));
    }

    function isOrderCancelled(address actor, bytes32 hash) external view returns (bool) {
        return _cancelledOrder[_key(actor, hash)];
    }

    function isOrderUsed(address account, bytes32 digest) external view returns (bool) {
        return _orderUsed[_key(account, digest)];
    }

    /// @notice `tokenId`'s root and distance from it in `account`'s recurring rebalance chain: (tokenId, 0) unless an
    /// `adjustRange` through the router (automated, or `account`'s own) minted it.
    function lineage(address account, address nfpm, uint256 tokenId) external view returns (uint256, uint32) {
        return _lineage(account, nfpm, tokenId);
    }

    function minNonce(address account) external view returns (uint256) {
        return _minNonce[account];
    }

    function orderValidator() external view returns (address) {
        return _orderValidator;
    }

    /// @notice Voids every order of the caller with a nonce below `newMinNonce`.
    function invalidateNonces(uint256 newMinNonce) external {
        if (newMinNonce <= _minNonce[msg.sender]) revert InvalidNonce();
        _minNonce[msg.sender] = newMinNonce;
        emit NoncesInvalidated(msg.sender, newMinNonce);
    }
}
