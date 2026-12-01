// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.0;
pragma abicoder v2;

import {IOrderValidator} from "../interfaces/IOrderValidator.sol";
import {RangeCheck} from "./RangeCheck.sol";
import {OrderV6, OrderV6Enums, RebalanceAction} from "../order/OrderV6.sol";
import {
    AutoAction,
    PositionView,
    SwapParams,
    AdjustRangeParams,
    DecreaseAndSwapParams,
    CompoundParams,
    HarvestParams
} from "../RouterTypes.sol";

/// @notice Checks an automated action's params against the user's signed order (spec section 6.5). Trigger conditions,
/// slippages, `minLiquidity` and schedules are not checked. Holds no state besides the immutable fee cap.
contract OrderValidator is IOrderValidator {
    /// @notice Cap on `protocolFeeX64`, and the platform part of the performance-fee cap.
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
        if (v.position.liquidity == 0) revert EmptyPosition();
        if (p.compoundFees != o.config.rebalanceConfig.compoundFees) revert CompoundFeesMismatch();
        RebalanceAction memory a = o.config.rebalanceConfig.rebalanceAction;
        _fees(p.gasFeeX64, p.protocolFeeX64, p.performanceFeeX64, a.maxGasProportionX64);
        _swapsIntoPair(p.swaps, v);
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
        _fullExit(p, v);
        _exitFees(p, o.config.autoExitConfig.action.maxGasProportionX64);
        address out = o.config.autoExitConfig.action.tokenOutAddress;
        if (o.config.autoExitConfig.action.withdrawOnly) {
            if (p.swaps.length != 0) revert SwapsNotAllowed();
        } else {
            _toSingleToken(p.swaps, p.destToken, out);
        }
    }

    function _rangeOrder(DecreaseAndSwapParams memory p, OrderV6 memory o, PositionView calldata v) private view {
        _target(p.nfpm, p.tokenId, o, v);
        _fullExit(p, v);
        _exitFees(p, o.config.rangeOrderConfig.action.maxGasProportionX64);
        address want = o.config.rangeOrderConfig.condition.zeroToOne ? v.position.key.token1 : v.position.key.token0;
        _toSingleToken(p.swaps, p.destToken, want);
    }

    function _compound(CompoundParams memory p, OrderV6 memory o, PositionView calldata v) private view {
        _target(p.nfpm, p.tokenId, o, v);
        if (
            uint256(p.performanceFeeX64)
                > uint256(o.config.autoCompoundConfig.action.maxGasProportionX64) + maxPlatformFeeX64
        ) {
            revert FeeAboveSigned();
        }
        _swapsIntoPair(p.swaps, v);
    }

    function _harvest(HarvestParams memory p, OrderV6 memory o, PositionView calldata v) private view {
        _target(p.nfpm, p.tokenId, o, v);
        if (o.config.autoHarvestConfig.action.keepAsPaid) {
            if (p.swaps.length != 0) revert SwapsNotAllowed();
        } else {
            _toSingleToken(p.swaps, p.destToken, o.config.autoHarvestConfig.action.tokenOutAddress);
        }
        if (
            uint256(p.performanceFeeX64)
                > uint256(o.config.autoHarvestConfig.action.maxGasProportionX64) + maxPlatformFeeX64
        ) {
            revert FeeAboveSigned();
        }
    }

    function _target(address nfpm, uint256 tokenId, OrderV6 memory o, PositionView calldata v) private pure {
        if (nfpm != v.nfpm || tokenId != v.tokenId || o.nfpmAddress != v.nfpm) revert WrongTarget();
    }

    function _fullExit(DecreaseAndSwapParams memory p, PositionView calldata v) private pure {
        if (p.decrease.liquidity < v.position.liquidity) revert NotFullExit();
    }

    function _exitFees(DecreaseAndSwapParams memory p, uint64 g) private view {
        _fees(p.gasFeeX64, p.protocolFeeX64, p.performanceFeeX64, g);
    }

    function _fees(uint64 gasFee, uint64 protocolFee, uint64 perfFee, uint64 g) private view {
        uint256 p = maxPlatformFeeX64;
        if (gasFee > g || protocolFee > p || uint256(perfFee) > uint256(g) + p) revert FeeAboveSigned();
    }

    function _swapsIntoPair(SwapParams[] memory swaps, PositionView calldata v) private pure {
        address t0 = v.position.key.token0;
        address t1 = v.position.key.token1;
        for (uint256 i; i < swaps.length; ++i) {
            address out = swaps[i].tokenOut;
            if (out != t0 && out != t1) revert WrongSwapToken();
        }
    }

    function _toSingleToken(SwapParams[] memory swaps, address destToken, address want) private pure {
        if (destToken != want) revert WrongDestToken();
        for (uint256 i; i < swaps.length; ++i) {
            if (swaps[i].tokenOut != want) revert WrongSwapToken();
        }
    }
}
