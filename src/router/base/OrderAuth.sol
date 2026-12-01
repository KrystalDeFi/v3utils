// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.0;
pragma abicoder v2;

import {SignatureValidator} from "@krystal/util-contracts/contracts/SignatureValidator.sol";
import {IRouterErrors} from "../IRouterErrors.sol";
import {OrderV6, OrderHashV6, OrderV6Enums} from "../order/OrderV6.sol";

/// @notice The router's own order bookkeeping: EIP-712 digest, cancel / nonce / one-shot state and the checks that
/// read them. Router-own storage: delegatecalled code never writes it.
abstract contract OrderAuth is IRouterErrors {
    bytes32 internal constant DOMAIN_TYPE_HASH =
        keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)");

    /// @notice EIP-712 domain separator of signed orders (name "V3UtilsRouter", version "1", this router).
    bytes32 public immutable DOMAIN_SEPARATOR;

    mapping(bytes32 => bool) private _cancelledOrder;
    mapping(bytes32 => bool) private _orderUsed;
    mapping(address => uint256) private _minNonce;
    address internal _orderValidator;

    event OrderValidatorSet(address validator);
    event NoncesInvalidated(address indexed account, uint256 newMinNonce);
    event OrderExecuted(address indexed account, bytes32 indexed digest, address nfpm, uint256 tokenId, uint8 action);

    constructor() {
        DOMAIN_SEPARATOR = keccak256(
            abi.encode(DOMAIN_TYPE_HASH, keccak256("V3UtilsRouter"), keccak256("1"), block.chainid, address(this))
        );
    }

    /// @dev Chain, NFPM, expiry and nonce, then `account`'s signature, not cancelled, one-shot not yet used. `oneShot`: the
    /// order runs once (mark it after a successful run).
    function _authorize(address account, address nfpm, bytes calldata order, bytes calldata signature)
        internal
        view
        returns (bytes32 digest, bool oneShot)
    {
        OrderV6 memory o = abi.decode(order, (OrderV6));
        if (o.chainId != int64(int256(block.chainid))) revert WrongChainId();
        if (o.nfpmAddress != nfpm) revert WrongPositionManager();
        if (o.expiration != 0 && block.timestamp > o.expiration) revert OrderExpired();
        if (o.nonce < _minNonce[account]) revert InvalidNonce();
        digest = _digest(o);
        if (!SignatureValidator.isValidSignatureNow(account, digest, signature)) revert InvalidSignature();
        bytes32 key = _key(account, digest);
        if (_cancelledOrder[key]) revert OrderCancelled();
        if (_orderUsed[key]) revert OrderUsed(); // only one-shot orders are ever marked
        oneShot = _isOneShot(o);
    }

    /// @dev Rebalance without `recurring`, auto-exit and range order run once; compound, harvest and recurring
    /// rebalance are reusable.
    function _isOneShot(OrderV6 memory o) internal pure returns (bool) {
        uint8 t = o.orderType;
        return (t == OrderV6Enums.ORDER_REBALANCE && !o.config.rebalanceConfig.recurring)
            || t == OrderV6Enums.ORDER_AUTO_EXIT || t == OrderV6Enums.ORDER_RANGE_ORDER;
    }

    function _markUsed(address account, bytes32 digest) internal {
        _orderUsed[_key(account, digest)] = true;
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
