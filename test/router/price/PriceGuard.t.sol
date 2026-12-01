// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.0;

import "forge-std/Test.sol";
import {PriceGuard} from "../../../src/router/price/PriceGuard.sol";
import {IPriceGuard, GuardRequest} from "../../../src/router/interfaces/IPriceGuard.sol";
import {PriceMath} from "../../../src/router/price/PriceMath.sol";
import {Position, PoolKey} from "../../../src/router/RouterTypes.sol";
import {OrderV6, OrderV6Enums} from "../../../src/router/order/OrderV6.sol";
import {OrderV6Builder} from "../order/OrderV6Builder.sol";
import {MockToken, MockEnshrinedNative} from "../mocks/MockERC20.sol";
import {MockPriceAdapter} from "./MockPriceAdapter.sol";

contract PriceGuardTest is OrderV6Builder {
    uint64 constant CAP = 922337203685477580; // 5%
    int24 constant TL = -1000;
    int24 constant TU = 1000;
    uint128 constant L0 = 1e18;
    uint256 constant ID = 7;
    uint256 constant MINTED = 8;

    PriceGuard guard;
    MockPriceAdapter adapter;
    MockToken token0;
    MockToken token1;
    address nfpm = address(0xF00D);
    address posPool = address(0xA001);
    address refPool = address(0xA002);
    address account = address(0xACC0);
    address feeTaker = address(0xFEE);
    address weth;

    function setUp() public {
        guard = new PriceGuard(200, CAP);
        adapter = new MockPriceAdapter();
        token0 = new MockToken("T0", 18);
        token1 = new MockToken("T1", 18);
        weth = address(0xDEAD); // not in the value set unless a test says so
        _setPos(ID, L0);
        adapter.setTicks(posPool, 0, 0);
    }

    // ------------------------------------------------------------ helpers

    function _setPos(uint256 id, uint128 liq) internal {
        adapter.setPosition(id, Position(PoolKey(address(token0), address(token1), 3000, 60, address(0)), TL, TU, liq));
    }

    function _req() internal view returns (GuardRequest memory r) {
        r.account = account;
        r.feeTaker = feeTaker;
        r.weth = weth;
        r.nativeMode = 0;
        r.nativeScale = 1;
        r.nfpm = nfpm;
        r.tokenId = ID;
        r.adapter = address(adapter);
        r.positionPool = posPool;
        r.refAdapters = new address[](0);
        r.refPools = new address[](0);
    }

    function _exit() internal view returns (OrderV6 memory) {
        return _exitOrder(nfpm, ID, address(token1), false);
    }

    function _snap(GuardRequest memory r, OrderV6 memory o) internal view returns (bytes memory) {
        return guard.snapshot(r, abi.encode(o));
    }

    function _check(GuardRequest memory r, OrderV6 memory o, bytes memory pre, uint256 minted)
        internal
        view
        returns (uint256, uint256)
    {
        return guard.check(r, abi.encode(o), pre, minted, new address[](0), new uint256[](0));
    }

    function _pv(uint128 liq) internal pure returns (uint256) {
        (uint256 a0, uint256 a1) = PriceMath.amountsAt(0, TL, TU, liq);
        return a0 + a1; // tick 0: price 1
    }

    function _withRef(GuardRequest memory r, OrderV6 memory o, address tok, address pair, int24 spot, int24 twap)
        internal
        returns (GuardRequest memory, OrderV6 memory)
    {
        o = _withPriceRef(o, tok, nfpm, pair, 3000, 60);
        r.refAdapters = new address[](1);
        r.refAdapters[0] = address(adapter);
        r.refPools = new address[](1);
        r.refPools[0] = refPool;
        adapter.setTicks(refPool, spot, twap);
        return (r, o);
    }

    function _setSlip(OrderV6 memory o, uint64 a, uint64 b) internal pure {
        uint8 t = o.orderType;
        if (t == OrderV6Enums.ORDER_REBALANCE) {
            o.config.rebalanceConfig.rebalanceAction.swapSlippageX64 = a;
            o.config.rebalanceConfig.rebalanceAction.liquiditySlippageX64 = b;
        } else if (t == OrderV6Enums.ORDER_RANGE_ORDER) {
            o.config.rangeOrderConfig.action.swapSlippageX64 = a;
            o.config.rangeOrderConfig.action.withdrawSlippageX64 = b;
        } else if (t == OrderV6Enums.ORDER_AUTO_COMPOUND) {
            o.config.autoCompoundConfig.action.poolSlippageX64 = a;
            o.config.autoCompoundConfig.action.swapSlippageX64 = b;
        } else if (t == OrderV6Enums.ORDER_AUTO_HARVEST) {
            o.config.autoHarvestConfig.action.swapSlippageX64 = a;
            o.config.autoHarvestConfig.action.liquiditySlippageX64 = b;
        } else {
            o.config.autoExitConfig.action.swapSlippageX64 = a;
            o.config.autoExitConfig.action.liquiditySlippageX64 = b;
        }
    }

    // ------------------------------------------------------------ snapshot

    function _orderOfType(uint8 t) internal view returns (OrderV6 memory) {
        if (t == OrderV6Enums.ORDER_REBALANCE) return _rebalanceOrder(nfpm, ID, false);
        if (t == OrderV6Enums.ORDER_RANGE_ORDER) return _rangeOrder(nfpm, ID, true);
        if (t == OrderV6Enums.ORDER_AUTO_COMPOUND) return _compoundOrder(nfpm, ID);
        if (t == OrderV6Enums.ORDER_AUTO_HARVEST) return _harvestOrder(nfpm, ID, address(token1), false);
        return _exit();
    }

    function test_snapshot_slippageAboveCap_reverts() public {
        GuardRequest memory r = _req();
        for (uint8 t; t <= 4; ++t) {
            OrderV6 memory o = _orderOfType(t);
            _setSlip(o, CAP - 5, 5); // == cap passes
            guard.snapshot(r, abi.encode(o));
            _setSlip(o, CAP - 5, 6); // cap + 1
            vm.expectRevert(IPriceGuard.SlippageTooHigh.selector);
            guard.snapshot(r, abi.encode(o));
        }
    }

    function test_snapshot_spotDeviation_reverts() public {
        GuardRequest memory r = _req();
        OrderV6 memory o = _exit();
        adapter.setTicks(posPool, 100 + 200, 100);
        _snap(r, o);
        adapter.setTicks(posPool, 100 - 200, 100);
        _snap(r, o);
        adapter.setTicks(posPool, 100 + 201, 100);
        vm.expectRevert(abi.encodeWithSelector(IPriceGuard.PriceDeviation.selector, posPool));
        _snap(r, o);
        adapter.setTicks(posPool, -100 - 201, -100);
        vm.expectRevert(abi.encodeWithSelector(IPriceGuard.PriceDeviation.selector, posPool));
        _snap(r, o);
    }

    function test_snapshot_refPoolDeviation_reverts() public {
        MockToken ref = new MockToken("R", 18);
        (GuardRequest memory r, OrderV6 memory o) = _withRef(_req(), _exit(), address(ref), address(token0), 5, 5);
        _snap(r, o);
        adapter.setTicks(refPool, 5 + 201, 5);
        vm.expectRevert(abi.encodeWithSelector(IPriceGuard.PriceDeviation.selector, refPool));
        _snap(r, o);
        adapter.setTicks(refPool, 5 - 201, 5);
        vm.expectRevert(abi.encodeWithSelector(IPriceGuard.PriceDeviation.selector, refPool));
        _snap(r, o);
    }

    /// @dev A recurring rebalance's order names the chain's root; the target may be a descendant (router lineage).
    function test_snapshot_orderOnAncestorToken_ok() public {
        GuardRequest memory r = _req();
        OrderV6 memory o = _exit();
        o.tokenId = r.tokenId + 1000;
        _snap(r, o);
    }

    function test_snapshot_refLengthMismatch_reverts() public {
        GuardRequest memory r = _req();
        OrderV6 memory o = _withPriceRef(_exit(), address(0x1), nfpm, address(token0), 3000, 60);
        vm.expectRevert(IPriceGuard.GuardMismatch.selector);
        _snap(r, o);
    }

    function test_snapshot_refPairNotPositionToken_reverts() public {
        MockToken ref = new MockToken("R", 18);
        (GuardRequest memory r, OrderV6 memory o) = _withRef(_req(), _exit(), address(ref), address(0xBEEF), 0, 0);
        vm.expectRevert(IPriceGuard.InvalidPriceRef.selector);
        _snap(r, o);
    }

    function test_check_differentOrder_reverts() public {
        GuardRequest memory r = _req();
        OrderV6 memory o = _exit();
        bytes memory pre = _snap(r, o);
        OrderV6 memory o2 = _exit();
        _setSlip(o2, CAP / 2, CAP / 2);
        vm.expectRevert(IPriceGuard.GuardMismatch.selector);
        _check(r, o2, pre, 0);
    }

    function test_check_differentRequest_reverts() public {
        GuardRequest memory r = _req();
        OrderV6 memory o = _exit();
        bytes memory pre = _snap(r, o);
        r.account = address(0xBAD);
        vm.expectRevert(IPriceGuard.GuardMismatch.selector);
        _check(r, o, pre, 0);
    }

    // ------------------------------------------------------------ check

    function test_check_exit_fairPasses() public {
        GuardRequest memory r = _req();
        OrderV6 memory o = _exit();
        bytes memory pre = _snap(r, o);
        (uint256 a0, uint256 a1) = PriceMath.amountsAt(0, TL, TU, L0);
        _setPos(ID, 0);
        token0.mint(account, (a0 * 995) / 1000);
        token1.mint(account, (a1 * 995) / 1000);
        (uint256 vin, uint256 vout) = _check(r, o, pre, 0);
        assertEq(vin, _pv(L0));
        assertEq(vout, (a0 * 995) / 1000 + (a1 * 995) / 1000);
    }

    function test_check_exit_burnedPosition_counts() public {
        GuardRequest memory r = _req();
        OrderV6 memory o = _exit();
        bytes memory pre = _snap(r, o);
        (uint256 a0, uint256 a1) = PriceMath.amountsAt(0, TL, TU, L0);
        adapter.setBurned(ID);
        token0.mint(account, a0);
        token1.mint(account, a1);
        (uint256 vin,) = _check(r, o, pre, 0);
        assertEq(vin, _pv(L0));
    }

    function test_check_exit_minOut1_reverts() public {
        GuardRequest memory r = _req();
        OrderV6 memory o = _exit();
        bytes memory pre = _snap(r, o);
        _setPos(ID, 0);
        token1.mint(account, 1);
        vm.expectRevert(abi.encodeWithSelector(IPriceGuard.ValueLoss.selector, _pv(L0), 1));
        _check(r, o, pre, 0);
    }

    function test_check_rebalance_mintAtPushedPrice_reverts() public {
        GuardRequest memory r = _req();
        OrderV6 memory o = _rebalanceOrder(nfpm, ID, false);
        bytes memory pre = _snap(r, o);
        _setPos(ID, 0);
        _setPos(MINTED, (L0 * 97) / 100); // worth 3% less at the fair price
        vm.expectPartialRevert(IPriceGuard.ValueLoss.selector);
        _check(r, o, pre, MINTED);
        _setPos(MINTED, (L0 * 995) / 1000);
        _check(r, o, pre, MINTED);
    }

    function test_check_feesToFeeTaker_notLoss() public {
        GuardRequest memory r = _req();
        OrderV6 memory o = _exit();
        bytes memory pre = _snap(r, o);
        (uint256 a0, uint256 a1) = PriceMath.amountsAt(0, TL, TU, L0);
        _setPos(ID, 0);
        token0.mint(account, (a0 * 975) / 1000);
        token1.mint(account, (a1 * 975) / 1000);
        vm.expectPartialRevert(IPriceGuard.ValueLoss.selector); // 2.5% short without the fee
        _check(r, o, pre, 0);
        token0.mint(feeTaker, (a0 * 20) / 1000);
        token1.mint(feeTaker, (a1 * 20) / 1000);
        _check(r, o, pre, 0);
    }

    function test_check_compound_earnings() public {
        GuardRequest memory r = _req();
        OrderV6 memory o = _compoundOrder(nfpm, ID);
        bytes memory pre = _snap(r, o);
        uint256 unit = _pv(1e18);
        address[] memory toks = new address[](1);
        toks[0] = address(token0);
        uint256[] memory amts = new uint256[](1);
        amts[0] = 100e18;
        // delta L worth 99.5 (of the 100 earned) passes; worth 98 reverts
        _setPos(ID, uint128(L0 + (99.5e18 * 1e18) / unit));
        (uint256 vin,) = guard.check(r, abi.encode(o), pre, 0, toks, amts);
        assertEq(vin, 100e18);
        _setPos(ID, uint128(L0 + (98e18 * 1e18) / unit));
        vm.expectPartialRevert(IPriceGuard.ValueLoss.selector);
        guard.check(r, abi.encode(o), pre, 0, toks, amts);
    }

    function test_check_earnedOutOfSet_ignored() public view {
        GuardRequest memory r = _req();
        OrderV6 memory o = _compoundOrder(nfpm, ID);
        bytes memory pre = _snap(r, o);
        address[] memory toks = new address[](1);
        toks[0] = address(0xB0B);
        uint256[] memory amts = new uint256[](1);
        amts[0] = 100e18;
        (uint256 vin, uint256 vout) = guard.check(r, abi.encode(o), pre, 0, toks, amts);
        assertEq(vin, 0);
        assertEq(vout, 0);
    }

    function test_check_refToken_valuedThroughPair() public {
        MockToken ref = new MockToken("R", 18);
        // ref/token0 pool at tick 6932 (~2x), token0/token1 at tick 0
        (GuardRequest memory r, OrderV6 memory o) = _withRef(_req(), _exit(), address(ref), address(token0), 6932, 6932);
        bytes memory pre = _snap(r, o);
        _setPos(ID, 0);
        uint256 unit = PriceMath.quote(
            0, PriceMath.quote(6932, 1e18, address(ref), address(token0)), address(token0), address(token1)
        );
        assertGt(unit, 1.9e18);
        uint256 want = (_pv(L0) * 995) / 1000;
        ref.mint(account, (want * 1e18) / unit);
        (, uint256 vout) = _check(r, o, pre, 0);
        assertApproxEqAbs(vout, want, 1e6);
        // half of it is a loss
        vm.prank(account);
        ref.transfer(address(1), (want * 1e18) / unit / 2);
        vm.expectPartialRevert(IPriceGuard.ValueLoss.selector);
        _check(r, o, pre, 0);
    }

    function test_check_outOfSetDust_notCounted() public {
        MockToken dust = new MockToken("D", 18);
        GuardRequest memory r = _req();
        OrderV6 memory o = _exit();
        bytes memory pre = _snap(r, o);
        _setPos(ID, 0);
        token1.mint(account, 1);
        dust.mint(account, 1e30);
        vm.expectRevert(abi.encodeWithSelector(IPriceGuard.ValueLoss.selector, _pv(L0), 1));
        _check(r, o, pre, 0);
    }

    function test_check_exitToNative_valued() public {
        weth = address(token0);
        GuardRequest memory r = _req();
        OrderV6 memory o = _exit();
        bytes memory pre = _snap(r, o);
        (uint256 a0, uint256 a1) = PriceMath.amountsAt(0, TL, TU, L0);
        _setPos(ID, 0);
        vm.expectPartialRevert(IPriceGuard.ValueLoss.selector); // nothing arrived yet
        _check(r, o, pre, 0);
        token1.mint(account, (a1 * 995) / 1000);
        vm.deal(account, (a0 * 995) / 1000); // native, priced as weth (= token0)
        (, uint256 vout) = _check(r, o, pre, 0);
        assertEq(vout, (a0 * 995) / 1000 + (a1 * 995) / 1000);
    }

    function test_enshrined_nativeCountedOnce() public {
        MockEnshrinedNative nat = new MockEnshrinedNative(6);
        weth = address(nat);
        adapter.setPosition(ID, Position(PoolKey(address(nat), address(token1), 3000, 60, address(0)), TL, TU, L0));
        GuardRequest memory r = _req();
        r.nativeMode = 1;
        r.nativeScale = 1e12;
        OrderV6 memory o = _exit();
        bytes memory pre = _snap(r, o);
        (uint256 a0, uint256 a1) = PriceMath.amountsAt(0, TL, TU, L0);
        adapter.setPosition(ID, Position(PoolKey(address(nat), address(token1), 3000, 60, address(0)), TL, TU, 0));
        token1.mint(account, (a1 * 995) / 1000);
        vm.deal(account, ((a0 * 995) / 1000) * 1e12); // weth.balanceOf(account) rises too; counted once
        (, uint256 vout) = _check(r, o, pre, 0);
        assertEq(vout, (a0 * 995) / 1000 + (a1 * 995) / 1000);
    }

    function test_check_valueInZero_passes() public {
        _setPos(ID, 0);
        GuardRequest memory r = _req();
        OrderV6 memory o = _exit();
        bytes memory pre = _snap(r, o);
        token1.mint(account, 5);
        (uint256 vin, uint256 vout) = _check(r, o, pre, 0);
        assertEq(vin, 0);
        assertEq(vout, 5);
    }

    function test_snapshot_nativePriceRef_reverts() public {
        weth = address(token0);
        (GuardRequest memory r, OrderV6 memory o) = _withRef(_req(), _exit(), address(0), address(token0), 0, 0);
        vm.expectRevert(IPriceGuard.InvalidPriceRef.selector);
        _snap(r, o);
    }

    function test_snapshot_valueSetHasNoDuplicates() public {
        weth = address(token0);
        MockToken ref = new MockToken("R", 18);
        GuardRequest memory r2 = _req();
        OrderV6 memory o2 = _withPriceRef(_exit(), address(ref), nfpm, address(token0), 3000, 60);
        o2 = _withPriceRef(o2, weth, nfpm, address(token1), 3000, 60);
        r2.refAdapters = new address[](2);
        r2.refAdapters[0] = address(adapter);
        r2.refAdapters[1] = address(adapter);
        r2.refPools = new address[](2);
        r2.refPools[0] = refPool;
        r2.refPools[1] = address(0xA003);
        PriceGuard.Pre memory p = abi.decode(_snap(r2, o2), (PriceGuard.Pre));
        for (uint256 i; i < p.tokens.length; ++i) {
            for (uint256 j = i + 1; j < p.tokens.length; ++j) {
                assertTrue(p.tokens[i] != p.tokens[j]);
            }
        }
    }
}
