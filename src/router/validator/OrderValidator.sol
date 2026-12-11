// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.0;
pragma abicoder v2;

import {IOrderValidator} from "../interfaces/IOrderValidator.sol";
import {RangeCheck} from "./RangeCheck.sol";
import {TriggerCheck} from "./TriggerCheck.sol";
import {OrderV6, OrderV6Enums, RebalanceAction, Condition} from "../order/OrderV6.sol";
import {
    AutoAction,
    PositionView,
    SwapParams,
    AdjustRangeParams,
    DecreaseAndSwapParams,
    CompoundParams,
    HarvestParams
} from "../RouterTypes.sol";

/// @notice Checks an automated action's params against the user's signed order (spec section 6.5). Price trigger
/// conditions are checked at the current price (spec 2026-12-02); `timeBuffer`, slippages, `minLiquidity` and
/// schedules are not. Holds no state besides the immutable fee cap.
contract OrderValidator is IOrderValidator {
    /// @notice Cap on `protocolFeeX64` (taken from principal), and the unsigned part of a rebalance's or an exit's
    /// performance-fee cap. Compound and harvest performance fees are not checked here (only their signed gas).
    uint64 public immutable maxPlatformFeeX64;

    constructor(uint64 maxPlatformFeeX64_) {
        maxPlatformFeeX64 = maxPlatformFeeX64_;
    }

    function validate(uint8 action, bytes calldata actionData, bytes calldata order, PositionView calldata v)
        external
        view
        override
    {
        OrderV6 memory o = abi.decode(order, (OrderV6));
        _checkRefs(o, v);
        uint8 t = o.orderType;
        if (t == OrderV6Enums.ORDER_REBALANCE && action == uint8(AutoAction.AUTO_ADJUST)) {
            _rebalance(abi.decode(actionData, (AdjustRangeParams)), o, v);
        } else if (t == OrderV6Enums.ORDER_AUTO_EXIT && action == uint8(AutoAction.AUTO_EXIT)) {
            _autoExit(abi.decode(actionData, (DecreaseAndSwapParams)), o, v);
        } else if (t == OrderV6Enums.ORDER_RANGE_ORDER && action == uint8(AutoAction.AUTO_EXIT)) {
            _rangeOrder(abi.decode(actionData, (DecreaseAndSwapParams)), o, v);
        } else if (t == OrderV6Enums.ORDER_AUTO_COMPOUND && action == uint8(AutoAction.AUTO_COMPOUND)) {
            _compound(abi.decode(actionData, (CompoundParams)), o, v);
        } else if (t == OrderV6Enums.ORDER_AUTO_HARVEST && action == uint8(AutoAction.AUTO_HARVEST)) {
            _harvest(abi.decode(actionData, (HarvestParams)), o, v);
        } else {
            revert ActionNotAllowed();
        }
    }

    function _rebalance(AdjustRangeParams memory p, OrderV6 memory o, PositionView calldata v) private view {
        _target(p.nfpm, p.tokenId, o, v);
        _triggered(o.config.rebalanceConfig.rebalanceCondition, _rebalanceRef(o, v), v);
        if (v.position.liquidity == 0) revert EmptyPosition();
        if (p.compoundFees != o.config.rebalanceConfig.compoundFees) revert CompoundFeesMismatch();
        RebalanceAction memory a = o.config.rebalanceConfig.rebalanceAction;
        _fees(p.gasFeeX64, p.protocolFeeX64, p.performanceFeeX64, a.maxGasProportionX64);
        _swapsIntoPair(p.swaps, o, v);
        if (
            !RangeCheck.matches(
                    a.gteType,
                    a.tickOffsetGteAction,
                    a.priceOffsetGteAction,
                    a.tokenRatioGteAction,
                    v.sqrtPriceX96,
                    v.tick,
                    v.tickSpacing,
                    p.mint.tickLower,
                    p.mint.tickUpper
                )
                && !RangeCheck.matches(
                    a.lteType,
                    a.tickOffsetLteAction,
                    a.priceOffsetLteAction,
                    a.tokenRatioLteAction,
                    v.sqrtPriceX96,
                    v.tick,
                    v.tickSpacing,
                    p.mint.tickLower,
                    p.mint.tickUpper
                )
        ) revert RangeMismatch();
    }

    function _autoExit(DecreaseAndSwapParams memory p, OrderV6 memory o, PositionView calldata v) private view {
        _target(p.nfpm, p.tokenId, o, v);
        _triggered(o.config.autoExitConfig.condition, _signedRef(o.config.autoExitConfig.condition), v);
        _fullExit(p, v);
        _exitFees(p, o.config.autoExitConfig.action.maxGasProportionX64);
        address out = o.config.autoExitConfig.action.tokenOutAddress;
        if (o.config.autoExitConfig.action.withdrawOnly) {
            if (p.swaps.length != 0) revert SwapsNotAllowed();
            _knownDest(p.destToken, v);
        } else {
            _requirePriced(out, o, v);
            _toSingleToken(p.swaps, p.destToken, out, o, v);
        }
    }

    function _rangeOrder(DecreaseAndSwapParams memory p, OrderV6 memory o, PositionView calldata v) private view {
        _target(p.nfpm, p.tokenId, o, v);
        if (!TriggerCheck.rangeOrderMet(
                o.config.rangeOrderConfig.condition.zeroToOne,
                v.position.tickLower,
                v.position.tickUpper,
                v.sqrtPriceX96
            )) revert ConditionNotMet();
        _fullExit(p, v);
        _exitFees(p, o.config.rangeOrderConfig.action.maxGasProportionX64);
        address want = o.config.rangeOrderConfig.condition.zeroToOne ? v.position.key.token1 : v.position.key.token0;
        _toSingleToken(p.swaps, p.destToken, want, o, v);
    }

    /// @dev The order signs only the gas budget: GAS_FEE is held to it. PERFORMANCE_FEE (on earnings, not principal) is
    /// not signed and is left to the router's admin cap.
    function _compound(CompoundParams memory p, OrderV6 memory o, PositionView calldata v) private pure {
        _target(p.nfpm, p.tokenId, o, v);
        if (p.gasFeeX64 > o.config.autoCompoundConfig.action.maxGasProportionX64) revert FeeAboveSigned();
        _swapsIntoPair(p.swaps, o, v);
    }

    /// @dev Fees as `_compound`.
    function _harvest(HarvestParams memory p, OrderV6 memory o, PositionView calldata v) private pure {
        _target(p.nfpm, p.tokenId, o, v);
        if (o.config.autoHarvestConfig.action.keepAsPaid) {
            if (p.swaps.length != 0) revert SwapsNotAllowed();
            _knownDest(p.destToken, v);
        } else {
            address out = o.config.autoHarvestConfig.action.tokenOutAddress;
            _requirePriced(out, o, v);
            _toSingleToken(p.swaps, p.destToken, out, o, v);
        }
        if (p.gasFeeX64 > o.config.autoHarvestConfig.action.maxGasProportionX64) revert FeeAboveSigned();
    }

    function _target(address nfpm, uint256 tokenId, OrderV6 memory o, PositionView calldata v) private pure {
        if (nfpm != v.nfpm || tokenId != v.tokenId || o.nfpmAddress != v.nfpm) revert WrongTarget();
    }

    /// @dev The signed reference, or 0 when it is not positive (no usable reference).
    function _signedRef(Condition memory c) private pure returns (uint256) {
        return c.sqrtPriceX96 > 0 ? uint256(int256(c.sqrtPriceX96)) : 0;
    }

    /// @dev The order's own position uses the signed reference; a descendant uses the recorded one, which is
    /// required whenever a tick or price sub-condition is active.
    function _rebalanceRef(OrderV6 memory o, PositionView calldata v) private pure returns (uint256 ref) {
        Condition memory c = o.config.rebalanceConfig.rebalanceCondition;
        if (o.tokenId == v.tokenId) return _signedRef(c);
        ref = v.refSqrtPriceX96;
        if (
            ref == 0
                && (c.tickOffsetCondition.gteTickOffset != 0
                    || c.tickOffsetCondition.lteTickOffset != 0
                    || c.priceOffsetCondition.gteOffsetSqrtPriceX96 != 0
                    || c.priceOffsetCondition.lteOffsetSqrtPriceX96 != 0)
        ) revert NoReferencePrice();
    }

    function _triggered(Condition memory c, uint256 ref, PositionView calldata v) private pure {
        if (!TriggerCheck.conditionMet(c, ref, v.sqrtPriceX96, v.position.tickLower, v.position.tickUpper)) {
            revert ConditionNotMet();
        }
    }

    /// @dev An empty position is refused: a decrease of 0 is fees-only, which charges GAS_FEE on top of
    /// PERFORMANCE_FEE. "All" is `type(uint128).max` (the flow clamps it): an exact amount could be griefed by anyone
    /// adding dust liquidity to the position before the run.
    function _fullExit(DecreaseAndSwapParams memory p, PositionView calldata v) private pure {
        if (v.position.liquidity == 0) revert EmptyPosition();
        if (p.decrease.liquidity != type(uint128).max) revert NotFullExit();
    }

    function _exitFees(DecreaseAndSwapParams memory p, uint64 g) private view {
        _fees(p.gasFeeX64, p.protocolFeeX64, p.performanceFeeX64, g);
    }

    function _fees(uint64 gasFee, uint64 protocolFee, uint64 perfFee, uint64 g) private view {
        uint256 p = maxPlatformFeeX64;
        if (gasFee > g || protocolFee > p || uint256(perfFee) > uint256(g) + p) revert FeeAboveSigned();
    }

    function _swapsIntoPair(SwapParams[] memory swaps, OrderV6 memory o, PositionView calldata v) private pure {
        address t0 = v.position.key.token0;
        address t1 = v.position.key.token1;
        for (uint256 i; i < swaps.length; ++i) {
            address out = swaps[i].tokenOut;
            if (out != t0 && out != t1) revert WrongSwapToken();
            _checkIn(swaps[i].tokenIn, v);
        }
        _rewardUnswapped(swaps, o, v);
    }

    function _toSingleToken(
        SwapParams[] memory swaps,
        address destToken,
        address want,
        OrderV6 memory o,
        PositionView calldata v
    ) private pure {
        if (destToken != want) revert WrongDestToken();
        for (uint256 i; i < swaps.length; ++i) {
            if (swaps[i].tokenOut != want) revert WrongSwapToken();
            _checkIn(swaps[i].tokenIn, v);
        }
        _rewardUnswapped(swaps, o, v);
    }

    /// @dev A swap's `tokenIn` must be a known token. The flow calls `tokenIn` (`balanceOf`, `approve`, `transfer`), so
    /// any other address would run operator-chosen code mid-flow.
    function _checkIn(address t, PositionView calldata v) private pure {
        if (!_known(t, v)) revert WrongSwapToken();
    }

    /// @dev With no swaps, `destToken` only names what `amountOut` reports, but the flow still tracks it and calls its
    /// `balanceOf` and `transfer`, so it must be a known token too.
    function _knownDest(address t, PositionView calldata v) private pure {
        if (!_known(t, v)) revert WrongDestToken();
    }

    /// @dev A pool token, the farm's reward, `weth` or native.
    function _known(address t, PositionView calldata v) private pure returns (bool) {
        return t == v.position.key.token0 || t == v.position.key.token1 || t == v.weth || t == address(0)
            || t == v.reward;
    }

    /// @dev Price refs must name a pool token as `pairToken` and a non-pool, non-native token as `token`.
    function _checkRefs(OrderV6 memory o, PositionView calldata v) private pure {
        address t0 = v.position.key.token0;
        address t1 = v.position.key.token1;
        for (uint256 i; i < o.priceRefs.length; ++i) {
            address t = o.priceRefs[i].token;
            address pair = o.priceRefs[i].pairToken;
            if (t == address(0) || t == t0 || t == t1 || (pair != t0 && pair != t1)) revert BadPriceRef();
        }
    }

    /// @dev Pool tokens and ref tokens are priced; native is priced when `weth` is.
    function _priced(address token, OrderV6 memory o, PositionView calldata v) private pure returns (bool) {
        if (token == address(0)) token = v.weth;
        if (token == v.position.key.token0 || token == v.position.key.token1) return true;
        for (uint256 i; i < o.priceRefs.length; ++i) {
            if (o.priceRefs[i].token == token) return true;
        }
        return false;
    }

    function _requirePriced(address token, OrderV6 memory o, PositionView calldata v) private pure {
        if (!_priced(token, o, v)) revert MissingPriceRef(token);
    }

    /// @dev A farm reward with no price cannot be valued, so it must stay unswapped. Native counts as `weth`: on an
    /// ENSHRINED chain they are one balance.
    function _rewardUnswapped(SwapParams[] memory swaps, OrderV6 memory o, PositionView calldata v) private pure {
        address r = v.reward;
        if (r == address(0) || swaps.length == 0 || _priced(r, o, v)) return;
        for (uint256 i; i < swaps.length; ++i) {
            address tokenIn = swaps[i].tokenIn;
            if (tokenIn == address(0)) tokenIn = v.weth;
            if (tokenIn == r) revert UnpricedRewardSwap();
        }
    }
}
