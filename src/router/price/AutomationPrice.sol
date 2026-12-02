// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.0;
pragma abicoder v2;

import {PoolKey, Position} from "../RouterTypes.sol";
import {RouterStorage} from "../RouterStorage.sol";
import {IRouterErrors} from "../IRouterErrors.sol";
import {IAdapter} from "../interfaces/IAdapter.sol";
import {IPriceGuard, GuardRequest} from "../interfaces/IPriceGuard.sol";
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

    /// @notice The guard's whole-action value check, by STATICCALL, with the tokenId the flow minted and what it
    /// earned and the fees it paid the fee taker (all read from `RouterStorage`); then deletes both lists. A revert bubbles unchanged. Call before the
    /// router's `_finish` clears `mintedTokenId`.
    function check(address guard, bytes memory req, bytes calldata order, bytes memory pre)
        external
        returns (uint256 valueIn, uint256 valueOut)
    {
        RouterStorage.Layout storage s = RouterStorage.layout();
        GuardRequest memory r = abi.decode(req, (GuardRequest));
        (bool ok, bytes memory ret) = guard.staticcall(
            abi.encodeCall(
                IPriceGuard.check,
                (r, order, pre, s.mintedTokenId, s.earnedTokens, s.earnedAmounts, s.feeTokens, s.feeAmounts)
            )
        );
        if (!ok) _bubble(ret);
        delete s.earnedTokens;
        delete s.earnedAmounts;
        delete s.feeTokens;
        delete s.feeAmounts;
        (valueIn, valueOut) = abi.decode(ret, (uint256, uint256));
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
