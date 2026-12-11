// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.0;

import {Vm} from "forge-std/Vm.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC721/IERC721.sol";
import "v3-periphery/interfaces/INonfungiblePositionManager.sol";
import {TickMath} from "v3-core/libraries/TickMath.sol";
import {IUniswapV3Factory} from "v3-core/interfaces/IUniswapV3Factory.sol";
import {IUniswapV3Pool} from "v3-core/interfaces/IUniswapV3Pool.sol";
import {OrderV6} from "../../../src/router/order/OrderV6.sol";
import {PriceMath} from "../../../src/router/price/PriceMath.sol";
import {IAdapter} from "../../../src/router/interfaces/IAdapter.sol";
import {IPriceGuard} from "../../../src/router/interfaces/IPriceGuard.sol";
import {IRouterErrors} from "../../../src/router/IRouterErrors.sol";
import {ICoreModify} from "../../../src/router/interfaces/ICoreModify.sol";
import {CoreModify} from "../../../src/router/modules/CoreModify.sol";
import {
    AutoAction,
    PoolKey,
    SwapParams,
    IncreaseParams,
    DecreaseParams,
    AdjustRangeParams,
    DecreaseAndSwapParams,
    CompoundParams
} from "../../../src/router/RouterTypes.sol";
import {MockSwapRouter} from "../mocks/MockSwapRouter.sol";
import {PoolSwapper} from "../adapters/AdapterConformance.sol";
import {UniV3FlowBase} from "../flows/UniV3FlowBase.sol";
import {RebalanceMath} from "../flows/RebalanceMath.sol";
import {AeroFarmBase} from "../farms/AeroFarmBase.sol";
import {AutomationOrders} from "../Automation.t.sol";

/// @dev Swaps on a v3 pool, from its own balance, until the price reaches `limit` (a real swap that pushes the pool).
contract LimitSwapper {
    function push(address pool, bool zeroForOne, uint160 limit, address token0, address token1) external {
        IUniswapV3Pool(pool).swap(address(this), zeroForOne, int256(1e30), limit, abi.encode(token0, token1));
    }

    function uniswapV3SwapCallback(int256 d0, int256 d1, bytes calldata data) external {
        (address t0, address t1) = abi.decode(data, (address, address));
        if (d0 > 0) IERC20(t0).transfer(msg.sender, uint256(d0));
        if (d1 > 0) IERC20(t1).transfer(msg.sender, uint256(d1));
    }
}

/// @dev What a run emitted, decoded from the recorded logs.
/// @dev A vesting stand-in: anyone can release what is vested to the beneficiary, as OZ `VestingWallet.release` allows.
contract MockVesting {
    address public immutable token;
    address public immutable beneficiary;

    constructor(address token_, address beneficiary_) {
        token = token_;
        beneficiary = beneficiary_;
    }

    function release() external {
        IERC20(token).transfer(beneficiary, IERC20(token).balanceOf(address(this)));
    }
}

abstract contract RunLogs is AutomationOrders {
    bytes32 internal constant VALUE_CHECKED = keccak256("ValueChecked(address,bytes32,uint256,uint256)");
    bytes32 internal constant TWAP_WARMING = keccak256("TwapWarming(address,bytes32,address)");

    function _valueChecked(Vm.Log[] memory logs) internal pure returns (uint256 valueIn, uint256 valueOut) {
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].topics[0] == VALUE_CHECKED) return abi.decode(logs[i].data, (uint256, uint256));
        }
        revert("no ValueChecked");
    }

    function _count(Vm.Log[] memory logs, bytes32 topic) internal pure returns (uint256 n) {
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].topics[0] == topic) n++;
        }
    }
}

/// @notice Price enforcement end to end on an Arbitrum fork: real `OrderValidator`, real `PriceGuard(200)`, the
/// UniV3 adapter and a mock swap router the operator's calldata runs through. Orders tolerate 1% (0.5% + 0.5%).
contract PriceEnforcementTest is UniV3FlowBase, RunLogs {
    uint64 internal constant PERF_FEE_X64 = 1844674407370955161; // 10%
    address internal constant POOL = 0xC6962004f452bE9203591991D15f6b388e09E8D0;

    uint256 internal aliceKey;
    MockSwapRouter internal swapper;
    address internal trader = makeAddr("peTrader");

    function setUp() public override {
        super.setUp();
        (, aliceKey) = makeAddrAndKey("cmAlice");
        CoreModify coreModify = new CoreModify();
        _registerModule(ICoreModify.decreaseAndSwap.selector, address(coreModify));
        _registerModule(ICoreModify.adjustRange.selector, address(coreModify));
        _registerModule(ICoreModify.compound.selector, address(coreModify));
        _registerModule(ICoreModify.harvest.selector, address(coreModify));
        _setValidator();
        swapper = new MockSwapRouter();
        vm.prank(routerAdmin);
        router.setSwapRouter(address(swapper));
        deal(WETH, address(swapper), 1_000 ether);
        deal(USDC, address(swapper), 1_000_000_000e6);
    }

    // ------------------------------------------------------------------ helpers

    function _exitParams(uint256 tokenId, SwapParams[] memory swaps)
        internal
        view
        returns (DecreaseAndSwapParams memory p)
    {
        p.nfpm = NFPM;
        p.tokenId = tokenId;
        p.decrease =
            DecreaseParams({liquidity: type(uint128).max, amount0Min: 0, amount1Min: 0, deadline: block.timestamp});
        p.destToken = WETH;
        p.swaps = swaps;
    }

    function _swapUsdcToWeth(bytes memory data) internal pure returns (SwapParams[] memory swaps) {
        swaps = new SwapParams[](1);
        swaps[0] = SwapParams({tokenIn: USDC, amountIn: 0, tokenOut: WETH, amountOutMin: 0, swapData: data});
    }

    /// @dev A USDC -> WETH fill at the pool's TWAP, `shortBps` basis points short of it.
    function _fillAtTwap(address pool_, uint256 shortBps) internal view returns (bytes memory) {
        (, int24 twap) = IAdapter(adapter).poolTicks(pool_);
        uint256 perUnit = PriceMath.quote(twap, 1e12, USDC, WETH); // WETH wei for 1e12 USDC units
        return abi.encodeCall(MockSwapRouter.swapAt, (USDC, WETH, perUnit * (10_000 - shortBps) / 10_000, 1e12));
    }

    function _adjustParams(uint256 tokenId) internal view returns (AdjustRangeParams memory p) {
        p.nfpm = NFPM;
        p.tokenId = tokenId;
        p.swaps = new SwapParams[](0);
        p.mint.tickLower = -199000;
        p.mint.tickUpper = -197000;
        p.mint.deadline = block.timestamp;
        p.compoundFees = true;
    }

    function _run(uint256 tokenId, AutoAction action, bytes memory data) internal returns (bytes memory) {
        return _auto(aliceKey, alice, NFPM, tokenId, action, data);
    }

    function _freshPool() internal returns (PoolKey memory key, address pool_) {
        IUniswapV3Factory factory = IUniswapV3Factory(INonfungiblePositionManager(NFPM).factory());
        vm.prank(factory.owner());
        factory.enableFeeAmount(888, 10);
        key = _key();
        key.fee = 888;
        pool_ = factory.createPool(WETH, USDC, 888);
        (uint160 price,,,,,,) = IUniswapV3Pool(POOL).slot0();
        IUniswapV3Pool(pool_).initialize(price);
    }

    /// @dev Alice's in-range position on `fee`'s pool, minted straight on the NFPM, router approved for her NFTs.
    function _positionOn(uint24 fee) internal returns (uint256 tokenId) {
        deal(WETH, alice, IN_WETH);
        deal(USDC, alice, IN_USDC);
        vm.startPrank(alice);
        IERC20(WETH).approve(NFPM, IN_WETH);
        IERC20(USDC).approve(NFPM, IN_USDC);
        (tokenId,,,) = INonfungiblePositionManager(NFPM)
            .mint(
                INonfungiblePositionManager.MintParams({
                token0: WETH,
                token1: USDC,
                fee: fee,
                tickLower: IN_LOWER,
                tickUpper: IN_UPPER,
                amount0Desired: IN_WETH,
                amount1Desired: IN_USDC,
                amount0Min: 0,
                amount1Min: 0,
                recipient: alice,
                deadline: block.timestamp
            })
            );
        IERC721(NFPM).setApprovalForAll(address(router), true);
        vm.stopPrank();
    }

    /// @dev What a full decrease + collect yields now (principal plus fees), as alice; state reverted.
    function _collectable(uint256 tokenId) internal returns (uint256 a0, uint256 a1) {
        uint256 snap = vm.snapshotState();
        vm.startPrank(alice);
        (a0, a1) = INonfungiblePositionManager(NFPM)
            .collect(INonfungiblePositionManager.CollectParams(tokenId, alice, type(uint128).max, type(uint128).max));
        vm.stopPrank();
        vm.revertToState(snap);
    }

    // ------------------------------------------------------------------ exits

    /// @dev The operator's exit swap pays 1 wei for the whole USDC leg: the run reverts.
    function test_forgedExit_minOut1_reverts() public {
        (uint256 tokenId,) = _aliceMints();
        bytes memory data = abi.encode(
            _exitParams(tokenId, _swapUsdcToWeth(abi.encodeCall(MockSwapRouter.swap, (USDC, WETH, uint256(1)))))
        );
        (bytes memory order, bytes memory sig) =
            _signV6(router, aliceKey, _orderFor(AutoAction.AUTO_EXIT, NFPM, tokenId, data));
        vm.expectPartialRevert(IPriceGuard.ValueLoss.selector);
        _autoWith(alice, NFPM, tokenId, AutoAction.AUTO_EXIT, data, order, sig);
        assertGt(_liquidityOf(tokenId), 0, "nothing moved");
    }

    /// @dev A fill 0.3% under the TWAP is inside the signed tolerance: the exit runs.
    function test_exit_honest_passes() public {
        (uint256 tokenId,) = _aliceMints();
        bytes memory data = abi.encode(_exitParams(tokenId, _swapUsdcToWeth(_fillAtTwap(POOL, 30))));
        vm.recordLogs();
        _run(tokenId, AutoAction.AUTO_EXIT, data);
        (uint256 valueIn, uint256 valueOut) = _valueChecked(vm.getRecordedLogs());
        assertEq(_liquidityOf(tokenId), 0, "exited");
        assertLt(valueOut, valueIn, "the 0.3% shortfall is visible");
        assertGt(valueOut, valueIn * 99 / 100, "inside 1%");
    }

    // ------------------------------------------------------------------ R1: outside payouts

    /// @dev A 19% short fill whose shortfall is topped up by a payout the user was already owed, released mid-swap by
    /// operator-chosen code: the account's balance looks whole, but only what the flow paid it counts.
    function test_exit_shortFillHiddenByOwedPayout_reverts() public {
        (uint256 tokenId,) = _aliceMints();
        (, int24 twap) = IAdapter(adapter).poolTicks(POOL);
        uint256 owed = 100 ether; // far more than the shortfall: the old wallet-delta check passed this run
        MockVesting vesting = new MockVesting(WETH, alice);
        deal(WETH, address(vesting), owed);

        uint256 perUnit = PriceMath.quote(twap, 1e12, USDC, WETH);
        bytes memory swapData = abi.encodeCall(
            MockSwapRouter.swapAtAndCall,
            (USDC, WETH, perUnit * 81 / 100, 1e12, address(vesting), abi.encodeCall(MockVesting.release, ()))
        );
        bytes memory data = abi.encode(_exitParams(tokenId, _swapUsdcToWeth(swapData)));
        (bytes memory order, bytes memory sig) =
            _signV6(router, aliceKey, _orderFor(AutoAction.AUTO_EXIT, NFPM, tokenId, data));
        vm.expectPartialRevert(IPriceGuard.ValueLoss.selector);
        _autoWith(alice, NFPM, tokenId, AutoAction.AUTO_EXIT, data, order, sig);
        assertEq(IERC20(WETH).balanceOf(address(vesting)), owed, "payout not released");
    }

    /// @dev Control: the same outside payout next to an honest fill neither helps nor hurts.
    function test_exit_honestFillWithOwedPayout_passes() public {
        (uint256 tokenId,) = _aliceMints();
        MockVesting vesting = new MockVesting(WETH, alice);
        deal(WETH, address(vesting), 1 ether);
        (, int24 twap) = IAdapter(adapter).poolTicks(POOL);
        uint256 perUnit = PriceMath.quote(twap, 1e12, USDC, WETH);
        bytes memory swapData = abi.encodeCall(
            MockSwapRouter.swapAtAndCall,
            (USDC, WETH, perUnit * 9970 / 10_000, 1e12, address(vesting), abi.encodeCall(MockVesting.release, ()))
        );
        bytes memory data = abi.encode(_exitParams(tokenId, _swapUsdcToWeth(swapData)));
        vm.recordLogs();
        _run(tokenId, AutoAction.AUTO_EXIT, data);
        (uint256 valueIn, uint256 valueOut) = _valueChecked(vm.getRecordedLogs());
        assertEq(_liquidityOf(tokenId), 0, "exited");
        assertLt(valueOut, valueIn, "the payout is not credited");
        assertGt(valueOut, valueIn * 99 / 100, "inside 1%");
    }

    // ------------------------------------------------------------------ sandwich

    /// @dev A real swap moves the pool 3% (> 200 ticks) right before the run: spot and TWAP disagree, nothing runs.
    function test_rebalance_sandwich_reverts() public {
        (uint256 tokenId,) = _aliceMints();
        (int24 spot,) = IAdapter(adapter).poolTicks(POOL);
        LimitSwapper pusher = new LimitSwapper();
        deal(WETH, address(pusher), 1_000_000 ether);
        deal(USDC, address(pusher), 1_000_000_000e6);
        pusher.push(POOL, true, TickMath.getSqrtRatioAtTick(spot - 320), WETH, USDC);
        (int24 pushed,) = IAdapter(adapter).poolTicks(POOL);
        assertLt(pushed, spot - 300, "pool pushed more than 3%");

        bytes memory data = abi.encode(_adjustParams(tokenId));
        (bytes memory order, bytes memory sig) =
            _signV6(router, aliceKey, _orderFor(AutoAction.AUTO_ADJUST, NFPM, tokenId, data));
        vm.expectRevert(abi.encodeWithSelector(IPriceGuard.PriceDeviation.selector, POOL));
        _autoWith(alice, NFPM, tokenId, AutoAction.AUTO_ADJUST, data, order, sig);
        assertGt(_liquidityOf(tokenId), 0, "position untouched");
    }

    /// @dev An adjustRange whose USDC -> WETH swap step is also a sandwich: it executes at the price `push` ticks above
    /// the pool's, and leaves the pool there (a real swap), before `adjustRange` mints. The push happens AFTER the
    /// spot gate ran, so the gate cannot see it; only the whole-action value check can. `push == 0`: an honest swap.
    function _midFlowSandwich(uint256 tokenId, int24 push, uint256 usdcIn)
        internal
        returns (bytes memory data, bytes memory order, bytes memory sig)
    {
        (int24 spot, int24 twap) = IAdapter(adapter).poolTicks(POOL);
        deal(WETH, address(swapper), 1_000_000 ether);
        deal(USDC, address(swapper), 1_000_000_000e6);
        AdjustRangeParams memory p = _adjustParams(tokenId);
        p.swaps = new SwapParams[](1);
        p.swaps[0] = SwapParams({tokenIn: USDC, amountIn: usdcIn, tokenOut: WETH, amountOutMin: 0, swapData: ""});
        p.swaps[0].swapData = push == 0
            ? abi.encodeCall(MockSwapRouter.swapExact, (USDC, usdcIn, WETH, PriceMath.quote(twap, usdcIn, USDC, WETH)))
            : abi.encodeCall(
                MockSwapRouter.swapAndPush,
                (
                    USDC,
                    usdcIn,
                    WETH,
                    PriceMath.quote(spot + push, usdcIn, USDC, WETH),
                    POOL,
                    false,
                    TickMath.getSqrtRatioAtTick(spot + push)
                )
            );
        data = abi.encode(p);
        (order, sig) = _signV6(router, aliceKey, _orderFor(AutoAction.AUTO_ADJUST, NFPM, tokenId, data));
    }

    /// @dev A mid-flow push of 6% is caught by the value check (the swap fills 6% short of the TWAP).
    function test_rebalance_midFlowSandwich_reverts() public {
        (uint256 tokenId,) = _aliceMints();
        (bytes memory data, bytes memory order, bytes memory sig) = _midFlowSandwich(tokenId, 600, 2_000e6);
        vm.expectPartialRevert(IPriceGuard.ValueLoss.selector);
        _autoWith(alice, NFPM, tokenId, AutoAction.AUTO_ADJUST, data, order, sig);
        assertGt(_liquidityOf(tokenId), 0, "position untouched");
    }

    /// @dev The USDC leg that re-deposits the whole principal (about 68 USDC at the pin).
    function _honestLeg(uint256 tokenId) internal view returns (uint256 usdcIn) {
        bool wethIn;
        (wethIn, usdcIn) = _balancing(tokenId, -199000, -197000);
        assertFalse(wethIn, "fixture: the honest swap is USDC in");
    }

    /// @dev The honest control: the balancing swap at the TWAP, no push.
    function test_rebalance_midFlowSandwich_control_passes() public {
        (uint256 tokenId,) = _aliceMints();
        (bytes memory data, bytes memory order, bytes memory sig) = _midFlowSandwich(tokenId, 0, _honestLeg(tokenId));
        _autoWith(alice, NFPM, tokenId, AutoAction.AUTO_ADJUST, data, order, sig);
    }

    /// @dev A ~150 tick (1.5%) mid-flow push on the honest leg loses less value than the signed 1%, but the mint at the
    /// pushed price takes a different mix, so more than the signed slippage of the principal is left in the wallet:
    /// the re-deposit bound refuses it.
    function test_rebalance_midFlowSandwich_smallPush_shortRedeposit() public {
        (uint256 tokenId,) = _aliceMints();
        (bytes memory data, bytes memory order, bytes memory sig) = _midFlowSandwich(tokenId, 150, _honestLeg(tokenId));
        vm.expectPartialRevert(IPriceGuard.ShortRedeposit.selector);
        _autoWith(alice, NFPM, tokenId, AutoAction.AUTO_ADJUST, data, order, sig);
    }

    // ------------------------------------------------------------------ fresh pool

    /// @dev A position on a new pool: the first run only warms the pool (TwapWarming, nothing else changes, the
    /// one-shot order stays unused); once two swaps 61 s apart have filled the history the same order runs.
    function test_freshPool_warmsThenRuns() public {
        (, address pool_) = _freshPool();
        uint256 tokenId = _positionOn(888);
        uint128 liquidity = _liquidityOf(tokenId);
        bytes memory data = abi.encode(_exitParams(tokenId, new SwapParams[](0)));
        // withdraw-only: the exit pays both tokens as they come
        (bytes memory order, bytes memory sig) = _signV6(router, aliceKey, _exitOrder(NFPM, tokenId, WETH, true));
        bytes32 digest = router.hashOrder(order);

        vm.expectEmit(true, true, false, true, address(router));
        emit TwapWarming(alice, digest, pool_);
        vm.recordLogs();
        _autoWith(alice, NFPM, tokenId, AutoAction.AUTO_EXIT, data, order, sig);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(_count(logs, VALUE_CHECKED), 0, "no flow ran");
        assertEq(_liquidityOf(tokenId), liquidity, "position untouched");
        assertFalse(router.isOrderUsed(alice, digest), "one-shot order unused");

        PoolSwapper sw = new PoolSwapper();
        deal(WETH, address(sw), 1e18);
        deal(USDC, address(sw), 1e9);
        vm.warp(block.timestamp + 1);
        sw.swap(pool_, true, 1e12);
        vm.warp(block.timestamp + 61);
        sw.swap(pool_, false, 1e3);

        data = abi.encode(_exitParams(tokenId, new SwapParams[](0))); // fresh deadline
        vm.recordLogs();
        _autoWith(alice, NFPM, tokenId, AutoAction.AUTO_EXIT, data, order, sig);
        logs = vm.getRecordedLogs();
        assertEq(_count(logs, VALUE_CHECKED), 1, "ran once warm");
        assertEq(_count(logs, TWAP_WARMING), 0, "not warming");
        assertEq(_liquidityOf(tokenId), 0, "exited");
        assertTrue(router.isOrderUsed(alice, digest), "one-shot order used");
    }

    event TwapWarming(address indexed account, bytes32 indexed digest, address pool);

    // ------------------------------------------------------------------ spacing

    /// @dev `_adjustParams` plus a spot fill on the mock router that re-deposits the whole principal.
    function _balancedAdjust(uint256 tokenId) internal view returns (AdjustRangeParams memory p) {
        p = _adjustParams(tokenId);
        (bool wethIn, uint256 amountIn) = _balancing(tokenId, p.mint.tickLower, p.mint.tickUpper);
        if (amountIn == 0) return p;
        (uint160 sqrtP,,) = _principalOf(tokenId);
        (address tIn, address tOut, uint256 out) = wethIn
            ? (WETH, USDC, RebalanceMath.quote0(sqrtP, amountIn))
            : (USDC, WETH, RebalanceMath.quote1(sqrtP, amountIn));
        p.swaps = new SwapParams[](1);
        p.swaps[0] = SwapParams({
            tokenIn: tIn,
            amountIn: amountIn,
            tokenOut: tOut,
            amountOutMin: 0,
            swapData: abi.encodeCall(MockSwapRouter.swapExact, (tIn, amountIn, tOut, out))
        });
    }

    /// @dev A recurring rebalance with timeBuffer 600: the next run, on the new position, waits the buffer out.
    function test_recurringRebalance_spacedByTimeBuffer() public {
        (uint256 r,) = _aliceMints();
        bytes memory data = abi.encode(_balancedAdjust(r));
        OrderV6 memory o = _orderFor(AutoAction.AUTO_ADJUST, NFPM, r, data);
        o.config.rebalanceConfig.rebalanceCondition.timeBuffer = 600;
        (bytes memory order, bytes memory sig) = _signV6(router, aliceKey, o);

        (uint256 r1,) =
            abi.decode(_autoWith(alice, NFPM, r, AutoAction.AUTO_ADJUST, data, order, sig), (uint256, uint128));
        data = abi.encode(_balancedAdjust(r1));
        vm.expectRevert(IRouterErrors.TooSoon.selector);
        _autoWith(alice, NFPM, r1, AutoAction.AUTO_ADJUST, data, order, sig);
        vm.warp(block.timestamp + 599);
        vm.expectRevert(IRouterErrors.TooSoon.selector);
        _autoWith(alice, NFPM, r1, AutoAction.AUTO_ADJUST, data, order, sig);
        vm.warp(block.timestamp + 1);
        data = abi.encode(_balancedAdjust(r1)); // fresh deadline
        (uint256 r2,) =
            abi.decode(_autoWith(alice, NFPM, r1, AutoAction.AUTO_ADJUST, data, order, sig), (uint256, uint128));
        assertTrue(r2 != r1, "ran after the buffer");
    }

    // ------------------------------------------------------------------ gross fees

    /// @dev A compound with a 10% performance fee reports the GROSS fees collected as earnings: `valueIn` is exactly
    /// their TWAP value (net, or none, would fail this).
    function test_compound_reportsGrossFees() public {
        (uint256 tokenId,) = _aliceMints();
        uint256 usdcOut = _poolSwap(trader, WETH, USDC, 100 ether);
        _poolSwap(trader, USDC, WETH, usdcOut);
        (uint256 f0, uint256 f1) = _collectable(tokenId);
        assertGt(f0, 0);
        assertGt(f1, 0);
        (, int24 twap) = IAdapter(adapter).poolTicks(POOL);
        uint256 gross = PriceMath.quote(twap, f0, WETH, USDC) + f1;

        CompoundParams memory p = CompoundParams({
            nfpm: NFPM,
            tokenId: tokenId,
            swaps: new SwapParams[](0),
            increase: IncreaseParams({minLiquidity: 0, deadline: block.timestamp}),
            performanceFeeX64: PERF_FEE_X64,
            gasFeeX64: 0
        });
        vm.recordLogs();
        _run(tokenId, AutoAction.AUTO_COMPOUND, abi.encode(p));
        (uint256 valueIn, uint256 valueOut) = _valueChecked(vm.getRecordedLogs());
        assertGt(_bal(WETH, routerFeeTaker), 0, "performance fee taken");
        assertEq(valueIn, gross, "valueIn is the gross fee value");
        assertGt(valueOut, valueIn * 99 / 100);
    }
}

/// @notice Staked emissions under price enforcement on a Base fork (new Aero, AERO/WETH tickSpacing 200 whose pool
/// token IS the gauge's reward). Run with `FOUNDRY_EVM_VERSION=cancun`.
contract PriceEnforcementAeroTest is AeroFarmBase, RunLogs {
    address internal constant POOL_AW = 0xc85D5CB72d1aaD6f152A8decAd228AE4A59Ac9B3;
    address internal constant GAUGE_AW = 0xb1b27a2fa4E67a6d0Ee1aA9De97c8b1DDF54FDD4;
    int24 internal constant TS_AW = 200;

    uint256 internal stakerKey;

    function setUp() public {
        _setUpAero(false);
        (, stakerKey) = makeAddrAndKey("aeroStaker");
        _setValidator();
        _approveGauge(staker, GAUGE_AW, true);
        vm.prank(staker);
        IERC721(NFPM).setApprovalForAll(address(router), true);
        deal(AERO, address(swapper), 10_000_000e18);
        deal(WETH, address(swapper), 10_000 ether);
    }

    /// @dev A staked AERO/WETH position (AERO is token0) past the penalty window, with emissions accrued.
    function _stakedAw() internal returns (uint256 tokenId) {
        tokenId = _mint(staker, _mintParams(_key(AERO, WETH, TS_AW), POOL_AW, 3_000e18, 0.5 ether, true));
        _pastPenalty(GAUGE_AW);
        assertGt(_earned(GAUGE_AW, staker, tokenId), 0, "no emissions accrued");
    }

    /// @dev Exit params: everything out, the AERO leg swapped to WETH at the pool's TWAP, `shortBps` under it.
    function _exitParams(uint256 tokenId, uint256 shortBps) internal view returns (bytes memory) {
        (, int24 twap) = IAdapter(adapter).poolTicks(POOL_AW);
        uint256 perUnit = PriceMath.quote(twap, 1e12, AERO, WETH);
        DecreaseAndSwapParams memory p;
        p.nfpm = NFPM;
        p.tokenId = tokenId;
        p.decrease =
            DecreaseParams({liquidity: type(uint128).max, amount0Min: 0, amount1Min: 0, deadline: block.timestamp});
        p.destToken = WETH;
        p.performanceFeeX64 = PERF_FEE_X64;
        p.swaps = new SwapParams[](1);
        p.swaps[0] = SwapParams({
            tokenIn: AERO,
            amountIn: 0,
            tokenOut: WETH,
            amountOutMin: 0,
            swapData: abi.encodeCall(MockSwapRouter.swapAt, (AERO, WETH, perUnit * (10_000 - shortBps) / 10_000, 1e12))
        });
        return abi.encode(p);
    }

    function _runExit(uint256 tokenId, bytes memory data) internal {
        (bytes memory order, bytes memory sig) =
            _signV6(router, stakerKey, _orderFor(AutoAction.AUTO_EXIT, NFPM, tokenId, data));
        vm.prank(routerOperator);
        router.executeAutomation(staker, NFPM, tokenId, uint8(AutoAction.AUTO_EXIT), data, order, sig);
    }

    /// @dev The farm's reward is also a pool token: the emissions are reported once as earnings and arrive once in the
    /// account (net of the performance fee, which reaches the fee taker), so an honest exit passes.
    function test_auto_exit_staked_rewardIsPoolToken_passes() public {
        uint256 tokenId = _stakedAw();
        uint256 aero0 = _bal(AERO, staker);
        vm.recordLogs();
        _runExit(tokenId, _exitParams(tokenId, 30));
        (uint256 valueIn, uint256 valueOut) = _valueChecked(vm.getRecordedLogs());
        assertEq(_liq(tokenId), 0, "exited");
        assertGt(_bal(AERO, routerFeeTaker), 0, "performance fee on the emissions");
        assertEq(_bal(AERO, staker), aero0, "all AERO swapped; the emissions went through the swap, once");
        assertLt(valueOut, valueIn, "the 0.3% shortfall is visible");
        assertGt(valueOut, valueIn * 99 / 100, "inside 1%: emissions are not double counted");
    }

    /// @dev Without `approveForClaim` the gauge pays the emissions straight to the account; the farm reports them as
    /// paid to it, so they count as value out against the earnings they were reported as, and an honest exit passes.
    function test_auto_exit_staked_emissionsToAccount_countedAsPaid() public {
        _approveGauge(staker, GAUGE_AW, false);
        uint256 tokenId = _stakedAw();
        uint256 aero0 = _bal(AERO, staker);
        (, int24 twap) = IAdapter(adapter).poolTicks(POOL_AW);
        vm.recordLogs();
        _runExit(tokenId, _exitParams(tokenId, 0)); // an exact fill: any gap is uncredited value
        (uint256 valueIn, uint256 valueOut) = _valueChecked(vm.getRecordedLogs());
        assertEq(_liq(tokenId), 0, "exited");
        uint256 emissions = _bal(AERO, staker) - aero0;
        assertGt(emissions, 0, "the gauge paid the emissions to the account");
        // uncredited, the gap would be the emissions' whole value; credited, it is rounding
        uint256 gap = valueIn > valueOut ? valueIn - valueOut : 0;
        assertLt(gap, PriceMath.quote(twap, emissions, AERO, WETH) / 10, "the direct emissions are credited");
    }

    /// @dev Emissions reaching the account do not hide a short fill: valueIn carries them too.
    function test_auto_exit_staked_emissionsCannotHideTheft() public {
        uint256 tokenId = _stakedAw();
        bytes memory data = _exitParams(tokenId, 300);
        (bytes memory order, bytes memory sig) =
            _signV6(router, stakerKey, _orderFor(AutoAction.AUTO_EXIT, NFPM, tokenId, data));
        vm.expectPartialRevert(IPriceGuard.ValueLoss.selector);
        vm.prank(routerOperator);
        router.executeAutomation(staker, NFPM, tokenId, uint8(AutoAction.AUTO_EXIT), data, order, sig);
        assertGt(_liq(tokenId), 0, "nothing moved");
    }
}
