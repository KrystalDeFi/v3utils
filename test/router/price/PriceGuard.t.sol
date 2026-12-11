// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.0;

import "forge-std/Test.sol";
import {PriceGuard} from "../../../src/router/price/PriceGuard.sol";
import {IPriceGuard, GuardRequest, FlowReports} from "../../../src/router/interfaces/IPriceGuard.sol";
import {PriceMath} from "../../../src/router/price/PriceMath.sol";
import {Position, PoolKey} from "../../../src/router/RouterTypes.sol";
import {OrderV6, OrderV6Enums} from "../../../src/router/order/OrderV6.sol";
import {OrderV6Builder} from "../order/OrderV6Builder.sol";
import {MockToken, MockEnshrinedNative} from "../mocks/MockERC20.sol";
import {MockPriceAdapter} from "./MockPriceAdapter.sol";

contract PriceGuardTest is OrderV6Builder {
    uint64 constant PCT = 184467440737095516; // 1% (Q64)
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
    /// @dev Tokens `_paidUncapped` reports beyond the pool tokens, weth and native (ref tokens a test adds).
    address[] extraPaid;

    function setUp() public {
        guard = new PriceGuard(200);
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

    /// @dev Withdraw-only: the tests that use it value what the account is paid in any token. Conversion to a signed
    /// output token is tested on its own (`test_check_exitToToken_*`).
    function _exit() internal view returns (OrderV6 memory) {
        return _exitOrder(nfpm, ID, address(token1), true);
    }

    function _snap(GuardRequest memory r, OrderV6 memory o) internal view returns (bytes memory) {
        return guard.snapshot(r, abi.encode(o));
    }

    function _check(GuardRequest memory r, OrderV6 memory o, bytes memory pre, uint256 minted)
        internal
        view
        returns (uint256, uint256)
    {
        return _checkFees(r, o, pre, minted, new address[](0), new uint256[](0));
    }

    function _checkFees(
        GuardRequest memory r,
        OrderV6 memory o,
        bytes memory pre,
        uint256 minted,
        address[] memory feeTokens,
        uint256[] memory feeAmounts
    ) internal view returns (uint256, uint256) {
        (address[] memory pt, uint256[] memory pa) = _paidUncapped();
        return guard.check(
            r, abi.encode(o), pre, minted, _rep(new address[](0), new uint256[](0), feeTokens, feeAmounts, pt, pa)
        );
    }

    function _rep(
        address[] memory et,
        uint256[] memory ea,
        address[] memory ft,
        uint256[] memory fa,
        address[] memory pt,
        uint256[] memory pa
    ) internal pure returns (FlowReports memory) {
        return FlowReports(et, ea, ft, fa, pt, pa);
    }

    /// @dev A paid report that never binds: every token the tests hand the account, at a huge amount. Tests that are
    /// about valuation use it; the account-cap tests pass their own.
    function _paidUncapped() internal view returns (address[] memory t, uint256[] memory v) {
        uint256 n = 4 + extraPaid.length;
        t = new address[](n);
        v = new uint256[](n);
        (t[0], t[1], t[2], t[3]) = (address(token0), address(token1), weth, address(0));
        for (uint256 i; i < extraPaid.length; ++i) {
            t[4 + i] = extraPaid[i];
        }
        for (uint256 i; i < n; ++i) {
            v[i] = 1e60;
        }
    }

    function _none() internal pure returns (address[] memory t, uint256[] memory v) {
        t = new address[](0);
        v = new uint256[](0);
    }

    function _fees(address a, uint256 x, address b, uint256 y)
        internal
        pure
        returns (address[] memory t, uint256[] memory v)
    {
        t = new address[](2);
        v = new uint256[](2);
        (t[0], v[0], t[1], v[1]) = (a, x, b, y);
    }

    // ------------------------------------------------------------ conversion and re-deposit

    /// An exit signed to token1 that pays token0 raw is refused, though no value is lost.
    function test_check_exitToToken_unconverted_reverts() public {
        GuardRequest memory r = _req();
        OrderV6 memory o = _exitOrder(nfpm, ID, address(token1), false);
        bytes memory pre = _snap(r, o);
        (uint256 a0, uint256 a1) = PriceMath.amountsAt(0, TL, TU, L0);
        _setPos(ID, 0);
        token0.mint(account, a0);
        token1.mint(account, a1);
        vm.expectRevert(abi.encodeWithSelector(IPriceGuard.NotConverted.selector, _pv(L0), a0));
        _check(r, o, pre, 0);
    }

    /// The other token is allowed up to the signed slippage (1% here) of the value in.
    function test_check_exitToToken_dustWithinSlippage_passes() public {
        GuardRequest memory r = _req();
        OrderV6 memory o = _exitOrder(nfpm, ID, address(token1), false);
        bytes memory pre = _snap(r, o);
        uint256 pv = _pv(L0);
        _setPos(ID, 0);
        token1.mint(account, (pv * 995) / 1000);
        token0.mint(account, (pv * 4) / 1000);
        _check(r, o, pre, 0);
        token0.mint(account, (pv * 7) / 1000);
        vm.expectPartialRevert(IPriceGuard.NotConverted.selector);
        _check(r, o, pre, 0);
    }

    /// Native and weth are one output token.
    function test_check_exitToNative_wethCountsAsConverted() public {
        weth = address(token0);
        GuardRequest memory r = _req();
        OrderV6 memory o = _exitOrder(nfpm, ID, address(0), false);
        bytes memory pre = _snap(r, o);
        uint256 pv = _pv(L0);
        _setPos(ID, 0);
        token0.mint(account, pv / 2);
        vm.deal(account, pv / 2);
        _check(r, o, pre, 0);
    }

    /// A range order closing zero-to-one wants token1.
    function test_check_rangeOrder_unconverted_reverts() public {
        GuardRequest memory r = _req();
        OrderV6 memory o = _rangeOrder(nfpm, ID, true);
        bytes memory pre = _snap(r, o);
        _setPos(ID, 0);
        token0.mint(account, _pv(L0));
        vm.expectPartialRevert(IPriceGuard.NotConverted.selector);
        _check(r, o, pre, 0);
    }

    /// When the fee taker is the account its fees, in any token, are paid to it: the conversion check is skipped.
    function test_check_feeTakerIsAccount_conversionSkipped() public {
        GuardRequest memory r = _req();
        r.feeTaker = account;
        OrderV6 memory o = _exitOrder(nfpm, ID, address(token1), false);
        bytes memory pre = _snap(r, o);
        _setPos(ID, 0);
        token0.mint(account, _pv(L0));
        _check(r, o, pre, 0);
    }

    /// A rebalance that mints dust and pays the principal to the wallet is refused, though no value is lost.
    function test_check_rebalance_dustMint_reverts() public {
        GuardRequest memory r = _req();
        OrderV6 memory o = _rebalanceOrder(nfpm, ID, false);
        bytes memory pre = _snap(r, o);
        (uint256 a0, uint256 a1) = PriceMath.amountsAt(0, TL, TU, L0);
        _setPos(ID, 0);
        _setPos(MINTED, L0 / 1000);
        token0.mint(account, a0);
        token1.mint(account, a1);
        vm.expectPartialRevert(IPriceGuard.ShortRedeposit.selector);
        _check(r, o, pre, MINTED);
        _setPos(MINTED, (L0 * 995) / 1000); // the rest inside the signed slippage
        _check(r, o, pre, MINTED);
    }

    /// Fees charged on the principal are not expected in the new position.
    function test_check_rebalance_chargedFees_lowerTheBase() public {
        GuardRequest memory r = _req();
        OrderV6 memory o = _rebalanceOrder(nfpm, ID, false);
        bytes memory pre = _snap(r, o);
        uint256 fee = (_pv(L0) * 5) / 100;
        _setPos(ID, 0);
        _setPos(MINTED, (L0 * 95) / 100);
        token1.mint(feeTaker, fee);
        (address[] memory ft, uint256[] memory fa) = _fees(address(token1), fee, address(token0), 0);
        _checkFees(r, o, pre, MINTED, ft, fa);
    }

    /// Without `compoundFees` the collected pool fees go to the wallet and are not expected in the new position; with
    /// it they are.
    function test_check_rebalance_compoundFees_decidesTheBase() public {
        _rebalanceEarning(false);
        _setPos(ID, L0);
        _rebalanceEarning(true);
    }

    /// @dev A rebalance minting 99.5% of the principal after the position earned 10% of it in fees, paid to the
    /// account; reverts `ShortRedeposit` when the order compounds the fees.
    function _rebalanceEarning(bool compound) internal {
        GuardRequest memory r = _req();
        OrderV6 memory o = _rebalanceOrder(nfpm, ID, false);
        o.config.rebalanceConfig.compoundFees = compound;
        bytes memory pre = _snap(r, o);
        uint256 earned = _pv(L0) / 10;
        _setPos(ID, 0);
        _setPos(MINTED, (L0 * 995) / 1000);
        token1.mint(account, earned);
        (address[] memory et, uint256[] memory ea) = _fees(address(token1), earned, address(token0), 0);
        (address[] memory pt, uint256[] memory pa) = _paidUncapped();
        if (compound) vm.expectPartialRevert(IPriceGuard.ShortRedeposit.selector);
        guard.check(r, abi.encode(o), pre, MINTED, _rep(et, ea, new address[](0), new uint256[](0), pt, pa));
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
        extraPaid.push(tok);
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

    // No cap on the signed slippage (revised 2026-12-09): every order type snapshots at a 40% total.
    function test_snapshot_highSlippage_accepted() public view {
        GuardRequest memory r = _req();
        for (uint8 t; t <= 4; ++t) {
            OrderV6 memory o = _orderOfType(t);
            _setSlip(o, 30 * PCT, 10 * PCT);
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
        _setSlip(o2, 3 * PCT, 3 * PCT);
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

    // R1: the account's gain counts only up to what the flow reported paying it. A payout someone else triggers
    // mid-run (a vesting release to the account) cannot hide a short fill.
    function test_check_accountGain_cappedAtPaid_hidesNoShortFill() public {
        GuardRequest memory r = _req();
        OrderV6 memory o = _exit();
        bytes memory pre = _snap(r, o);
        (uint256 a0, uint256 a1) = PriceMath.amountsAt(0, TL, TU, L0);
        _setPos(ID, 0);
        // the flow paid 80% of the position; an outside payout tops the account up to 100%
        uint256 p0 = (a0 * 80) / 100;
        uint256 p1 = (a1 * 80) / 100;
        token0.mint(account, a0);
        token1.mint(account, a1);
        (address[] memory pt, uint256[] memory pa) = _fees(address(token0), p0, address(token1), p1);
        (address[] memory n, uint256[] memory na) = _none();
        vm.expectRevert(abi.encodeWithSelector(IPriceGuard.ValueLoss.selector, _pv(L0), p0 + p1));
        guard.check(r, abi.encode(o), pre, 0, _rep(n, na, n, na, pt, pa));
    }

    function test_check_accountGain_fullyPaid_passes() public {
        GuardRequest memory r = _req();
        OrderV6 memory o = _exit();
        bytes memory pre = _snap(r, o);
        (uint256 a0, uint256 a1) = PriceMath.amountsAt(0, TL, TU, L0);
        _setPos(ID, 0);
        uint256 p0 = (a0 * 995) / 1000;
        uint256 p1 = (a1 * 995) / 1000;
        token0.mint(account, p0);
        token1.mint(account, p1);
        (address[] memory pt, uint256[] memory pa) = _fees(address(token0), p0, address(token1), p1);
        (address[] memory n, uint256[] memory na) = _none();
        (, uint256 vout) = guard.check(r, abi.encode(o), pre, 0, _rep(n, na, n, na, pt, pa));
        assertEq(vout, p0 + p1);
    }

    /// @dev A reported payment the account's balance does not show (a transfer-fee token) counts only as received.
    function test_check_accountGain_belowPaid_countsGain() public {
        GuardRequest memory r = _req();
        OrderV6 memory o = _exit();
        bytes memory pre = _snap(r, o);
        (uint256 a0, uint256 a1) = PriceMath.amountsAt(0, TL, TU, L0);
        _setPos(ID, 0);
        token0.mint(account, (a0 * 995) / 1000);
        token1.mint(account, (a1 * 995) / 1000);
        (address[] memory pt, uint256[] memory pa) = _fees(address(token0), a0 * 2, address(token1), a1 * 2);
        (address[] memory n, uint256[] memory na) = _none();
        (, uint256 vout) = guard.check(r, abi.encode(o), pre, 0, _rep(n, na, n, na, pt, pa));
        assertEq(vout, (a0 * 995) / 1000 + (a1 * 995) / 1000);
    }

    /// @dev Native gained by the account counts only up to native reported paid, also when weth is priced.
    function test_check_accountNativeGain_cappedAtPaid() public {
        weth = address(token0);
        GuardRequest memory r = _req();
        OrderV6 memory o = _exit();
        bytes memory pre = _snap(r, o);
        (uint256 a0, uint256 a1) = PriceMath.amountsAt(0, TL, TU, L0);
        _setPos(ID, 0);
        token1.mint(account, (a1 * 995) / 1000);
        vm.deal(account, (a0 * 995) / 1000); // a native release nobody in the flow paid
        (address[] memory pt, uint256[] memory pa) = _fees(address(token1), (a1 * 995) / 1000, address(0), 0);
        (address[] memory n, uint256[] memory na) = _none();
        vm.expectPartialRevert(IPriceGuard.ValueLoss.selector);
        guard.check(r, abi.encode(o), pre, 0, _rep(n, na, n, na, pt, pa));
    }

    function test_check_paidLengthMismatch_reverts() public {
        GuardRequest memory r = _req();
        OrderV6 memory o = _exit();
        bytes memory pre = _snap(r, o);
        (address[] memory n, uint256[] memory na) = _none();
        vm.expectRevert(IPriceGuard.GuardMismatch.selector);
        guard.check(r, abi.encode(o), pre, 0, _rep(n, na, n, na, new address[](1), na));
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

    // A high signed slippage is still the bound: 20% + 10% lets a 29% short fill through and stops a 31% one.
    function test_check_highSlippage_enforced() public {
        GuardRequest memory r = _req();
        OrderV6 memory o = _exit();
        _setSlip(o, 20 * PCT, 10 * PCT);
        (uint256 a0, uint256 a1) = PriceMath.amountsAt(0, TL, TU, L0);

        uint256 snap = vm.snapshotState();
        bytes memory pre = _snap(r, o);
        _setPos(ID, 0);
        token0.mint(account, (a0 * 71) / 100);
        token1.mint(account, (a1 * 71) / 100);
        _check(r, o, pre, 0);
        vm.revertToState(snap);

        pre = _snap(r, o);
        _setPos(ID, 0);
        token0.mint(account, (a0 * 69) / 100);
        token1.mint(account, (a1 * 69) / 100);
        vm.expectPartialRevert(IPriceGuard.ValueLoss.selector);
        _check(r, o, pre, 0);
    }

    // A signed total of 100% or more accepts any loss and must not underflow.
    function test_check_toleranceAtOrAbove100pct_passes() public {
        GuardRequest memory r = _req();
        OrderV6 memory o = _exit();
        _setSlip(o, 60 * PCT, 50 * PCT);
        bytes memory pre = _snap(r, o);
        _setPos(ID, 0);
        (uint256 vin, uint256 vout) = _check(r, o, pre, 0);
        assertEq(vin, _pv(L0));
        assertEq(vout, 0);

        _setPos(ID, L0);
        _setSlip(o, type(uint64).max, type(uint64).max);
        pre = _snap(r, o);
        _setPos(ID, 0);
        _check(r, o, pre, 0);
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
        // unreported: the fee taker's gain is not credited
        vm.expectPartialRevert(IPriceGuard.ValueLoss.selector);
        _check(r, o, pre, 0);
        // reported as the fees the flow took: credited
        (address[] memory ft, uint256[] memory fa) =
            _fees(address(token0), (a0 * 20) / 1000, address(token1), (a1 * 20) / 1000);
        _checkFees(r, o, pre, 0, ft, fa);
    }

    // F2: a swap whose receiver the operator pointed at the fee taker is a loss, not a fee.
    function test_check_swapOutputToFeeTaker_reverts() public {
        GuardRequest memory r = _req();
        OrderV6 memory o = _exit();
        bytes memory pre = _snap(r, o);
        (uint256 a0, uint256 a1) = PriceMath.amountsAt(0, TL, TU, L0);
        _setPos(ID, 0);
        token0.mint(feeTaker, a0);
        token1.mint(feeTaker, a1);
        vm.expectPartialRevert(IPriceGuard.ValueLoss.selector);
        _check(r, o, pre, 0);
        // a small honest fee reported does not cover the diverted output
        (address[] memory ft, uint256[] memory fa) = _fees(address(token0), a0 / 100, address(token1), a1 / 100);
        vm.expectPartialRevert(IPriceGuard.ValueLoss.selector);
        _checkFees(r, o, pre, 0, ft, fa);
    }

    // The credit is per token: a reported token0 fee does not credit a token1 inflow.
    function test_check_feeCreditIsPerToken() public {
        GuardRequest memory r = _req();
        OrderV6 memory o = _exit();
        bytes memory pre = _snap(r, o);
        (uint256 a0, uint256 a1) = PriceMath.amountsAt(0, TL, TU, L0);
        _setPos(ID, 0);
        token0.mint(account, (a0 * 975) / 1000);
        token1.mint(account, (a1 * 975) / 1000);
        token0.mint(feeTaker, (a0 * 20) / 1000);
        token1.mint(feeTaker, (a1 * 20) / 1000);
        (address[] memory ft, uint256[] memory fa) = _fees(address(token0), a0, address(token0), a0);
        vm.expectPartialRevert(IPriceGuard.ValueLoss.selector); // token1 gain not reported
        _checkFees(r, o, pre, 0, ft, fa);
    }

    // F2: feeTaker == account counts the account once (its fees are in its own delta).
    function test_check_feeTakerIsAccount_countedOnce() public {
        GuardRequest memory r = _req();
        r.feeTaker = account;
        OrderV6 memory o = _exit();
        bytes memory pre = _snap(r, o);
        (uint256 a0, uint256 a1) = PriceMath.amountsAt(0, TL, TU, L0);
        _setPos(ID, 0);
        token0.mint(account, (a0 * 975) / 1000);
        token1.mint(account, (a1 * 975) / 1000);
        // double counting would credit the 97.5% twice (195%) and pass; counted once it is a loss, even with a report
        (address[] memory ft, uint256[] memory fa) = _fees(address(token0), a0, address(token1), a1);
        vm.expectPartialRevert(IPriceGuard.ValueLoss.selector);
        _checkFees(r, o, pre, 0, ft, fa);
        token0.mint(account, (a0 * 20) / 1000);
        token1.mint(account, (a1 * 20) / 1000);
        (uint256 vin, uint256 vout) = _checkFees(r, o, pre, 0, ft, fa);
        assertApproxEqRel(vout, vin * 995 / 1000, 1e15);
    }

    function test_check_mismatchedFeeArrays_reverts() public {
        GuardRequest memory r = _req();
        OrderV6 memory o = _exit();
        bytes memory pre = _snap(r, o);
        vm.expectRevert(IPriceGuard.GuardMismatch.selector);
        _checkFees(r, o, pre, 0, new address[](1), new uint256[](0));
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
        (uint256 vin,) = guard.check(
            r,
            abi.encode(o),
            pre,
            0,
            _rep(toks, amts, new address[](0), new uint256[](0), new address[](0), new uint256[](0))
        );
        assertEq(vin, 100e18);
        _setPos(ID, uint128(L0 + (98e18 * 1e18) / unit));
        vm.expectPartialRevert(IPriceGuard.ValueLoss.selector);
        guard.check(
            r,
            abi.encode(o),
            pre,
            0,
            _rep(toks, amts, new address[](0), new uint256[](0), new address[](0), new uint256[](0))
        );
    }

    function test_check_earnedOutOfSet_ignored() public view {
        GuardRequest memory r = _req();
        OrderV6 memory o = _compoundOrder(nfpm, ID);
        bytes memory pre = _snap(r, o);
        address[] memory toks = new address[](1);
        toks[0] = address(0xB0B);
        uint256[] memory amts = new uint256[](1);
        amts[0] = 100e18;
        (uint256 vin, uint256 vout) = guard.check(
            r,
            abi.encode(o),
            pre,
            0,
            _rep(toks, amts, new address[](0), new uint256[](0), new address[](0), new uint256[](0))
        );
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

    /// @dev An ENSHRINED exit (6-decimal view, nativeScale 1e12) whose position is gone; returns its fair amounts.
    function _enshrinedExit()
        internal
        returns (GuardRequest memory r, OrderV6 memory o, bytes memory pre, uint256 a0, uint256 a1)
    {
        MockEnshrinedNative nat = new MockEnshrinedNative(6);
        weth = address(nat);
        adapter.setPosition(ID, Position(PoolKey(address(nat), address(token1), 3000, 60, address(0)), TL, TU, L0));
        r = _req();
        r.nativeMode = 1;
        r.nativeScale = 1e12;
        o = _exit();
        pre = _snap(r, o);
        (a0, a1) = PriceMath.amountsAt(0, TL, TU, L0);
        adapter.setPosition(ID, Position(PoolKey(address(nat), address(token1), 3000, 60, address(0)), TL, TU, 0));
    }

    /// The router reports native it pays in wei; the cap must read it in view units. The flow pays 80% of the native
    /// leg and an outside payout tops the account up to 100%: the outside 20% is not credited.
    function test_enshrined_paidNativeWei_hidesNoShortFill() public {
        (GuardRequest memory r, OrderV6 memory o, bytes memory pre, uint256 a0, uint256 a1) = _enshrinedExit();
        uint256 p0 = (a0 * 80) / 100;
        uint256 p1 = (a1 * 995) / 1000;
        token1.mint(account, p1);
        vm.deal(account, a0 * 1e12);
        (address[] memory pt, uint256[] memory pa) = _fees(address(token1), p1, address(0), p0 * 1e12);
        (address[] memory n, uint256[] memory na) = _none();
        vm.expectPartialRevert(IPriceGuard.ValueLoss.selector);
        guard.check(r, abi.encode(o), pre, 0, _rep(n, na, n, na, pt, pa));
    }

    /// Paid partly as the view (view units) and partly as native (wei, not a multiple of the scale): both count.
    function test_enshrined_paidViewAndNativeWei_fullyCredited() public {
        (GuardRequest memory r, OrderV6 memory o, bytes memory pre, uint256 a0, uint256 a1) = _enshrinedExit();
        uint256 p0 = (a0 * 995) / 1000;
        uint256 p1 = (a1 * 995) / 1000;
        uint256 viaView = p0 / 2;
        uint256 nativeWei = (p0 - viaView) * 1e12 + 1;
        token1.mint(account, p1);
        vm.deal(account, viaView * 1e12 + nativeWei);
        address[] memory pt = new address[](3);
        uint256[] memory pa = new uint256[](3);
        (pt[0], pa[0], pt[1], pa[1], pt[2], pa[2]) = (address(token1), p1, weth, viaView, address(0), nativeWei);
        (address[] memory n, uint256[] memory na) = _none();
        (, uint256 vout) = guard.check(r, abi.encode(o), pre, 0, _rep(n, na, n, na, pt, pa));
        assertEq(vout, p0 + p1);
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
