// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.0;
pragma abicoder v2;

import "forge-std/Test.sol";
import {OrderValidator} from "../../../src/router/validator/OrderValidator.sol";
import {IOrderValidator} from "../../../src/router/interfaces/IOrderValidator.sol";
import {OrderV6, OrderV6Enums} from "../../../src/router/order/OrderV6.sol";
import {
    AutoAction,
    PositionView,
    Position,
    PoolKey,
    SwapParams,
    AdjustRangeParams,
    DecreaseAndSwapParams,
    CompoundParams,
    HarvestParams
} from "../../../src/router/RouterTypes.sol";
import {OrderV6Builder} from "../order/OrderV6Builder.sol";

contract OrderValidatorTest is OrderV6Builder {
    uint64 constant G = 5534023222112865280; // 0.3 * 2^64
    uint64 constant P = 18446744073709551; // 0.1% of 2^64

    OrderValidator v;
    address constant NFPM = address(0xF00D);
    address constant T0 = address(0x1000);
    address constant T1 = address(0x2000);
    address constant T2 = address(0x3000);
    address constant WETH = address(0x4000);
    address constant RW = address(0x5000); // a farm reward token
    uint256 constant ID = 77;
    uint128 constant LIQ = 1000;

    function setUp() public {
        v = new OrderValidator(P);
    }

    // ---------- helpers ----------

    function _pv() internal pure returns (PositionView memory pv) {
        pv.nfpm = NFPM;
        pv.tokenId = ID;
        pv.position = Position(PoolKey(T0, T1, 3000, 60, address(0)), -600, 600, LIQ);
        pv.sqrtPriceX96 = 2 ** 96;
        pv.tick = 0;
        pv.tickSpacing = 60;
        pv.weth = WETH;
    }

    function _swap(address out) internal pure returns (SwapParams[] memory s) {
        s = new SwapParams[](1);
        s[0].tokenOut = out;
    }

    function _run(AutoAction a, bytes memory data, OrderV6 memory o, PositionView memory pv) internal view {
        v.validate(uint8(a), data, abi.encode(o), pv);
    }

    function _expect(bytes4 sel) internal {
        vm.expectRevert(sel);
    }

    function _expect(bytes memory err) internal {
        vm.expectRevert(err);
    }

    function _adjust() internal pure returns (AdjustRangeParams memory p) {
        p.nfpm = NFPM;
        p.tokenId = ID;
        p.mint.tickLower = -600; // tick offsets are 600/600 in the builder: width 1200
        p.mint.tickUpper = 600;
    }

    function _rebalance() internal view returns (OrderV6 memory) {
        return _rebalanceOrder(NFPM, ID, false);
    }

    function _exitP(uint128 liq, address dest) internal pure returns (DecreaseAndSwapParams memory p) {
        p.nfpm = NFPM;
        p.tokenId = ID;
        p.decrease.liquidity = liq;
        p.destToken = dest;
    }

    function _compoundP() internal pure returns (CompoundParams memory p) {
        p.nfpm = NFPM;
        p.tokenId = ID;
    }

    /// @dev A non-keepAsPaid harvest order paying `out`, with `out` priced against token0.
    function _harvestRef(address out) internal view returns (OrderV6 memory) {
        return _withPriceRef(_harvestOrder(NFPM, ID, out, false), out, NFPM, T0, 3000, 60);
    }

    function _harvestP(address dest) internal pure returns (HarvestParams memory p) {
        p.nfpm = NFPM;
        p.tokenId = ID;
        p.destToken = dest;
    }

    // ---------- rebalance ----------

    function test_rebalance_passes() public view {
        _run(AutoAction.AUTO_ADJUST, abi.encode(_adjust()), _rebalance(), _pv());
    }

    function test_rebalance_lteActionMatches_passes() public view {
        OrderV6 memory o = _rebalance();
        // gte action no longer matches (width 2400); lte (600+600) does
        o.config.rebalanceConfig.rebalanceAction.tickOffsetGteAction.tickLowerOffset = 1200;
        o.config.rebalanceConfig.rebalanceAction.tickOffsetGteAction.tickUpperOffset = 1200;
        _run(AutoAction.AUTO_ADJUST, abi.encode(_adjust()), o, _pv());
    }

    function test_rebalance_rangeMatchesNeither_reverts() public {
        OrderV6 memory o = _rebalance();
        o.config.rebalanceConfig.rebalanceAction.tickOffsetGteAction.tickLowerOffset = 1200;
        o.config.rebalanceConfig.rebalanceAction.tickOffsetGteAction.tickUpperOffset = 1200;
        o.config.rebalanceConfig.rebalanceAction.tickOffsetLteAction.tickLowerOffset = 1200;
        o.config.rebalanceConfig.rebalanceAction.tickOffsetLteAction.tickUpperOffset = 1200;
        _expect(IOrderValidator.RangeMismatch.selector);
        _run(AutoAction.AUTO_ADJUST, abi.encode(_adjust()), o, _pv());
    }

    function test_rebalance_rangeNotContainingTick_reverts() public {
        AdjustRangeParams memory p = _adjust();
        p.mint.tickLower = 60;
        p.mint.tickUpper = 1260;
        _expect(IOrderValidator.RangeMismatch.selector);
        _run(AutoAction.AUTO_ADJUST, abi.encode(p), _rebalance(), _pv());
    }

    function test_rebalance_wrongTarget_reverts() public {
        AdjustRangeParams memory p = _adjust();
        p.tokenId = ID + 1;
        _expect(IOrderValidator.WrongTarget.selector);
        _run(AutoAction.AUTO_ADJUST, abi.encode(p), _rebalance(), _pv());

        p = _adjust();
        p.nfpm = address(0xBEEF);
        _expect(IOrderValidator.WrongTarget.selector);
        _run(AutoAction.AUTO_ADJUST, abi.encode(p), _rebalance(), _pv());
    }

    function test_rebalance_orderForOtherPosition_reverts() public {
        OrderV6 memory o = _rebalance();
        o.nfpmAddress = address(0xBEEF);
        _expect(IOrderValidator.WrongTarget.selector);
        _run(AutoAction.AUTO_ADJUST, abi.encode(_adjust()), o, _pv());
    }

    function test_rebalance_emptyPosition_reverts() public {
        PositionView memory pv = _pv();
        pv.position.liquidity = 0;
        _expect(IOrderValidator.EmptyPosition.selector);
        _run(AutoAction.AUTO_ADJUST, abi.encode(_adjust()), _rebalance(), pv);
    }

    function test_rebalance_compoundFeesMismatch_reverts() public {
        AdjustRangeParams memory p = _adjust();
        p.compoundFees = true;
        _expect(IOrderValidator.CompoundFeesMismatch.selector);
        _run(AutoAction.AUTO_ADJUST, abi.encode(p), _rebalance(), _pv());
    }

    function test_rebalance_gasBoundary() public {
        AdjustRangeParams memory p = _adjust();
        p.gasFeeX64 = G;
        _run(AutoAction.AUTO_ADJUST, abi.encode(p), _rebalance(), _pv());
        p.gasFeeX64 = G + 1;
        _expect(IOrderValidator.FeeAboveSigned.selector);
        _run(AutoAction.AUTO_ADJUST, abi.encode(p), _rebalance(), _pv());
    }

    function test_rebalance_gasAboveSigned_reverts() public {
        AdjustRangeParams memory p = _adjust();
        p.gasFeeX64 = G + 1;
        _expect(IOrderValidator.FeeAboveSigned.selector);
        _run(AutoAction.AUTO_ADJUST, abi.encode(p), _rebalance(), _pv());
    }

    function test_rebalance_protocolBoundary() public {
        AdjustRangeParams memory p = _adjust();
        p.protocolFeeX64 = P;
        _run(AutoAction.AUTO_ADJUST, abi.encode(p), _rebalance(), _pv());
        p.protocolFeeX64 = P + 1;
        _expect(IOrderValidator.FeeAboveSigned.selector);
        _run(AutoAction.AUTO_ADJUST, abi.encode(p), _rebalance(), _pv());
    }

    function test_rebalance_performanceBoundary() public {
        AdjustRangeParams memory p = _adjust();
        p.performanceFeeX64 = G + P;
        _run(AutoAction.AUTO_ADJUST, abi.encode(p), _rebalance(), _pv());
        p.performanceFeeX64 = G + P + 1;
        _expect(IOrderValidator.FeeAboveSigned.selector);
        _run(AutoAction.AUTO_ADJUST, abi.encode(p), _rebalance(), _pv());
    }

    function test_rebalance_feeSumDoesNotOverflow() public view {
        OrderV6 memory o = _rebalance();
        o.config.rebalanceConfig.rebalanceAction.maxGasProportionX64 = type(uint64).max;
        AdjustRangeParams memory p = _adjust();
        p.performanceFeeX64 = type(uint64).max;
        _run(AutoAction.AUTO_ADJUST, abi.encode(p), o, _pv()); // max <= max + P in uint256
    }

    function test_rebalance_swapToPairToken_passes() public view {
        AdjustRangeParams memory p = _adjust();
        p.swaps = _swap(T1);
        _run(AutoAction.AUTO_ADJUST, abi.encode(p), _rebalance(), _pv());
    }

    function test_rebalance_swapToThirdToken_reverts() public {
        AdjustRangeParams memory p = _adjust();
        p.swaps = _swap(T2);
        _expect(IOrderValidator.WrongSwapToken.selector);
        _run(AutoAction.AUTO_ADJUST, abi.encode(p), _rebalance(), _pv());
    }

    // ---------- auto exit ----------

    function test_exit_passes() public view {
        DecreaseAndSwapParams memory p = _exitP(LIQ, T1);
        p.swaps = _swap(T1);
        _run(AutoAction.AUTO_EXIT, abi.encode(p), _exitOrder(NFPM, ID, T1, false), _pv());
    }

    function test_exit_withdrawOnly_passes() public view {
        _run(AutoAction.AUTO_EXIT, abi.encode(_exitP(LIQ, address(0))), _exitOrder(NFPM, ID, T1, true), _pv());
    }

    function test_exit_withdrawOnlyWithSwaps_reverts() public {
        DecreaseAndSwapParams memory p = _exitP(LIQ, address(0));
        p.swaps = _swap(T1);
        _expect(IOrderValidator.SwapsNotAllowed.selector);
        _run(AutoAction.AUTO_EXIT, abi.encode(p), _exitOrder(NFPM, ID, T1, true), _pv());
    }

    function test_exit_partialDecrease_reverts() public {
        _expect(IOrderValidator.NotFullExit.selector);
        _run(AutoAction.AUTO_EXIT, abi.encode(_exitP(LIQ - 1, T1)), _exitOrder(NFPM, ID, T1, false), _pv());
    }

    function test_exit_decreaseAboveLiquidity_passes() public view {
        _run(AutoAction.AUTO_EXIT, abi.encode(_exitP(LIQ + 1, T1)), _exitOrder(NFPM, ID, T1, false), _pv());
    }

    function test_exit_wrongDest_reverts() public {
        _expect(IOrderValidator.WrongDestToken.selector);
        _run(AutoAction.AUTO_EXIT, abi.encode(_exitP(LIQ, T0)), _exitOrder(NFPM, ID, T1, false), _pv());
    }

    function test_exit_swapToOtherToken_reverts() public {
        DecreaseAndSwapParams memory p = _exitP(LIQ, T1);
        p.swaps = _swap(T0);
        _expect(IOrderValidator.WrongSwapToken.selector);
        _run(AutoAction.AUTO_EXIT, abi.encode(p), _exitOrder(NFPM, ID, T1, false), _pv());
    }

    function test_exit_wrongTarget_reverts() public {
        DecreaseAndSwapParams memory p = _exitP(LIQ, T1);
        p.tokenId = 1;
        _expect(IOrderValidator.WrongTarget.selector);
        _run(AutoAction.AUTO_EXIT, abi.encode(p), _exitOrder(NFPM, ID, T1, false), _pv());
    }

    function test_exit_gasAboveSigned_reverts() public {
        DecreaseAndSwapParams memory p = _exitP(LIQ, T1);
        p.gasFeeX64 = G + 1;
        _expect(IOrderValidator.FeeAboveSigned.selector);
        _run(AutoAction.AUTO_EXIT, abi.encode(p), _exitOrder(NFPM, ID, T1, false), _pv());
        p.gasFeeX64 = G;
        _run(AutoAction.AUTO_EXIT, abi.encode(p), _exitOrder(NFPM, ID, T1, false), _pv());
    }

    function test_exit_protocolAndPerformanceAbove_reverts() public {
        DecreaseAndSwapParams memory p = _exitP(LIQ, T1);
        p.protocolFeeX64 = P + 1;
        _expect(IOrderValidator.FeeAboveSigned.selector);
        _run(AutoAction.AUTO_EXIT, abi.encode(p), _exitOrder(NFPM, ID, T1, false), _pv());
        p.protocolFeeX64 = 0;
        p.performanceFeeX64 = G + P + 1;
        _expect(IOrderValidator.FeeAboveSigned.selector);
        _run(AutoAction.AUTO_EXIT, abi.encode(p), _exitOrder(NFPM, ID, T1, false), _pv());
    }

    // ---------- range order ----------

    function test_rangeOrder_passes() public view {
        DecreaseAndSwapParams memory p = _exitP(LIQ, T1); // zeroToOne wants token1
        p.swaps = _swap(T1);
        _run(AutoAction.AUTO_EXIT, abi.encode(p), _rangeOrder(NFPM, ID, true), _pv());
        p = _exitP(LIQ, T0); // oneToZero wants token0
        p.swaps = _swap(T0);
        _run(AutoAction.AUTO_EXIT, abi.encode(p), _rangeOrder(NFPM, ID, false), _pv());
    }

    function test_rangeOrder_wrongSide_reverts() public {
        _expect(IOrderValidator.WrongDestToken.selector);
        _run(AutoAction.AUTO_EXIT, abi.encode(_exitP(LIQ, T0)), _rangeOrder(NFPM, ID, true), _pv());
    }

    function test_rangeOrder_swapToWrongSide_reverts() public {
        DecreaseAndSwapParams memory p = _exitP(LIQ, T1);
        p.swaps = _swap(T0);
        _expect(IOrderValidator.WrongSwapToken.selector);
        _run(AutoAction.AUTO_EXIT, abi.encode(p), _rangeOrder(NFPM, ID, true), _pv());
    }

    function test_rangeOrder_partialDecrease_reverts() public {
        _expect(IOrderValidator.NotFullExit.selector);
        _run(AutoAction.AUTO_EXIT, abi.encode(_exitP(LIQ - 1, T1)), _rangeOrder(NFPM, ID, true), _pv());
    }

    function test_rangeOrder_gasUsesRangeOrderConfig() public {
        OrderV6 memory o = _rangeOrder(NFPM, ID, true);
        o.config.rangeOrderConfig.action.maxGasProportionX64 = 1000;
        DecreaseAndSwapParams memory p = _exitP(LIQ, T1);
        p.gasFeeX64 = 1000;
        _run(AutoAction.AUTO_EXIT, abi.encode(p), o, _pv());
        p.gasFeeX64 = 1001;
        _expect(IOrderValidator.FeeAboveSigned.selector);
        _run(AutoAction.AUTO_EXIT, abi.encode(p), o, _pv());
    }

    function test_rangeOrder_wrongTarget_reverts() public {
        DecreaseAndSwapParams memory p = _exitP(LIQ, T1);
        p.nfpm = address(1);
        _expect(IOrderValidator.WrongTarget.selector);
        _run(AutoAction.AUTO_EXIT, abi.encode(p), _rangeOrder(NFPM, ID, true), _pv());
    }

    // ---------- compound ----------

    function test_compound_passes() public view {
        CompoundParams memory p = _compoundP();
        p.swaps = _swap(T0);
        p.performanceFeeX64 = G + P;
        _run(AutoAction.AUTO_COMPOUND, abi.encode(p), _compoundOrder(NFPM, ID), _pv());
    }

    function test_compound_performanceAboveSigned_reverts() public {
        CompoundParams memory p = _compoundP();
        p.performanceFeeX64 = G + P + 1;
        _expect(IOrderValidator.FeeAboveSigned.selector);
        _run(AutoAction.AUTO_COMPOUND, abi.encode(p), _compoundOrder(NFPM, ID), _pv());
    }

    function test_compound_swapToThirdToken_reverts() public {
        CompoundParams memory p = _compoundP();
        p.swaps = _swap(T2);
        _expect(IOrderValidator.WrongSwapToken.selector);
        _run(AutoAction.AUTO_COMPOUND, abi.encode(p), _compoundOrder(NFPM, ID), _pv());
    }

    function test_compound_wrongTarget_reverts() public {
        CompoundParams memory p = _compoundP();
        p.tokenId = 5;
        _expect(IOrderValidator.WrongTarget.selector);
        _run(AutoAction.AUTO_COMPOUND, abi.encode(p), _compoundOrder(NFPM, ID), _pv());
    }

    // ---------- harvest ----------

    function test_harvest_passes() public view {
        HarvestParams memory p = _harvestP(T2);
        p.swaps = _swap(T2);
        p.performanceFeeX64 = G + P;
        _run(AutoAction.AUTO_HARVEST, abi.encode(p), _harvestRef(T2), _pv());
    }

    function test_harvest_keepAsPaid_passes() public view {
        _run(AutoAction.AUTO_HARVEST, abi.encode(_harvestP(address(0))), _harvestOrder(NFPM, ID, T2, true), _pv());
    }

    function test_harvest_keepAsPaidWithSwaps_reverts() public {
        HarvestParams memory p = _harvestP(address(0));
        p.swaps = _swap(T2);
        _expect(IOrderValidator.SwapsNotAllowed.selector);
        _run(AutoAction.AUTO_HARVEST, abi.encode(p), _harvestOrder(NFPM, ID, T2, true), _pv());
    }

    function test_harvest_wrongDest_reverts() public {
        _expect(IOrderValidator.WrongDestToken.selector);
        _run(AutoAction.AUTO_HARVEST, abi.encode(_harvestP(T0)), _harvestRef(T2), _pv());
    }

    function test_harvest_swapToOtherToken_reverts() public {
        HarvestParams memory p = _harvestP(T2);
        p.swaps = _swap(T1);
        _expect(IOrderValidator.WrongSwapToken.selector);
        _run(AutoAction.AUTO_HARVEST, abi.encode(p), _harvestRef(T2), _pv());
    }

    function test_harvest_performanceAboveSigned_reverts() public {
        HarvestParams memory p = _harvestP(T2);
        p.performanceFeeX64 = G + P + 1;
        _expect(IOrderValidator.FeeAboveSigned.selector);
        _run(AutoAction.AUTO_HARVEST, abi.encode(p), _harvestRef(T2), _pv());
    }

    function test_harvest_wrongTarget_reverts() public {
        HarvestParams memory p = _harvestP(T2);
        p.nfpm = address(9);
        _expect(IOrderValidator.WrongTarget.selector);
        _run(AutoAction.AUTO_HARVEST, abi.encode(p), _harvestRef(T2), _pv());
    }

    // ---------- price refs ----------

    function test_exit_outOfPairWithoutRef_reverts() public {
        DecreaseAndSwapParams memory p = _exitP(LIQ, T2);
        p.swaps = _swap(T2);
        _expect(abi.encodeWithSelector(IOrderValidator.MissingPriceRef.selector, T2));
        _run(AutoAction.AUTO_EXIT, abi.encode(p), _exitOrder(NFPM, ID, T2, false), _pv());
    }

    function test_exit_outOfPairWithRef_passes() public view {
        DecreaseAndSwapParams memory p = _exitP(LIQ, T2);
        p.swaps = _swap(T2);
        OrderV6 memory o = _withPriceRef(_exitOrder(NFPM, ID, T2, false), T2, NFPM, T1, 500, 10);
        _run(AutoAction.AUTO_EXIT, abi.encode(p), o, _pv());
    }

    /// Native is priced when weth is a pool token.
    function test_exit_toNativeWhenWethInPair_passes() public view {
        PositionView memory pv = _pv();
        pv.position.key.token1 = WETH;
        DecreaseAndSwapParams memory p = _exitP(LIQ, address(0));
        p.swaps = _swap(address(0));
        _run(AutoAction.AUTO_EXIT, abi.encode(p), _exitOrder(NFPM, ID, address(0), false), pv);
    }

    function test_exit_toNativeWethUnpriced_reverts() public {
        DecreaseAndSwapParams memory p = _exitP(LIQ, address(0));
        _expect(abi.encodeWithSelector(IOrderValidator.MissingPriceRef.selector, address(0)));
        _run(AutoAction.AUTO_EXIT, abi.encode(p), _exitOrder(NFPM, ID, address(0), false), _pv());
    }

    function test_exit_toNativeWethRefd_passes() public view {
        OrderV6 memory o = _withPriceRef(_exitOrder(NFPM, ID, address(0), false), WETH, NFPM, T0, 3000, 60);
        _run(AutoAction.AUTO_EXIT, abi.encode(_exitP(LIQ, address(0))), o, _pv());
    }

    function test_exit_withdrawOnlyNeedsNoRef() public view {
        _run(AutoAction.AUTO_EXIT, abi.encode(_exitP(LIQ, address(0))), _exitOrder(NFPM, ID, T2, true), _pv());
    }

    function test_harvest_outOfPairWithoutRef_reverts() public {
        HarvestParams memory p = _harvestP(T2);
        p.swaps = _swap(T2);
        _expect(abi.encodeWithSelector(IOrderValidator.MissingPriceRef.selector, T2));
        _run(AutoAction.AUTO_HARVEST, abi.encode(p), _harvestOrder(NFPM, ID, T2, false), _pv());
    }

    function test_priceRef_pairNotInPosition_reverts() public {
        OrderV6 memory o = _withPriceRef(_compoundOrder(NFPM, ID), T2, NFPM, address(0x7000), 3000, 60);
        _expect(IOrderValidator.BadPriceRef.selector);
        _run(AutoAction.AUTO_COMPOUND, abi.encode(_compoundP()), o, _pv());
    }

    function test_priceRef_tokenIsPoolToken_reverts() public {
        OrderV6 memory o = _withPriceRef(_compoundOrder(NFPM, ID), T1, NFPM, T0, 3000, 60);
        _expect(IOrderValidator.BadPriceRef.selector);
        _run(AutoAction.AUTO_COMPOUND, abi.encode(_compoundP()), o, _pv());
    }

    function test_priceRef_nativeToken_reverts() public {
        OrderV6 memory o = _withPriceRef(_compoundOrder(NFPM, ID), address(0), NFPM, T0, 3000, 60);
        _expect(IOrderValidator.BadPriceRef.selector);
        _run(AutoAction.AUTO_COMPOUND, abi.encode(_compoundP()), o, _pv());
    }

    function test_compound_swapsUnpricedReward_reverts() public {
        PositionView memory pv = _pv();
        pv.reward = RW;
        CompoundParams memory p = _compoundP();
        p.swaps = _swap(T0);
        p.swaps[0].tokenIn = RW;
        _expect(IOrderValidator.UnpricedRewardSwap.selector);
        _run(AutoAction.AUTO_COMPOUND, abi.encode(p), _compoundOrder(NFPM, ID), pv);
    }

    function test_compound_rewardWithRef_swapPasses() public view {
        PositionView memory pv = _pv();
        pv.reward = RW;
        CompoundParams memory p = _compoundP();
        p.swaps = _swap(T0);
        p.swaps[0].tokenIn = RW;
        OrderV6 memory o = _withPriceRef(_compoundOrder(NFPM, ID), RW, NFPM, T0, 3000, 60);
        _run(AutoAction.AUTO_COMPOUND, abi.encode(p), o, pv);
    }

    function test_compound_rewardIsPoolToken_swapPasses() public view {
        PositionView memory pv = _pv();
        pv.reward = T0;
        CompoundParams memory p = _compoundP();
        p.swaps = _swap(T1);
        p.swaps[0].tokenIn = T0;
        _run(AutoAction.AUTO_COMPOUND, abi.encode(p), _compoundOrder(NFPM, ID), pv);
    }

    function test_harvest_unpricedRewardKeptAsPaid_passes() public view {
        PositionView memory pv = _pv();
        pv.reward = RW;
        _run(AutoAction.AUTO_HARVEST, abi.encode(_harvestP(address(0))), _harvestOrder(NFPM, ID, T2, true), pv);
    }

    function test_exit_swapsUnpricedReward_reverts() public {
        PositionView memory pv = _pv();
        pv.reward = RW;
        DecreaseAndSwapParams memory p = _exitP(LIQ, T1);
        p.swaps = _swap(T1);
        p.swaps[0].tokenIn = RW;
        _expect(IOrderValidator.UnpricedRewardSwap.selector);
        _run(AutoAction.AUTO_EXIT, abi.encode(p), _exitOrder(NFPM, ID, T1, false), pv);
    }

    // ---------- type gate ----------

    /// @dev Params that pass every check for `(orderType, action)`, or empty for a non-table pair.
    function _okData(uint8 orderType, uint8 action) internal pure returns (bytes memory) {
        if (orderType == OrderV6Enums.ORDER_REBALANCE && action == uint8(AutoAction.AUTO_ADJUST)) {
            return abi.encode(_adjust());
        }
        if (orderType == OrderV6Enums.ORDER_AUTO_EXIT && action == uint8(AutoAction.AUTO_EXIT)) {
            return abi.encode(_exitP(LIQ, T1));
        }
        if (orderType == OrderV6Enums.ORDER_RANGE_ORDER && action == uint8(AutoAction.AUTO_EXIT)) {
            return abi.encode(_exitP(LIQ, T1));
        }
        if (orderType == OrderV6Enums.ORDER_AUTO_COMPOUND && action == uint8(AutoAction.AUTO_COMPOUND)) {
            return abi.encode(_compoundP());
        }
        if (orderType == OrderV6Enums.ORDER_AUTO_HARVEST && action == uint8(AutoAction.AUTO_HARVEST)) {
            return abi.encode(_harvestP(T2));
        }
        return "";
    }

    function _orderOfType(uint8 t) internal view returns (OrderV6 memory) {
        if (t == OrderV6Enums.ORDER_REBALANCE) return _rebalance();
        if (t == OrderV6Enums.ORDER_RANGE_ORDER) return _rangeOrder(NFPM, ID, true);
        if (t == OrderV6Enums.ORDER_AUTO_COMPOUND) return _compoundOrder(NFPM, ID);
        if (t == OrderV6Enums.ORDER_AUTO_HARVEST) return _harvestRef(T2);
        return _exitOrder(NFPM, ID, T1, false);
    }

    function test_wrongActionForType_reverts() public {
        PositionView memory pv = _pv();
        uint256 passed;
        for (uint8 t; t < 5; ++t) {
            for (uint8 a; a < 4; ++a) {
                bytes memory data = _okData(t, a);
                bytes memory order = abi.encode(_orderOfType(t));
                if (data.length == 0) {
                    vm.expectRevert(IOrderValidator.ActionNotAllowed.selector);
                    v.validate(a, data, order, pv);
                } else {
                    v.validate(a, data, order, pv);
                    ++passed;
                }
            }
        }
        assertEq(passed, 5);
    }

    function test_unknownAction_reverts() public {
        vm.expectRevert(IOrderValidator.ActionNotAllowed.selector);
        v.validate(4, "", abi.encode(_rebalance()), _pv());
    }

    function test_maxPlatformFee_immutable() public view {
        assertEq(v.maxPlatformFeeX64(), P);
    }
}
