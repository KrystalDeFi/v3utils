// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.0;

import "@openzeppelin/contracts/access/AccessControl.sol";
import "@openzeppelin/contracts/security/Pausable.sol";
import "@openzeppelin/contracts/security/ReentrancyGuard.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "@openzeppelin/contracts/token/ERC721/IERC721.sol";
import "@openzeppelin/contracts/token/ERC721/IERC721Receiver.sol";
import {SignatureValidator} from "@krystal/util-contracts/contracts/SignatureValidator.sol";
import {FeeType, PoolKey, Position, PositionView} from "./RouterTypes.sol";
import {OrderAuth} from "./base/OrderAuth.sol";
import {IAdapter} from "./interfaces/IAdapter.sol";
import {IOrderValidator} from "./interfaces/IOrderValidator.sol";
import {RouterStorage} from "./RouterStorage.sol";
import {IRouterErrors} from "./IRouterErrors.sol";
import {IFarm} from "./interfaces/IFarm.sol";
import {OrderV6, OrderV6Enums} from "./order/OrderV6.sol";

/// @notice Fixed (non-upgradeable) entry point for every v3-style position, staked or not; it is the address users
/// approve on NFPMs and farms. Flows run in modules chosen by selector, by DELEGATECALL, through three entry points:
/// `execute` (users; msg.sender is the account), `onERC721Received` (users, without an approval: they send the NFT with
/// the flow as `data`) and `executeAutomation` (operator, under a signed order). Modules
/// delegatecall a per-NFPM adapter and an optional per-NFPM farm. Roles, pause, reentrancy, order checks, cancel,
/// rescue and the NFT receive guard live here.
/// @dev Shared config and flow state is in the `RouterStorage` slot. The router's own storage (roles, pause,
/// reentrancy, cancelled and used orders, minNonce, the order validator, position lineage and supersede state) is
/// never written by delegatecalled code, which declares no storage.
///
/// Roles: DEFAULT_ADMIN_ROLE administers roles; ADMIN_ROLE sets registries and config, pauses and locks;
/// OPERATOR_ROLE runs signed orders; WITHDRAWER_ROLE rescues stray assets.
/// @custom:security ADMIN_ROLE has custody-level power over every approving user's positions until `lock()`, and
/// DEFAULT_ADMIN_ROLE can grant itself ADMIN_ROLE, so it carries the same power; hold both behind a timelock.
/// Until `lock()`, the same power covers the swappable `OrderValidator` (a bad one can wave runs through), the
/// registries and `setFeeTaker`. Under `lock()` an automated run is bound to the signed order: lineage and supersede
/// decide which order applies, the validator checks its params and trigger, and recurring rebalances are spaced by the
/// order's `timeBuffer` (capped). Prices are not checked on-chain: swap prices and slippage are the operator's.
/// A signed v6 order is checked for chain, NFPM, expiry, nonce, signature, cancel and one-shot use here; the action,
/// tokenId and actionData are checked against it by the staticcalled `OrderValidator`.
contract V3UtilsRouter is AccessControl, Pausable, ReentrancyGuard, IERC721Receiver, OrderAuth {
    using SafeERC20 for IERC20;

    bytes32 public constant ADMIN_ROLE = keccak256("ADMIN_ROLE");
    bytes32 public constant OPERATOR_ROLE = keccak256("OPERATOR_ROLE");
    bytes32 public constant WITHDRAWER_ROLE = keccak256("WITHDRAWER_ROLE");
    /// @dev The only address allowed to call `initialize`. A constructor argument, so it is part of the CREATE2 address:
    /// anyone can replay the deployment on another chain, but only `initializer` can ever set that router up.
    address private immutable _initializer;

    /// @dev 12 h, lp-auto-txn's `maxTimeBuffer`: the most a recurring rebalance's `timeBuffer` spaces its runs.
    uint64 public constant MAX_TIME_BUFFER = 43200;

    bool private _initialized;

    /// @dev keccak256(abi.encode(account, nfpm, root)) -> time of the last recurring rebalance on that chain.
    mapping(bytes32 => uint64) private _lastRunAt;

    event ModuleSet(bytes4 indexed selector, address module);
    event AdapterSet(address indexed nfpm, address adapter);
    event FarmSet(address indexed nfpm, address farm);
    event AutoSelectorSet(uint8 indexed action, bytes4 selector);
    event SwapRouterSet(address swapRouter);
    event FeeTakerSet(address feeTaker);
    event NativeConfigSet(address weth, uint8 nativeMode, uint256 nativeScale);
    event MaxFeeSet(FeeType feeType, uint64 maxFeeX64);
    /// @notice The reference price for `nfpm`'s position `tokenId` was recorded: the pool's spot right after the
    /// rebalance that minted it, automated (recurring or one-shot) or a user's own linked `adjustRange`.
    event ReferencePriceRecorded(address indexed nfpm, uint256 indexed tokenId, uint160 sqrtPriceX96);

    /// @dev Raised by the order validator and bubbled unchanged out of `executeAutomation`: declared here (same
    /// signatures as `IOrderValidator`) so the ABI the backend decodes reverts with carries them. `ConditionNotMet` is
    /// "not triggered".
    error ActionNotAllowed();
    error WrongTarget();
    error EmptyPosition();
    error FeeAboveSigned();
    error CompoundFeesMismatch();
    error WrongSwapToken();
    error WrongDestToken();
    error NotFullExit();
    error SwapsNotAllowed();
    error RangeMismatch();
    error ConditionNotMet();
    error NoReferencePrice();
    event LockedForever();
    event CancelOrder(address user, bytes32 hash, bytes signature);

    /// @param initializer The only address allowed to call `initialize` (the deployer).
    constructor(address initializer) {
        if (initializer == address(0)) revert ZeroAddress();
        _initializer = initializer;
    }

    /// @notice Grants DEFAULT_ADMIN_ROLE + ADMIN_ROLE to `admin`, OPERATOR_ROLE to `operator` and WITHDRAWER_ROLE
    /// to `withdrawer`; the caller gets no role of its own (the deploy script passes the deployer as `admin`,
    /// registers, then hands both admin roles to the Safe and renounces them). Sets the config and the default fee caps.
    /// @param nativeMode_ 0 = WRAPPED (`weth` is a WETH9-style wrapper), 1 = ENSHRINED (`weth` is an ERC20 view of
    /// native; the scale comes from its decimals).
    function initialize(
        address admin,
        address operator,
        address withdrawer,
        address swapRouter_,
        address feeTaker_,
        address weth_,
        uint8 nativeMode_
    ) external {
        if (msg.sender != _initializer) revert NotInitializer();
        if (_initialized) revert AlreadyInitialized();
        if (admin == address(0) || feeTaker_ == address(0)) revert ZeroAddress();
        _initialized = true;
        _grantRole(DEFAULT_ADMIN_ROLE, admin);
        _grantRole(ADMIN_ROLE, admin);
        _grantRole(OPERATOR_ROLE, operator);
        _grantRole(WITHDRAWER_ROLE, withdrawer);
        _setNativeConfig(weth_, nativeMode_);
        _checkSwapRouter(swapRouter_);
        RouterStorage.Layout storage s = RouterStorage.layout();
        s.swapRouter = swapRouter_;
        s.feeTaker = feeTaker_;
        s.maxFeeX64[uint8(FeeType.GAS_FEE)] = 5534023222112865280; // 30%
        s.maxFeeX64[uint8(FeeType.PROTOCOL_FEE)] = 5534023222112865280; // 30%
        s.maxFeeX64[uint8(FeeType.PERFORMANCE_FEE)] = 5902958103587057000; // 32% = 30% gas + 2% protocol
        emit SwapRouterSet(swapRouter_);
        emit FeeTakerSet(feeTaker_);
    }

    // ---------------------------------------------------------------- entry points

    /// @notice User entry point: DELEGATECALLs the module registered for `data`'s selector with `data` and returns its
    /// raw return data; reverts bubble unchanged. A position the flow minted from one of the caller's (their own
    /// `adjustRange`) joins that position's rebalance chain with a recorded reference price, as after an automated
    /// rebalance, so a manual rebalance does not break the caller's recurring orders.
    function execute(bytes calldata data) external payable nonReentrant whenNotPaused returns (bytes memory ret) {
        // truncating to the selector is the point; data shorter than 4 bytes pads with zeros and finds no module
        // forge-lint: disable-next-line(unsafe-typecast)
        ret = _delegate(bytes4(data), data);
        _linkUserFlow(msg.sender);
    }

    /// @dev Runs `data`, as `execute` would, on the NFT `from` sent the router, for `from`: the flow may act on no other
    /// position and must leave the NFT with `from`. It carries no native, and `msg.sender` is the NFPM.
    function _executeDelivered(address from, uint256 tokenId, bytes calldata data) private nonReentrant whenNotPaused {
        RouterStorage.layout().delivered = true;
        // truncating to the selector is the point, as in `execute`
        // forge-lint: disable-next-line(unsafe-typecast)
        _runFor(from, msg.sender, tokenId, bytes4(data), data);
        RouterStorage.layout().delivered = false;
        if (IERC721(msg.sender).ownerOf(tokenId) != from) revert NftNotReturned();
        _linkUserFlow(from);
    }

    function _linkUserFlow(address account) private {
        (address nfpm, uint256 minted) = _linkUserMint(account);
        if (minted != 0) _recordReference(nfpm, minted);
    }

    /// @notice Operator entry point: runs `action` on `account`'s position `tokenId` of `nfpm` under an order `account`
    /// signed. The flow mapped to `action` (`autoSelector`) gets `actionData` as its params and reads `account` from the
    /// record set here. `action` is a `uint8` (off-chain: `AutoAction`), so new actions or param structs need only a
    /// module and a mapping, never a new router.
    /// @dev The order binds the chain, `account` and `nfpm`, not the tokenId (recurring rebalances mint new ids);
    /// flows check that their params target the recorded `(nfpm, tokenId)`. An unmapped action, or a mapped selector
    /// with no module, reverts `UnknownSelector()`.
    function executeAutomation(
        address account,
        address nfpm,
        uint256 tokenId,
        uint8 action,
        bytes calldata actionData,
        bytes calldata order,
        bytes calldata signature
    ) external onlyRole(OPERATOR_ROLE) nonReentrant whenNotPaused returns (bytes memory ret) {
        bool staked = _checkHolder(account, nfpm, tokenId);
        bytes32 digest = _authorize(account, nfpm, tokenId, order, signature);
        _validate(nfpm, tokenId, staked, action, actionData, order);
        bytes32 spacingKey = _checkSpacing(account, nfpm, tokenId, order);
        ret = _runFlow(account, nfpm, tokenId, action, actionData);
        _settle(account, nfpm, tokenId, action, order, digest, spacingKey);
    }

    /// @dev A recurring rebalance's spacing is shared by every position of its chain, keyed on the chain's root: it
    /// reverts `TooSoon` until its `timeBuffer` (at most `MAX_TIME_BUFFER`) has passed since the chain's last recurring
    /// run. Returns that key, or zero for any other order.
    function _checkSpacing(address account, address nfpm, uint256 tokenId, bytes calldata order)
        private
        view
        returns (bytes32 key)
    {
        OrderV6 memory o = abi.decode(order, (OrderV6));
        if (o.orderType != OrderV6Enums.ORDER_REBALANCE || !o.config.rebalanceConfig.recurring) return bytes32(0);
        (uint256 root,) = _lineage(account, nfpm, tokenId);
        key = keccak256(abi.encode(account, nfpm, root));
        uint64 last = _lastRunAt[key];
        uint64 gap = o.config.rebalanceConfig.rebalanceCondition.timeBuffer;
        if (gap > MAX_TIME_BUFFER) gap = MAX_TIME_BUFFER;
        // a spacing of seconds to hours is not worth gaming by a validator's timestamp slack
        // forge-lint: disable-next-line(block-timestamp)
        if (last != 0 && block.timestamp < uint256(last) + gap) revert TooSoon();
    }

    /// @dev After the flow: the minted position's reference price (reads `mintedTokenId`, so before `_finish` clears
    /// it), the spacing record, then the order bookkeeping.
    function _settle(
        address account,
        address nfpm,
        uint256 tokenId,
        uint8 action,
        bytes calldata order,
        bytes32 digest,
        bytes32 spacingKey
    ) private {
        uint256 minted = RouterStorage.layout().mintedTokenId;
        if (minted != 0) _recordReference(nfpm, minted);
        // truncation is safe: a timestamp fits 64 bits for the life of the chain
        // forge-lint: disable-next-line(unsafe-typecast)
        if (spacingKey != bytes32(0)) _lastRunAt[spacingKey] = uint64(block.timestamp);
        _finish(account, nfpm, tokenId, action, order, digest);
        emit OrderExecuted(account, digest, nfpm, tokenId, action);
    }

    /// @dev Runs the flow mapped to `action`.
    function _runFlow(address account, address nfpm, uint256 tokenId, uint8 action, bytes calldata actionData)
        private
        returns (bytes memory ret)
    {
        bytes4 sel = RouterStorage.layout().autoSelector[action];
        if (sel == bytes4(0)) revert UnknownSelector();
        return _runFor(account, nfpm, tokenId, sel, abi.encodePacked(sel, actionData));
    }

    /// @dev Records the account and its one target, delegatecalls the flow and clears the record.
    function _runFor(address account, address nfpm, uint256 tokenId, bytes4 sel, bytes memory data)
        private
        returns (bytes memory ret)
    {
        RouterStorage.Layout storage s = RouterStorage.layout();
        s.automationAccount = account;
        s.automationTarget = keccak256(abi.encode(nfpm, tokenId));
        ret = _delegate(sel, data);
        s.automationAccount = address(0);
        s.automationTarget = bytes32(0);
    }

    // ---------------------------------------------------------------- orders

    /// @notice Cancel an order (identified by its EIP-712 digest) signed by the caller.
    function cancelOrder(bytes32 hash, bytes calldata signature) external {
        if (!SignatureValidator.isValidSignatureNow(msg.sender, hash, signature)) revert InvalidSignature();
        _cancel(msg.sender, hash);
        emit CancelOrder(msg.sender, hash, signature);
    }

    // ---------------------------------------------------------------- registries (frozen by lock)

    /// @notice Registers the module `execute` delegatecalls for `selector`; `address(0)` unregisters.
    function setModule(bytes4 selector, address module_) external onlyRole(ADMIN_ROLE) {
        _checkTarget(module_);
        RouterStorage.layout().module[selector] = module_;
        emit ModuleSet(selector, module_);
    }

    /// @notice Registers the protocol adapter for `nfpm`; `address(0)` unregisters.
    function setAdapter(address nfpm, address adapter_) external onlyRole(ADMIN_ROLE) {
        _checkTarget(adapter_);
        RouterStorage.layout().adapter[nfpm] = adapter_;
        emit AdapterSet(nfpm, adapter_);
    }

    /// @notice Registers the farm for `nfpm`; `address(0)` unregisters.
    function setFarm(address nfpm, address farm_) external onlyRole(ADMIN_ROLE) {
        _checkTarget(farm_);
        RouterStorage.layout().farm[nfpm] = farm_;
        emit FarmSet(nfpm, farm_);
    }

    /// @notice Maps automation `action` (off-chain: `uint8(AutoAction)`) to the flow selector `executeAutomation`
    /// runs; `bytes4(0)` unmaps it. The selector's module comes from `module`, as for `execute`.
    function setAutoSelector(uint8 action, bytes4 selector) external onlyRole(ADMIN_ROLE) {
        if (RouterStorage.layout().locked) revert Locked();
        RouterStorage.layout().autoSelector[action] = selector;
        emit AutoSelectorSet(action, selector);
    }

    /// @notice Sets the `OrderValidator` that `executeAutomation` staticcalls; `address(0)` unsets it (and so stops
    /// automation).
    function setOrderValidator(address validator_) external onlyRole(ADMIN_ROLE) {
        _checkTarget(validator_);
        _orderValidator = validator_;
        emit OrderValidatorSet(validator_);
    }

    // ---------------------------------------------------------------- config

    /// @dev Frozen by lock: swaps run `swapRouter.call(swapData)` as the router, which holds users' approvals.
    /// `address(0)` turns swaps off; any other address needs code.
    function setSwapRouter(address swapRouter_) external onlyRole(ADMIN_ROLE) {
        if (RouterStorage.layout().locked) revert Locked();
        _checkSwapRouter(swapRouter_);
        RouterStorage.layout().swapRouter = swapRouter_;
        emit SwapRouterSet(swapRouter_);
    }

    function setNativeConfig(address weth_, uint8 nativeMode_) external onlyRole(ADMIN_ROLE) {
        if (RouterStorage.layout().locked) revert Locked();
        _setNativeConfig(weth_, nativeMode_);
    }

    /// @dev Never frozen: the fee taker only receives capped fees and holds no custody.
    function setFeeTaker(address feeTaker_) external onlyRole(ADMIN_ROLE) {
        if (feeTaker_ == address(0)) revert ZeroAddress();
        RouterStorage.layout().feeTaker = feeTaker_;
        emit FeeTakerSet(feeTaker_);
    }

    /// @notice After lock, a cap can only go down.
    function setMaxFeeX64(FeeType feeType, uint64 maxFeeX64_) external onlyRole(ADMIN_ROLE) {
        RouterStorage.Layout storage s = RouterStorage.layout();
        if (s.locked && maxFeeX64_ > s.maxFeeX64[uint8(feeType)]) revert Locked();
        s.maxFeeX64[uint8(feeType)] = maxFeeX64_;
        emit MaxFeeSet(feeType, maxFeeX64_);
    }

    /// @notice One-way: freezes the registries (module, adapter, farm, autoSelector), `swapRouter` and the native config;
    /// fee caps can then only go down.
    function lock() external onlyRole(ADMIN_ROLE) {
        RouterStorage.layout().locked = true;
        emit LockedForever();
    }

    function pause() external onlyRole(ADMIN_ROLE) {
        _pause();
    }

    function unpause() external onlyRole(ADMIN_ROLE) {
        _unpause();
    }

    // ---------------------------------------------------------------- rescue

    /// @dev The rescue functions hold the reentrancy guard: called from inside a flow they would sweep its in-flight
    /// balances, so they only ever see what stays in the router between calls.
    function withdrawERC20(IERC20 token, address to) external onlyRole(WITHDRAWER_ROLE) nonReentrant {
        token.safeTransfer(to, token.balanceOf(address(this)));
    }

    function withdrawERC721(IERC721 nft, uint256 tokenId, address to) external onlyRole(WITHDRAWER_ROLE) nonReentrant {
        nft.safeTransferFrom(address(this), to, tokenId);
    }

    function withdrawNative(address to) external onlyRole(WITHDRAWER_ROLE) nonReentrant {
        (bool ok,) = to.call{value: address(this).balance}("");
        if (!ok) revert NativeTransferFailed();
    }

    // ---------------------------------------------------------------- views

    function module(bytes4 selector) external view returns (address) {
        return RouterStorage.layout().module[selector];
    }

    function adapter(address nfpm) external view returns (address) {
        return RouterStorage.layout().adapter[nfpm];
    }

    function farm(address nfpm) external view returns (address) {
        return RouterStorage.layout().farm[nfpm];
    }

    function autoSelector(uint8 action) external view returns (bytes4) {
        return RouterStorage.layout().autoSelector[action];
    }

    function swapRouter() external view returns (address) {
        return RouterStorage.layout().swapRouter;
    }

    function feeTaker() external view returns (address) {
        return RouterStorage.layout().feeTaker;
    }

    function maxFeeX64(FeeType feeType) external view returns (uint64) {
        return RouterStorage.layout().maxFeeX64[uint8(feeType)];
    }

    /// @notice When the last recurring rebalance ran on `root`'s position chain for `account` (0: never).
    function lastRunAt(address account, address nfpm, uint256 root) external view returns (uint64) {
        return _lastRunAt[keccak256(abi.encode(account, nfpm, root))];
    }

    function weth() external view returns (address) {
        return RouterStorage.layout().weth;
    }

    function locked() external view returns (bool) {
        return RouterStorage.layout().locked;
    }

    function nativeMode() external view returns (uint8) {
        return RouterStorage.layout().nativeMode;
    }

    function nativeScale() external view returns (uint256) {
        return RouterStorage.layout().nativeScale;
    }

    // ---------------------------------------------------------------- receivers

    /// @notice Lets an owner run a flow without approving the router: `nfpm.safeTransferFrom(owner, router, tokenId, data)`
    /// with `data` as for `execute`, naming that position. The NFT and everything the flow pays go to `from`. A position
    /// that earns farming rewards reverts `FarmingPosition()`: it needs the approval and `execute`.
    /// @dev Only from a registered NFPM, which vouches for `from`. The NFT a farm recorded in `expectedNft` before
    /// bringing it in mid-flow is just accepted.
    function onERC721Received(address, address from, uint256 tokenId, bytes calldata data)
        external
        override
        returns (bytes4)
    {
        RouterStorage.Layout storage s = RouterStorage.layout();
        if (s.adapter[msg.sender] == address(0)) revert UnexpectedNft();
        if (s.expectedNft != keccak256(abi.encode(msg.sender, from, tokenId))) {
            if (data.length == 0 || from == address(0) || from == address(this)) revert UnexpectedNft();
            _executeDelivered(from, tokenId, data);
        }
        return IERC721Receiver.onERC721Received.selector;
    }

    /// @dev While a flow runs (`execute` / `executeAutomation` hold the reentrancy guard), accepts native from anyone:
    /// an aggregator step that outputs native, a swap router's native refund, a farm or NFPM paying native. The flow's
    /// ledger credits the call only its own balance delta, and `_close` sweeps it to the account when native is tracked
    /// (a swap's `tokenOut` always is); native an untracking flow receives stays in the router as stray (rescue).
    /// Outside a flow, only `weth` unwrapping, so only while WRAPPED.
    receive() external payable {
        if (_reentrancyGuardEntered()) return;
        RouterStorage.Layout storage s = RouterStorage.layout();
        if (msg.sender != s.weth || s.nativeMode != RouterStorage.NATIVE_WRAPPED) revert UnexpectedNative();
    }

    // ---------------------------------------------------------------- internals

    /// @dev DELEGATECALLs the module for `selector` with `data`; reverts bubble unchanged.
    /// Clears `expectedNft` afterwards, so a record a module left behind never outlives the call.
    function _delegate(bytes4 selector, bytes memory data) private returns (bytes memory ret) {
        RouterStorage.Layout storage s = RouterStorage.layout();
        address target = s.module[selector];
        if (target == address(0)) revert UnknownSelector();
        bool ok;
        (ok, ret) = target.delegatecall(data);
        if (!ok) _bubble(ret);
        s.expectedNft = bytes32(0);
    }

    /// @dev Reverts unless the NFPM is supported and `account` holds `tokenId`; returns whether it is staked.
    function _checkHolder(address account, address nfpm, uint256 tokenId) private returns (bool staked) {
        RouterStorage.Layout storage s = RouterStorage.layout();
        if (s.adapter[nfpm] == address(0)) revert UnsupportedNfpm();
        bool held;
        (held, staked) = _holder(s.farm[nfpm], account, nfpm, tokenId);
        if (!held) revert NotPositionHolder();
    }

    /// @dev `account` holds `tokenId` if it owns the NFT or, failing that, the farm reports it staked by `account`
    /// (`staked`). The wallet check comes first, so a farm that reverts never blocks a wallet holder.
    function _holder(address farm_, address account, address nfpm, uint256 tokenId)
        private
        returns (bool held, bool staked)
    {
        if (IERC721(nfpm).ownerOf(tokenId) == account) return (true, false);
        if (farm_ == address(0)) return (false, false);
        (bool ok, bytes memory ret) = farm_.delegatecall(abi.encodeCall(IFarm.isStakedBy, (nfpm, tokenId, account)));
        if (!ok) _bubble(ret);
        staked = abi.decode(ret, (bool));
        return (staked, staked);
    }

    function _setNativeConfig(address weth_, uint8 nativeMode_) private {
        if (weth_ == address(0)) revert ZeroAddress();
        uint256 scale = 1;
        if (nativeMode_ == RouterStorage.NATIVE_ENSHRINED) {
            uint8 decimals = IERC20Metadata(weth_).decimals();
            if (decimals > 18) revert InvalidNativeConfig();
            scale = 10 ** (18 - decimals);
        } else if (nativeMode_ != RouterStorage.NATIVE_WRAPPED) {
            revert InvalidNativeConfig();
        }
        RouterStorage.Layout storage s = RouterStorage.layout();
        s.weth = weth_;
        s.nativeMode = nativeMode_;
        s.nativeScale = scale;
        emit NativeConfigSet(weth_, nativeMode_, scale);
    }

    /// @dev `address(0)` (swaps off) or an address with code. Swaps re-check for code, since this can change later.
    function _checkSwapRouter(address swapRouter_) private view {
        if (swapRouter_ != address(0) && swapRouter_.code.length == 0) revert InvalidTarget();
    }

    /// @dev Non-zero targets need code; any target is refused after lock.
    function _checkTarget(address target) private view {
        if (RouterStorage.layout().locked) revert Locked();
        if (target != address(0) && target.code.length == 0) revert InvalidTarget();
    }

    /// @dev Builds the position view through the NFPM's adapter (delegatecall, as flows do) and `staticcall`s the
    /// validator with it; a revert bubbles unchanged. `NoOrderValidator` when unset, or when the target does not answer
    /// with `IOrderValidator.validate.selector` (no code or a catch-all fallback returns nothing). The view carries
    /// the recorded reference price of `(nfpm, tokenId)` (0: none) and, when `staked`, the farm's reward token.
    function _validate(
        address nfpm,
        uint256 tokenId,
        bool staked,
        uint8 action,
        bytes calldata actionData,
        bytes calldata order
    ) private {
        if (_orderValidator == address(0)) revert NoOrderValidator();
        RouterStorage.Layout storage s = RouterStorage.layout();
        address adapter_ = s.adapter[nfpm];
        PositionView memory v;
        v.nfpm = nfpm;
        v.tokenId = tokenId;
        v.position = _position(adapter_, nfpm, tokenId);
        (v.sqrtPriceX96, v.tick, v.tickSpacing) = _poolState(adapter_, nfpm, v.position.key);
        v.weth = s.weth;
        v.refSqrtPriceX96 = s.refSqrtPriceX96[keccak256(abi.encode(nfpm, tokenId))];
        if (staked) v.reward = abi.decode(_delegateTo(s.farm[nfpm], abi.encodeCall(IFarm.rewardToken, ())), (address));
        (bool ok, bytes memory ret) =
            _orderValidator.staticcall(abi.encodeCall(IOrderValidator.validate, (action, actionData, order, v)));
        if (!ok) _bubble(ret);
        if (ret.length != 32 || abi.decode(ret, (bytes4)) != IOrderValidator.validate.selector) {
            revert NoOrderValidator();
        }
    }

    /// @dev Records the pool's spot right after the rebalance that minted `minted` as that position's reference: the
    /// next run of its chain's recurring order triggers on movement away from it. Every mint the router links into a
    /// chain records, one-shot and manual ones included: a recurring order signed on an ancestor can reach it, and
    /// without a record it would revert `NoReferencePrice` on every run.
    function _recordReference(address nfpm, uint256 minted) private {
        RouterStorage.Layout storage s = RouterStorage.layout();
        address adapter_ = s.adapter[nfpm];
        (uint160 price,,) = _poolState(adapter_, nfpm, _position(adapter_, nfpm, minted).key);
        s.refSqrtPriceX96[keccak256(abi.encode(nfpm, minted))] = price;
        emit ReferencePriceRecorded(nfpm, minted, price);
    }

    function _position(address adapter_, address nfpm, uint256 tokenId) private returns (Position memory) {
        return abi.decode(_delegateTo(adapter_, abi.encodeCall(IAdapter.position, (nfpm, tokenId))), (Position));
    }

    function _poolState(address adapter_, address nfpm, PoolKey memory key)
        private
        returns (uint160 sqrtPriceX96, int24 tick, int24 tickSpacing)
    {
        return abi.decode(
            _delegateTo(adapter_, abi.encodeCall(IAdapter.poolState, (nfpm, key))), (uint160, int24, int24)
        );
    }

    /// @dev DELEGATECALLs an adapter or farm; reverts bubble unchanged.
    function _delegateTo(address target, bytes memory data) private returns (bytes memory ret) {
        bool ok;
        (ok, ret) = target.delegatecall(data);
        if (!ok) _bubble(ret);
    }

    function _bubble(bytes memory ret) private pure {
        assembly {
            revert(add(ret, 32), mload(ret))
        }
    }
}
