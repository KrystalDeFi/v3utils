// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.0;
pragma abicoder v2;

import {PoolKey, Position, PositionView} from "../RouterTypes.sol";
import {IFarm} from "../interfaces/IFarm.sol";
import {IOrderValidator} from "../interfaces/IOrderValidator.sol";
import {RouterStorage} from "../RouterStorage.sol";
import {IRouterErrors} from "../IRouterErrors.sol";
import {IAdapter} from "../interfaces/IAdapter.sol";
import {IPriceGuard, GuardRequest, FlowReports} from "../interfaces/IPriceGuard.sol";
import {OrderV6, OrderV6Enums, PriceRef} from "../order/OrderV6.sol";
import {PriceConstants} from "./PriceConstants.sol";

/// @notice The price orchestration of `executeAutomation`, kept out of the router's bytecode. Its functions are
/// `external`, so the router reaches them by DELEGATECALL and they run as the router: they read and clear the
/// shared `RouterStorage` (ensure-observations calls, the earnings lists) and never touch router-own storage, which
/// stays with the router (`lastRunAt`, `priceGuard`). Events emitted here come from the router's address.
library AutomationPrice {
    /// @dev One automated run's carried state, in memory to keep `executeAutomation`'s stack shallow.
    struct Run {
        bytes32 digest;
        /// @dev The ABI-encoded GuardRequest, passed byte-identical to `snapshot` and `check`.
        bytes req;
        bytes pre;
        /// @dev A recurring rebalance: spaced by its timeBuffer, and recorded in the router's `lastRunAt`.
        bool recurring;
        /// @dev When this position chain last ran a recurring rebalance (0: never).
        uint64 last;
    }

    /// @notice A pool the run needs is still growing its oracle history; the run did nothing.
    event TwapWarming(address indexed account, bytes32 indexed digest, address pool);

    /// @notice The reference price for `nfpm`'s position `tokenId` was recorded: the pool's spot right after the
    /// rebalance that minted it, automated (recurring or one-shot) or a user's own linked `adjustRange`.
    event ReferencePriceRecorded(address indexed nfpm, uint256 indexed tokenId, uint160 sqrtPriceX96);

    /// @notice Builds the position view through the NFPM's adapter (delegatecall, as flows do) and `staticcall`s the
    /// validator with it; a revert bubbles unchanged. `NoOrderValidator` when `validator` is unset. The view carries
    /// the recorded reference price of `(nfpm, tokenId)` (0: none) and, when `staked`, the farm's reward token.
    function validate(
        address validator,
        address nfpm,
        uint256 tokenId,
        bool staked,
        uint8 action,
        bytes calldata actionData,
        bytes calldata order
    ) external {
        if (validator == address(0)) revert IRouterErrors.NoOrderValidator();
        RouterStorage.Layout storage s = RouterStorage.layout();
        address adapter_ = s.adapter[nfpm];
        PositionView memory v;
        v.nfpm = nfpm;
        v.tokenId = tokenId;
        (bool ok, bytes memory ret) = adapter_.delegatecall(abi.encodeCall(IAdapter.position, (nfpm, tokenId)));
        if (!ok) _bubble(ret);
        v.position = abi.decode(ret, (Position));
        (ok, ret) = adapter_.delegatecall(abi.encodeCall(IAdapter.poolState, (nfpm, v.position.key)));
        if (!ok) _bubble(ret);
        (v.sqrtPriceX96, v.tick, v.tickSpacing) = abi.decode(ret, (uint160, int24, int24));
        v.weth = s.weth;
        v.refSqrtPriceX96 = s.refSqrtPriceX96[keccak256(abi.encode(nfpm, tokenId))];
        if (staked) {
            (ok, ret) = s.farm[nfpm].delegatecall(abi.encodeCall(IFarm.rewardToken, ()));
            if (!ok) _bubble(ret);
            v.reward = abi.decode(ret, (address));
        }
        (ok, ret) = validator.staticcall(abi.encodeCall(IOrderValidator.validate, (action, actionData, order, v)));
        if (!ok) _bubble(ret);
    }

    /// @notice Makes every pool the run is priced on (the position's, then each `priceRefs` entry) serve a 60 s TWAP.
    /// Emits `TwapWarming` per pool that is not ready yet, and reports whether all are. Builds the guard request
    /// (ABI-encoded, to be passed byte-identical to `snapshot` and `check`). A recurring rebalance is spaced: with
    /// `run.last` (when its chain last ran, 0 never), it reverts `TooSoon` unless its `timeBuffer`, clamped to
    /// `MAX_TIME_BUFFER`, has passed. The spacing is checked only for a run that is ready (a warming run returns first).
    function prepare(address account, address nfpm, uint256 tokenId, bytes calldata order, Run memory run)
        external
        returns (bool ready, bytes memory req, bool recurring)
    {
        OrderV6 memory o = abi.decode(order, (OrderV6));
        (ready, req) = _warmAll(account, run.digest, nfpm, tokenId, o);
        recurring = o.orderType == OrderV6Enums.ORDER_REBALANCE && o.config.rebalanceConfig.recurring;
        if (ready && recurring && run.last != 0) _checkSpacing(o, run.last);
    }

    /// @notice The guard's pre-run snapshot, by STATICCALL; a revert bubbles unchanged. `NoPriceGuard` when unset.
    function snapshot(address guard, bytes memory req, bytes calldata order) external view returns (bytes memory pre) {
        if (guard == address(0)) revert IRouterErrors.NoPriceGuard();
        GuardRequest memory r = abi.decode(req, (GuardRequest));
        (bool ok, bytes memory ret) = guard.staticcall(abi.encodeCall(IPriceGuard.snapshot, (r, order)));
        if (!ok) _bubble(ret);
        pre = abi.decode(ret, (bytes));
    }

    /// @notice The guard's whole-action value check, by STATICCALL, with the tokenId the flow minted, what it earned,
    /// the fees it paid the fee taker and what it paid the account (all read from `RouterStorage`); then deletes the
    /// lists. A revert bubbles unchanged. Call before the router's `_finish` clears `mintedTokenId`. A run that
    /// minted a position records its reference price, whether the order was recurring or one-shot.
    function check(address guard, bytes memory req, bytes calldata order, bytes memory pre)
        external
        returns (uint256 valueIn, uint256 valueOut)
    {
        RouterStorage.Layout storage s = RouterStorage.layout();
        GuardRequest memory r = abi.decode(req, (GuardRequest));
        FlowReports memory rep =
            FlowReports(s.earnedTokens, s.earnedAmounts, s.feeTokens, s.feeAmounts, s.paidTokens, s.paidAmounts);
        (bool ok, bytes memory ret) =
            guard.staticcall(abi.encodeCall(IPriceGuard.check, (r, order, pre, s.mintedTokenId, rep)));
        if (!ok) _bubble(ret);
        delete s.earnedTokens;
        delete s.earnedAmounts;
        delete s.feeTokens;
        delete s.feeAmounts;
        delete s.paidTokens;
        delete s.paidAmounts;
        if (s.mintedTokenId != 0) _recordReference(s, r.nfpm, s.mintedTokenId);
        (valueIn, valueOut) = abi.decode(ret, (uint256, uint256));
    }

    /// @notice A user's own rebalance (`execute`) that minted `minted` records its reference as an automated one does:
    /// the router links the position into the caller's chain, so the chain's recurring order triggers on movement
    /// away from the price right after it, and would otherwise revert `NoReferencePrice` on every run.
    function recordReference(address nfpm, uint256 minted) external {
        _recordReference(RouterStorage.layout(), nfpm, minted);
    }

    /// @dev An automated rebalance that minted `minted` records the pool's spot right after the flow as that
    /// position's reference: the next run of the chain triggers on movement away from it. Every automated mint
    /// records, one-shot ones included: the router links every one into the chain, so a recurring order signed on an
    /// ancestor can reach it (an older one-shot that ran first), and without a record it would revert
    /// `NoReferencePrice` on every run.
    function _recordReference(RouterStorage.Layout storage s, address nfpm, uint256 minted) private {
        address adapter = s.adapter[nfpm];
        PoolKey memory key = _positionKey(adapter, nfpm, minted);
        (bool ok, bytes memory ret) = adapter.delegatecall(abi.encodeCall(IAdapter.poolState, (nfpm, key)));
        if (!ok) _bubble(ret);
        (uint160 price,,) = abi.decode(ret, (uint160, int24, int24));
        s.refSqrtPriceX96[keccak256(abi.encode(nfpm, minted))] = price;
        emit ReferencePriceRecorded(nfpm, minted, price);
    }

    /// @dev Reverts `TooSoon` unless the order's `timeBuffer` (at most `MAX_TIME_BUFFER`) has passed since `lastRun`.
    function _checkSpacing(OrderV6 memory o, uint64 lastRun) private view {
        uint64 gap = o.config.rebalanceConfig.rebalanceCondition.timeBuffer;
        if (gap > PriceConstants.MAX_TIME_BUFFER) gap = PriceConstants.MAX_TIME_BUFFER;
        // a spacing of seconds to hours is not worth gaming by a validator's timestamp slack
        // forge-lint: disable-next-line(block-timestamp)
        if (block.timestamp < uint256(lastRun) + gap) revert IRouterErrors.TooSoon();
    }

    function _warmAll(address account, bytes32 digest, address nfpm, uint256 tokenId, OrderV6 memory o)
        private
        returns (bool ready, bytes memory req)
    {
        GuardRequest memory r = _request(account, nfpm, tokenId, o.priceRefs.length);
        (r.positionPool, ready) = _warm(account, digest, r.adapter, nfpm, _positionKey(r.adapter, nfpm, tokenId));
        for (uint256 i; i < o.priceRefs.length; ++i) {
            bool ok;
            (r.refAdapters[i], r.refPools[i], ok) = _warmRef(account, digest, o.priceRefs[i]);
            ready = ready && ok;
        }
        req = abi.encode(r);
    }

    function _request(address account, address nfpm, uint256 tokenId, uint256 refs)
        private
        view
        returns (GuardRequest memory r)
    {
        RouterStorage.Layout storage s = RouterStorage.layout();
        r.account = account;
        r.feeTaker = s.feeTaker;
        r.weth = s.weth;
        r.nativeMode = s.nativeMode;
        r.nativeScale = s.nativeScale;
        r.nfpm = nfpm;
        r.tokenId = tokenId;
        r.adapter = s.adapter[nfpm];
        r.refAdapters = new address[](refs);
        r.refPools = new address[](refs);
    }

    function _positionKey(address adapter, address nfpm, uint256 tokenId) private returns (PoolKey memory) {
        (bool ok, bytes memory ret) = adapter.delegatecall(abi.encodeCall(IAdapter.position, (nfpm, tokenId)));
        if (!ok) _bubble(ret);
        return abi.decode(ret, (Position)).key;
    }

    /// @dev The ref's NFPM must be registered; its pool is the sorted `(token, pairToken)` pair at `fee` /
    /// `tickSpacing`, no deployer.
    function _warmRef(address account, bytes32 digest, PriceRef memory ref)
        private
        returns (address adapter, address pool, bool ok)
    {
        adapter = RouterStorage.layout().adapter[ref.nfpm];
        if (adapter == address(0)) revert IRouterErrors.UnsupportedNfpm();
        (address t0, address t1) = ref.token < ref.pairToken ? (ref.token, ref.pairToken) : (ref.pairToken, ref.token);
        (pool, ok) = _warm(account, digest, adapter, ref.nfpm, PoolKey(t0, t1, ref.fee, ref.tickSpacing, address(0)));
    }

    function _warm(address account, bytes32 digest, address adapter, address nfpm, PoolKey memory key)
        private
        returns (address pool, bool ready)
    {
        (bool ok, bytes memory ret) = adapter.delegatecall(abi.encodeCall(IAdapter.ensureObservations, (nfpm, key)));
        if (!ok) _bubble(ret);
        (pool, ready) = abi.decode(ret, (address, bool));
        if (!ready) emit TwapWarming(account, digest, pool);
    }

    function _bubble(bytes memory ret) private pure {
        assembly {
            revert(add(ret, 32), mload(ret))
        }
    }
}
