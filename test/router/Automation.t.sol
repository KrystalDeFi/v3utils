// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.0;

import {Vm} from "forge-std/Vm.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC721/IERC721.sol";
import "v3-periphery/interfaces/INonfungiblePositionManager.sol";
import {TickMath} from "v3-core/libraries/TickMath.sol";
import {IUniswapV3Pool} from "v3-core/interfaces/IUniswapV3Pool.sol";
import {RebalanceMath} from "./flows/RebalanceMath.sol";
import {OrderV6, OrderV6Enums, Condition} from "../../src/router/order/OrderV6.sol";
import {OrderValidator} from "../../src/router/validator/OrderValidator.sol";
import {PriceGuard} from "../../src/router/price/PriceGuard.sol";
import {IOrderValidator} from "../../src/router/interfaces/IOrderValidator.sol";
import {OrderV6Builder} from "./order/OrderV6Builder.sol";
import {RouterStorage} from "../../src/router/RouterStorage.sol";
import {CoreModify} from "../../src/router/modules/CoreModify.sol";
import {ICoreModify} from "../../src/router/interfaces/ICoreModify.sol";
import {IRouterErrors} from "../../src/router/IRouterErrors.sol";
import {
    AutoAction,
    SwapParams,
    MintParams,
    IncreaseParams,
    DecreaseParams,
    AdjustRangeParams,
    DecreaseAndSwapParams,
    CompoundParams,
    HarvestParams
} from "../../src/router/RouterTypes.sol";
import {RouterTestBase} from "./RouterTestBase.sol";
import {UniV3FlowBase} from "./flows/UniV3FlowBase.sol";
import {AeroFarmBase, ITestGauge, ITestPool} from "./farms/AeroFarmBase.sol";
import {MockSwapRouter} from "./mocks/MockSwapRouter.sol";

/// @dev Order building, signing and the operator call, shared by the Arbitrum and Base suites.
abstract contract AutomationOrders is RouterTestBase, OrderV6Builder {
    uint64 internal constant MAX_PLATFORM_FEE_X64 = 18446744073709551; // 0.1% of 2^64

    /// @dev Registers the real validator and price guard, as deployed.
    function _setValidator() internal {
        address validator = address(new OrderValidator(MAX_PLATFORM_FEE_X64));
        address guard = address(new PriceGuard(200)); // 200 ticks
        vm.startPrank(routerAdmin);
        router.setOrderValidator(validator);
        router.setPriceGuard(guard);
        vm.stopPrank();
    }

    /// @dev A recurring rebalance order, for tests that fail before the validator runs.
    function _order(address nfpm, uint256 tokenId) internal view returns (OrderV6 memory) {
        return _rebalanceOrder(nfpm, tokenId, true);
    }

    /// @dev Suites with a farm override this to price the farm's reward, which is no pool token.
    function _rewardRef(OrderV6 memory o, address) internal view virtual returns (OrderV6 memory) {
        return o;
    }

    /// @dev The order a user would have signed for the flow `data` runs: same kind, same destination token, and for a
    /// rebalance the width and `compoundFees` of the new range.
    function _orderFor(AutoAction action, address nfpm, uint256 tokenId, bytes memory data)
        internal
        view
        returns (OrderV6 memory o)
    {
        if (action == AutoAction.AUTO_ADJUST) {
            AdjustRangeParams memory p = abi.decode(data, (AdjustRangeParams));
            o = _rebalanceOrder(nfpm, tokenId, true);
            uint32 width = uint32(uint24(p.mint.tickUpper - p.mint.tickLower));
            o.config.rebalanceConfig.compoundFees = p.compoundFees;
            o.config.rebalanceConfig.rebalanceAction.tickOffsetGteAction.tickLowerOffset = width / 2;
            o.config.rebalanceConfig.rebalanceAction.tickOffsetGteAction.tickUpperOffset = width - width / 2;
            o.config.rebalanceConfig.rebalanceAction.tickOffsetLteAction.tickLowerOffset = width / 2;
            o.config.rebalanceConfig.rebalanceAction.tickOffsetLteAction.tickUpperOffset = width - width / 2;
        } else if (action == AutoAction.AUTO_EXIT) {
            o = _exitOrder(nfpm, tokenId, abi.decode(data, (DecreaseAndSwapParams)).destToken, false);
        } else if (action == AutoAction.AUTO_COMPOUND) {
            o = _compoundOrder(nfpm, tokenId);
        } else {
            o = _harvestOrder(nfpm, tokenId, abi.decode(data, (HarvestParams)).destToken, false);
        }
        if (action == AutoAction.AUTO_COMPOUND || action == AutoAction.AUTO_HARVEST) o = _rewardRef(o, nfpm);
    }

    /// @dev The operator runs `action` for `account`, under an order for (`nfpm`, `tokenId`) signed by `key`.
    function _auto(
        uint256 key,
        address account,
        address nfpm,
        uint256 tokenId,
        AutoAction action,
        bytes memory actionData
    ) internal returns (bytes memory) {
        (bytes memory order, bytes memory sig) = _signV6(router, key, _orderFor(action, nfpm, tokenId, actionData));
        return _autoWith(account, nfpm, tokenId, action, actionData, order, sig);
    }

    function _autoWith(
        address account,
        address nfpm,
        uint256 tokenId,
        AutoAction action,
        bytes memory actionData,
        bytes memory order,
        bytes memory signature
    ) internal returns (bytes memory) {
        vm.prank(routerOperator);
        return router.executeAutomation(account, nfpm, tokenId, uint8(action), actionData, order, signature);
    }

    /// @dev The `ReferencePriceRecorded` logs of `logs` emitted by the router: how many, and the last one's fields.
    function _recorded(Vm.Log[] memory logs) internal view returns (uint256 n, uint256 tokenId, uint160 price) {
        bytes32 topic = keccak256("ReferencePriceRecorded(address,uint256,uint160)");
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(router) || logs[i].topics[0] != topic) continue;
            ++n;
            tokenId = uint256(logs[i].topics[2]);
            price = abi.decode(logs[i].data, (uint160));
        }
    }

    /// @dev Exactly one record since `vm.recordLogs`, for the minted `tokenId`, at the pool's `spot` right now.
    function _assertRecorded(uint256 tokenId, uint160 spot) internal {
        (uint256 n, uint256 id, uint160 price) = _recorded(vm.getRecordedLogs());
        assertEq(n, 1, "one record");
        assertEq(id, tokenId, "minted tokenId");
        assertEq(price, spot, "spot after the flow");
    }

    /// @dev `automationAccount` (slot 8, offset 1, packed after `locked`) and `automationTarget` (slot 9) of the
    /// ERC-7201 layout, as `forge inspect` lays them out.
    function _assertRecordCleared() internal view {
        uint256 base = uint256(RouterStorage.SLOT);
        assertEq(uint256(vm.load(address(router), bytes32(base + 8))) >> 8, 0, "automationAccount cleared");
        assertEq(vm.load(address(router), bytes32(base + 9)), bytes32(0), "automationTarget cleared");
    }
}

/// @notice executeAutomation on an unstaked Uniswap v3 position (Arbitrum fork).
contract AutomationUnstakedTest is UniV3FlowBase, AutomationOrders {
    uint64 internal constant PERF_FEE_X64 = 1844674407370955161; // 10%

    address internal constant POOL = 0xC6962004f452bE9203591991D15f6b388e09E8D0;
    uint32 internal constant BAND = 500;
    uint256 internal constant PUSH_USDC = 6_000_000e6;

    uint256 internal aliceKey;
    CoreModify internal coreModify;
    address internal trader = makeAddr("auTrader");

    function setUp() public override {
        super.setUp();
        (, aliceKey) = makeAddrAndKey("cmAlice");
        coreModify = new CoreModify();
        _registerModule(ICoreModify.decreaseAndSwap.selector, address(coreModify));
        _registerModule(ICoreModify.adjustRange.selector, address(coreModify));
        _registerModule(ICoreModify.compound.selector, address(coreModify));
        _registerModule(ICoreModify.harvest.selector, address(coreModify));
        _setValidator();
    }

    function _spot() internal view returns (uint160 price) {
        (price,,,,,,) = IUniswapV3Pool(POOL).slot0();
    }

    function _churn() internal {
        uint256 usdcOut = _poolSwap(trader, WETH, USDC, 100 ether);
        _poolSwap(trader, USDC, WETH, usdcOut);
    }

    function _adjustParams(uint256 tokenId) internal view returns (AdjustRangeParams memory p) {
        p.nfpm = NFPM;
        p.tokenId = tokenId;
        p.swaps = new SwapParams[](0);
        p.mint = MintParams({tickLower: -199000, tickUpper: -197000, minLiquidity: 0, deadline: block.timestamp});
        p.compoundFees = true;
        p.performanceFeeX64 = PERF_FEE_X64;
    }

    /// @dev `_adjustParams` plus the swap that re-deposits the whole principal, as the backend builds a rebalance (the
    /// guard refuses one that leaves more than the signed slippage in the wallet). It reads the pool: build it before
    /// a `vm.prank` / `vm.expectRevert`.
    function _balancedAdjust(uint256 tokenId) internal view returns (AdjustRangeParams memory) {
        return _balancedAdjust(tokenId, -199000, -197000);
    }

    function _balancedAdjust(uint256 tokenId, int24 lo, int24 hi) internal view returns (AdjustRangeParams memory p) {
        p = _adjustParams(tokenId);
        p.mint.tickLower = lo;
        p.mint.tickUpper = hi;
        (bool wethIn, uint256 amountIn) = _balancing(tokenId, p.mint.tickLower, p.mint.tickUpper);
        if (amountIn != 0) {
            p.swaps = _swaps1(wethIn ? _step(WETH, USDC, amountIn, amountIn) : _step(USDC, WETH, amountIn, amountIn));
        }
    }

    /// @dev Converts all the WETH fees `tokenId` owes, net of the performance fee, to USDC.
    function _harvestParams(uint256 tokenId) internal returns (HarvestParams memory) {
        (uint256 weth,) = _owed(tokenId);
        return HarvestParams({
            nfpm: NFPM,
            tokenId: tokenId,
            swaps: _swaps1(_step(WETH, USDC, 0, weth - _fee(weth, PERF_FEE_X64) - 1)),
            destToken: USDC,
            performanceFeeX64: PERF_FEE_X64,
            gasFeeX64: 0
        });
    }

    function _runAdjust(uint256 tokenId) internal returns (bytes memory) {
        return _auto(aliceKey, alice, NFPM, tokenId, AutoAction.AUTO_ADJUST, abi.encode(_balancedAdjust(tokenId)));
    }

    function _ticksOf(uint256 tokenId) internal view returns (int24 lower, int24 upper) {
        (,,,,, lower, upper,,,,,) = INonfungiblePositionManager(NFPM).positions(tokenId);
    }

    /// @dev The fees `tokenId` owes alice (a collect, rolled back).
    function _owed(uint256 tokenId) internal returns (uint256 weth, uint256 usdc) {
        uint256 snap = vm.snapshotState();
        vm.prank(alice);
        (weth, usdc) = INonfungiblePositionManager(NFPM)
            .collect(INonfungiblePositionManager.CollectParams(tokenId, alice, type(uint128).max, type(uint128).max));
        vm.revertToState(snap);
    }

    /// @dev Refills `tokenId` (an emptied, already rebalanced position) from alice's wallet.
    function _refill(uint256 tokenId) internal {
        _dealAndApprove(WETH, alice, 1 ether);
        _dealAndApprove(USDC, alice, 3000e6);
        vm.startPrank(alice);
        IERC20(WETH).approve(NFPM, type(uint256).max);
        IERC20(USDC).approve(NFPM, type(uint256).max);
        INonfungiblePositionManager(NFPM)
            .increaseLiquidity(
                INonfungiblePositionManager.IncreaseLiquidityParams({
                tokenId: tokenId,
                amount0Desired: 1 ether,
                amount1Desired: 3000e6,
                amount0Min: 0,
                amount1Min: 0,
                deadline: block.timestamp
            })
            );
        vm.stopPrank();
    }

    /// @dev "No forks": a position already rebalanced into a child links no second one. A manual rebalance of the
    /// refilled parent mints a position of its own chain, so an order signed on the first child cannot run on it.
    function test_manualRebalance_parentWithChild_notLinked() public {
        (uint256 r,) = _aliceMints();
        _churn();
        (uint256 a1,) = abi.decode(_runAdjust(r), (uint256, uint128));
        _refill(r);
        vm.prank(alice);
        (uint256 b1,) =
            abi.decode(router.execute(abi.encodeCall(ICoreModify.adjustRange, (_adjustParams(r)))), (uint256, uint128));
        (uint256 root, uint32 seq) = router.lineage(alice, NFPM, b1);
        assertEq(root, b1, "own root");
        assertEq(seq, 0, "not linked");
        (root, seq) = router.lineage(alice, NFPM, a1);
        assertEq(root, r, "first child still linked");
        assertEq(seq, 1);
    }

    /// @dev An automated rebalance of a parent that already has a child is refused (it would fork the chain).
    function test_autoAdjust_parentWithChild_reverts() public {
        (uint256 r,) = _aliceMints();
        _churn();
        _runAdjust(r);
        _refill(r);
        _churn();
        vm.expectRevert(IRouterErrors.AlreadyRebalanced.selector);
        this.runAdjustExt(r);
    }

    function runAdjustExt(uint256 tokenId) external returns (bytes memory) {
        return _runAdjust(tokenId);
    }

    function test_auto_adjust_unstaked() public {
        (uint256 tokenId,) = _aliceMints();
        _churn();
        (uint256 newId, uint128 liquidity) = abi.decode(_runAdjust(tokenId), (uint256, uint128));
        assertTrue(newId != tokenId, "new position");
        assertGt(liquidity, 0, "new liquidity");
        assertEq(_liquidityOf(newId), liquidity, "new NFT liquidity");
        assertEq(_liquidityOf(tokenId), 0, "old emptied");
        // the new NFT keeps the old one's state: in the wallet of the same account, in the new range
        assertEq(IERC721(NFPM).ownerOf(newId), alice, "new NFT in alice's wallet");
        (int24 lower, int24 upper) = _ticksOf(newId);
        assertEq(lower, -199000);
        assertEq(upper, -197000);
        _assertRouterClean(_tokens3(WETH, USDC, address(0)));
        _assertRecordCleared();
    }

    /// A recurring rebalance order signed on R runs R -> R1 -> R2; re-signed on R2 and run (R3), the original is
    /// superseded.
    function test_recurringRebalanceChain_endToEnd() public {
        (uint256 r,) = _aliceMints();
        _churn();
        bytes memory data = abi.encode(_balancedAdjust(r));
        (bytes memory order, bytes memory sig) =
            _signV6(router, aliceKey, _orderFor(AutoAction.AUTO_ADJUST, NFPM, r, data));

        vm.recordLogs();
        (uint256 r1,) =
            abi.decode(_autoWith(alice, NFPM, r, AutoAction.AUTO_ADJUST, data, order, sig), (uint256, uint128));
        _assertRecordedSpot(r1);
        (uint256 root, uint32 seq) = router.lineage(alice, NFPM, r1);
        assertEq(root, r);
        assertEq(seq, 1);
        data = abi.encode(_balancedAdjust(r1));
        vm.recordLogs();
        (uint256 r2,) =
            abi.decode(_autoWith(alice, NFPM, r1, AutoAction.AUTO_ADJUST, data, order, sig), (uint256, uint128));
        _assertRecordedSpot(r2);
        (root, seq) = router.lineage(alice, NFPM, r2);
        assertEq(root, r);
        assertEq(seq, 2);
        _assertRecordCleared();

        // re-sign on R2 (one second later) and run it: R3
        vm.warp(block.timestamp + 1);
        data = abi.encode(_balancedAdjust(r2));
        (bytes memory order2, bytes memory sig2) =
            _signV6(router, aliceKey, _orderFor(AutoAction.AUTO_ADJUST, NFPM, r2, data));
        (uint256 r3,) =
            abi.decode(_autoWith(alice, NFPM, r2, AutoAction.AUTO_ADJUST, data, order2, sig2), (uint256, uint128));
        (root, seq) = router.lineage(alice, NFPM, r3);
        assertEq(root, r);
        assertEq(seq, 3);

        data = abi.encode(_balancedAdjust(r3));
        vm.expectRevert(IRouterErrors.OrderSuperseded.selector);
        _autoWith(alice, NFPM, r3, AutoAction.AUTO_ADJUST, data, order, sig);
        // the newer order keeps running
        _autoWith(alice, NFPM, r3, AutoAction.AUTO_ADJUST, data, order2, sig2);
    }

    function _assertRecordedSpot(uint256 tokenId) internal {
        _assertRecorded(tokenId, _spot());
    }

    /// @dev A one-shot rebalance records its mint's reference too: the router links the mint into the chain, so a
    /// recurring order signed on an ancestor can reach it (R6).
    function test_oneShotRebalance_recordsReference() public {
        (uint256 r,) = _aliceMints();
        _churn();
        bytes memory data = abi.encode(_balancedAdjust(r));
        OrderV6 memory o = _orderFor(AutoAction.AUTO_ADJUST, NFPM, r, data);
        o.config.rebalanceConfig.recurring = false;
        (bytes memory order, bytes memory sig) = _signV6(router, aliceKey, o);
        vm.recordLogs();
        (uint256 r1,) =
            abi.decode(_autoWith(alice, NFPM, r, AutoAction.AUTO_ADJUST, data, order, sig), (uint256, uint128));
        _assertRecordedSpot(r1);
    }

    /// @dev R6: an older one-shot rebalance A and a newer recurring rebalance B (tick trigger), both signed on R. A runs
    /// first and mints R1; B is in R1's lineage and not superseded, so it must run there off R1's recorded reference
    /// (it used to revert `NoReferencePrice` forever): not while the price sits at the reference, and once it leaves
    /// the band.
    function test_olderOneShotThenRecurring_runsOnDescendant() public {
        (uint256 r,) = _aliceMints();
        _churn();
        bytes memory data = abi.encode(_balancedAdjust(r));
        OrderV6 memory a = _orderFor(AutoAction.AUTO_ADJUST, NFPM, r, data);
        a.config.rebalanceConfig.recurring = false;
        (bytes memory orderA, bytes memory sigA) = _signV6(router, aliceKey, a);

        vm.warp(block.timestamp + 1); // B is signed after A
        int24 cur = _tickOf(_spot());
        OrderV6 memory b = _orderFor(AutoAction.AUTO_ADJUST, NFPM, r, data);
        Condition memory c = b.config.rebalanceConfig.rebalanceCondition;
        c._type = OrderV6Enums.CONDITION_TICK;
        c.tokenRatioCondition.lteToken0RatioX64 = 0;
        c.tokenRatioCondition.gteToken0RatioX64 = 0;
        c.sqrtPriceX96 = int160(uint160(TickMath.getSqrtRatioAtTick(cur - 1000)));
        c.tickOffsetCondition.gteTickOffset = BAND;
        (bytes memory orderB, bytes memory sigB) = _signV6(router, aliceKey, b);

        data = abi.encode(_balancedAdjust(r)); // a fresh deadline after the warp; params are not signed
        (uint256 r1,) =
            abi.decode(_autoWith(alice, NFPM, r, AutoAction.AUTO_ADJUST, data, orderA, sigA), (uint256, uint128));
        int24 ref1 = _tickOf(_spot());

        // at the reference: the trigger does not hold (not NoReferencePrice)
        vm.expectRevert(IOrderValidator.ConditionNotMet.selector);
        _autoWith(alice, NFPM, r1, AutoAction.AUTO_ADJUST, abi.encode(_adjustParams(r1)), orderB, sigB);

        _pushUp(PUSH_USDC);
        assertGt(int256(_tickOf(_spot())), int256(ref1) + int256(uint256(BAND)), "price left the band");
        int24 lo = (_tickOf(_spot()) / 10) * 10 - 1000;
        AdjustRangeParams memory p = _balancedAdjust(r1, lo, lo + 2000);
        (uint256 r2,) = abi.decode(
            _autoWith(alice, NFPM, r1, AutoAction.AUTO_ADJUST, abi.encode(p), orderB, sigB), (uint256, uint128)
        );
        assertTrue(r2 != r1, "B ran on A's mint");
    }

    /// lp-auto-txn keeps one recurring and up to three one-shot rebalances per position, and after any rebalance copies
    /// the recurring one to the new position. A one-shot signed after the recurring one runs first: the recurring
    /// order keeps running on the mint (only a newer recurring run supersedes a recurring order).
    function test_newerOneShot_doesNotSupersedeOlderRecurring() public {
        (uint256 r,) = _aliceMints();
        _churn();
        bytes memory data = abi.encode(_balancedAdjust(r));
        (bytes memory orderRec, bytes memory sigRec) =
            _signV6(router, aliceKey, _orderFor(AutoAction.AUTO_ADJUST, NFPM, r, data));

        vm.warp(block.timestamp + 1); // the one-shot is the newer signature
        OrderV6 memory one = _orderFor(AutoAction.AUTO_ADJUST, NFPM, r, data);
        one.config.rebalanceConfig.recurring = false;
        (bytes memory orderOne, bytes memory sigOne) = _signV6(router, aliceKey, one);

        data = abi.encode(_balancedAdjust(r));
        (uint256 r1,) =
            abi.decode(_autoWith(alice, NFPM, r, AutoAction.AUTO_ADJUST, data, orderOne, sigOne), (uint256, uint128));
        (uint256 r2,) = abi.decode(
            _autoWith(alice, NFPM, r1, AutoAction.AUTO_ADJUST, abi.encode(_balancedAdjust(r1)), orderRec, sigRec),
            (uint256, uint128)
        );
        (uint256 root, uint32 seq) = router.lineage(alice, NFPM, r2);
        assertEq(root, r);
        assertEq(seq, 2);
    }

    /// The other direction is unchanged: once a newer recurring order has run, an older one-shot is superseded on the
    /// chain (lp-auto-txn closes one-shots after any rebalance and never copies them).
    function test_newerRecurring_supersedesOlderOneShot() public {
        (uint256 r,) = _aliceMints();
        _churn();
        bytes memory data = abi.encode(_balancedAdjust(r));
        OrderV6 memory one = _orderFor(AutoAction.AUTO_ADJUST, NFPM, r, data);
        one.config.rebalanceConfig.recurring = false;
        (bytes memory orderOne, bytes memory sigOne) = _signV6(router, aliceKey, one);

        vm.warp(block.timestamp + 1);
        (bytes memory orderRec, bytes memory sigRec) =
            _signV6(router, aliceKey, _orderFor(AutoAction.AUTO_ADJUST, NFPM, r, data));

        data = abi.encode(_balancedAdjust(r));
        (uint256 r1,) =
            abi.decode(_autoWith(alice, NFPM, r, AutoAction.AUTO_ADJUST, data, orderRec, sigRec), (uint256, uint128));
        data = abi.encode(_balancedAdjust(r1));
        vm.expectRevert(IRouterErrors.OrderSuperseded.selector);
        _autoWith(alice, NFPM, r1, AutoAction.AUTO_ADJUST, data, orderOne, sigOne);
    }

    /// Production fees: a 2% PERFORMANCE_FEE (not signed) plus a GAS_FEE within the user's signed 2% gas budget.
    function test_auto_compound_prodFees_gasWithinSigned() public {
        (uint256 tokenId, uint128 liquidity) = _aliceMints();
        _churn();
        uint64 two = 368934881474191032; // 0.02 * 2^64
        uint64 one = 184467440737095516; // 0.01 * 2^64
        CompoundParams memory p = CompoundParams({
            nfpm: NFPM,
            tokenId: tokenId,
            swaps: new SwapParams[](0),
            increase: IncreaseParams({minLiquidity: 0, deadline: block.timestamp}),
            performanceFeeX64: two,
            gasFeeX64: one
        });
        OrderV6 memory o = _compoundOrder(NFPM, tokenId);
        o.config.autoCompoundConfig.action.maxGasProportionX64 = two;
        (bytes memory order, bytes memory sig) = _signV6(router, aliceKey, o);
        uint128 added =
            abi.decode(_autoWith(alice, NFPM, tokenId, AutoAction.AUTO_COMPOUND, abi.encode(p), order, sig), (uint128));
        assertEq(_liquidityOf(tokenId), liquidity + added, "compounded");

        // a gas fee above the signed budget is refused
        _churn();
        p.gasFeeX64 = two + 1;
        p.increase.deadline = block.timestamp;
        vm.expectRevert(IOrderValidator.FeeAboveSigned.selector);
        _autoWith(alice, NFPM, tokenId, AutoAction.AUTO_COMPOUND, abi.encode(p), order, sig);
    }

    /// @dev Pushes the pool up by buying WETH with `usdc`, lets the 60 s TWAP window pass, and writes an observation
    /// with a dust swap so the TWAP follows spot (the 11-30 spot-vs-TWAP gate then passes).
    function _pushUp(uint256 usdc) internal {
        _poolSwap(trader, USDC, WETH, usdc);
        vm.warp(block.timestamp + 61);
        vm.roll(block.number + 1);
        _poolSwap(trader, USDC, WETH, 10e6);
        vm.warp(block.timestamp + 61);
    }

    function _tickOf(uint160 price) internal pure returns (int24) {
        return TickMath.getTickAtSqrtRatio(price);
    }

    /// A recurring rebalance triggers on movement away from where the chain last ran: right after a run the price
    /// has not moved, so the next run reverts; once the price leaves the recorded band it passes.
    function test_recurring_movedBack_revertsConditionNotMet() public {
        (uint256 r,) = _aliceMints();
        _churn();
        int24 cur = _tickOf(_spot());
        bytes memory data = abi.encode(_balancedAdjust(r));
        OrderV6 memory o = _orderFor(AutoAction.AUTO_ADJUST, NFPM, r, data);
        Condition memory c = o.config.rebalanceConfig.rebalanceCondition;
        c._type = OrderV6Enums.CONDITION_TICK;
        c.tokenRatioCondition.lteToken0RatioX64 = 0;
        c.tokenRatioCondition.gteToken0RatioX64 = 0;
        c.sqrtPriceX96 = int160(uint160(TickMath.getSqrtRatioAtTick(cur - 1000)));
        c.tickOffsetCondition.gteTickOffset = BAND;
        (bytes memory order, bytes memory sig) = _signV6(router, aliceKey, o);

        (uint256 r1,) =
            abi.decode(_autoWith(alice, NFPM, r, AutoAction.AUTO_ADJUST, data, order, sig), (uint256, uint128));

        int24 ref1 = _tickOf(_spot()); // the recorded reference: the spot right after run 1
        data = abi.encode(_balancedAdjust(r1));
        vm.expectRevert(IOrderValidator.ConditionNotMet.selector);
        _autoWith(alice, NFPM, r1, AutoAction.AUTO_ADJUST, data, order, sig);

        _pushUp(PUSH_USDC);
        assertGt(int256(_tickOf(_spot())), int256(ref1) + int256(uint256(BAND)), "price left the band");
        // the new range must contain the pushed price
        int24 lo = (_tickOf(_spot()) / 10) * 10 - 1000;
        AdjustRangeParams memory p = _balancedAdjust(r1, lo, lo + 2000);
        (uint256 r2,) = abi.decode(
            _autoWith(alice, NFPM, r1, AutoAction.AUTO_ADJUST, abi.encode(p), order, sig), (uint256, uint128)
        );
        assertTrue(r2 != r1, "ran after the price left the band");
    }

    /// A manual rebalance (the user's own `adjustRange` through `execute`) does not break the chain, as with V3Utils:
    /// the recurring order signed on R runs on the position the user minted, off the price recorded right after the
    /// manual run (not `NotInLineage`, not `NoReferencePrice`), and keeps following what automation mints from it.
    function test_manualRebalance_keepsRecurringChain() public {
        (uint256 r,) = _aliceMints();
        _churn();
        int24 cur = _tickOf(_spot());
        OrderV6 memory o = _orderFor(AutoAction.AUTO_ADJUST, NFPM, r, abi.encode(_adjustParams(r)));
        Condition memory c = o.config.rebalanceConfig.rebalanceCondition;
        c._type = OrderV6Enums.CONDITION_TICK;
        c.tokenRatioCondition.lteToken0RatioX64 = 0;
        c.tokenRatioCondition.gteToken0RatioX64 = 0;
        c.sqrtPriceX96 = int160(uint160(TickMath.getSqrtRatioAtTick(cur - 1000)));
        c.tickOffsetCondition.gteTickOffset = BAND;
        (bytes memory order, bytes memory sig) = _signV6(router, aliceKey, o);

        vm.recordLogs();
        vm.prank(alice);
        (uint256 m,) =
            abi.decode(router.execute(abi.encodeCall(ICoreModify.adjustRange, (_adjustParams(r)))), (uint256, uint128));
        _assertRecordedSpot(m);
        (uint256 root, uint32 seq) = router.lineage(alice, NFPM, m);
        assertEq(root, r);
        assertEq(seq, 1);
        int24 ref = _tickOf(_spot());

        // at the manual run's reference: the trigger does not hold
        vm.expectRevert(IOrderValidator.ConditionNotMet.selector);
        _autoWith(alice, NFPM, m, AutoAction.AUTO_ADJUST, abi.encode(_adjustParams(m)), order, sig);

        _pushUp(PUSH_USDC);
        assertGt(int256(_tickOf(_spot())), int256(ref) + int256(uint256(BAND)), "price left the band");
        int24 lo = (_tickOf(_spot()) / 10) * 10 - 1000;
        AdjustRangeParams memory p = _balancedAdjust(m, lo, lo + 2000);
        (uint256 m2,) =
            abi.decode(_autoWith(alice, NFPM, m, AutoAction.AUTO_ADJUST, abi.encode(p), order, sig), (uint256, uint128));
        (root, seq) = router.lineage(alice, NFPM, m2);
        assertEq(root, r);
        assertEq(seq, 2);
        _assertRecordCleared();
    }

    function test_auto_harvest_unstaked_tradingFees() public {
        (uint256 tokenId, uint128 liquidity) = _aliceMints();
        _churn();
        uint256 usdc0 = _bal(USDC, alice);
        uint256 out = abi.decode(
            _auto(aliceKey, alice, NFPM, tokenId, AutoAction.AUTO_HARVEST, abi.encode(_harvestParams(tokenId))),
            (uint256)
        );
        assertGt(out, 0, "harvested");
        assertEq(_bal(USDC, alice) - usdc0, out, "paid to alice, not the operator");
        assertEq(_bal(USDC, routerOperator), 0, "operator got nothing");
        assertEq(_liquidityOf(tokenId), liquidity, "no liquidity removed");
        assertEq(IERC721(NFPM).ownerOf(tokenId), alice, "NFT back in the wallet");
        assertGt(_bal(WETH, routerFeeTaker), 0, "performance fee taken");
        _assertRouterClean(_tokens3(WETH, USDC, address(0)));
        _assertRecordCleared();
    }

    function test_auto_exit_unstaked_toWallet() public {
        (uint256 tokenId,) = _aliceMints();
        DecreaseAndSwapParams memory p;
        p.nfpm = NFPM;
        p.tokenId = tokenId;
        p.decrease =
            DecreaseParams({liquidity: type(uint128).max, amount0Min: 0, amount1Min: 0, deadline: block.timestamp});
        p.destToken = WETH;
        (,, uint256 usdc) = _principalOf(tokenId);
        p.swaps = _swaps1(_step(USDC, WETH, 0, usdc));
        uint256 weth0 = _bal(WETH, alice);
        uint256 out = abi.decode(_auto(aliceKey, alice, NFPM, tokenId, AutoAction.AUTO_EXIT, abi.encode(p)), (uint256));
        assertGt(out, 0);
        assertEq(_bal(WETH, alice) - weth0, out, "to alice");
        assertEq(_liquidityOf(tokenId), 0, "emptied");
        _assertRecordCleared();
    }

    function test_auto_compound_unstaked_tradingFees() public {
        (uint256 tokenId, uint128 liquidity) = _aliceMints();
        _churn();
        CompoundParams memory p = CompoundParams({
            nfpm: NFPM,
            tokenId: tokenId,
            swaps: new SwapParams[](0),
            increase: IncreaseParams({minLiquidity: 0, deadline: block.timestamp}),
            performanceFeeX64: PERF_FEE_X64,
            gasFeeX64: 0
        });
        uint128 added =
            abi.decode(_auto(aliceKey, alice, NFPM, tokenId, AutoAction.AUTO_COMPOUND, abi.encode(p)), (uint128));
        assertGt(added, 0);
        assertEq(_liquidityOf(tokenId), liquidity + added, "liquidity grew");
        _assertRecordCleared();
    }

    /// @dev `actionData` names another position than the one the order and holder check covered: the validator refuses (the flow's own `NotAutomation`
    /// guard is covered in CoreBase.t.sol).
    function test_auto_paramsTargetMismatch_reverts() public {
        (uint256 tokenId,) = _aliceMints();
        _dealAndApprove(WETH, alice, IN_WETH);
        _dealAndApprove(USDC, alice, IN_USDC);
        (uint256 other,) = _mint(
            alice, _mintParams(IN_LOWER, IN_UPPER, _inputs2(WETH, IN_WETH, USDC, IN_USDC), new SwapParams[](0), 0, 0), 0
        );
        assertTrue(other != tokenId);
        // the order, holder check and recorded target are for `tokenId`; the params are for alice's other NFT
        (bytes memory order, bytes memory sig) = _signV6(router, aliceKey, _order(NFPM, tokenId));
        vm.expectRevert(IOrderValidator.WrongTarget.selector);
        _autoWith(alice, NFPM, tokenId, AutoAction.AUTO_ADJUST, abi.encode(_adjustParams(other)), order, sig);
        assertGt(_liquidityOf(other), 0, "other position untouched");
    }

    function test_auto_notHolder_reverts() public {
        (uint256 tokenId,) = _aliceMints();
        (address mallory, uint256 malloryKey) = makeAddrAndKey("auMallory");
        // mallory signs a perfectly valid order, but does not hold alice's NFT
        (bytes memory order, bytes memory sig) = _signV6(router, malloryKey, _order(NFPM, tokenId));
        vm.expectRevert(IRouterErrors.NotPositionHolder.selector);
        _autoWith(mallory, NFPM, tokenId, AutoAction.AUTO_ADJUST, abi.encode(_adjustParams(tokenId)), order, sig);
        assertEq(IERC721(NFPM).ownerOf(tokenId), alice);
    }

    function test_auto_wrongChainOrNfpm_reverts() public {
        (uint256 tokenId,) = _aliceMints();
        bytes memory data = abi.encode(_balancedAdjust(tokenId));

        OrderV6 memory o = _order(NFPM, tokenId);
        o.chainId = int64(int256(block.chainid)) + 1;
        (bytes memory order, bytes memory sig) = _signV6(router, aliceKey, o);
        vm.expectRevert(IRouterErrors.WrongChainId.selector);
        _autoWith(alice, NFPM, tokenId, AutoAction.AUTO_ADJUST, data, order, sig);

        (order, sig) = _signV6(router, aliceKey, _order(address(0xdead), tokenId));
        vm.expectRevert(IRouterErrors.WrongPositionManager.selector);
        _autoWith(alice, NFPM, tokenId, AutoAction.AUTO_ADJUST, data, order, sig);
    }

    function test_auto_badSignature_reverts() public {
        (uint256 tokenId,) = _aliceMints();
        (, uint256 otherKey) = makeAddrAndKey("auOther");
        OrderV6 memory o = _order(NFPM, tokenId);
        o.account = alice;
        (bytes memory order, bytes memory sig) = _signV6(router, otherKey, o);
        vm.expectRevert(IRouterErrors.InvalidSignature.selector);
        _autoWith(alice, NFPM, tokenId, AutoAction.AUTO_ADJUST, abi.encode(_adjustParams(tokenId)), order, sig);
    }

    function test_auto_cancelledOrder_reverts() public {
        (uint256 tokenId,) = _aliceMints();
        (bytes memory order, bytes memory sig) = _signV6(router, aliceKey, _order(NFPM, tokenId));
        bytes32 digest = router.hashOrder(order);
        vm.prank(alice);
        router.cancelOrder(digest, sig);
        assertTrue(router.isOrderCancelled(alice, digest));
        vm.expectRevert(IRouterErrors.OrderCancelled.selector);
        _autoWith(alice, NFPM, tokenId, AutoAction.AUTO_ADJUST, abi.encode(_adjustParams(tokenId)), order, sig);
    }

    function test_auto_onlyOperator() public {
        (uint256 tokenId,) = _aliceMints();
        (bytes memory order, bytes memory sig) = _signV6(router, aliceKey, _order(NFPM, tokenId));
        // neither the account itself nor a stranger may run the bot path
        vm.prank(alice);
        vm.expectRevert();
        router.executeAutomation(
            alice, NFPM, tokenId, uint8(AutoAction.AUTO_ADJUST), abi.encode(_adjustParams(tokenId)), order, sig
        );
        vm.prank(bob);
        vm.expectRevert();
        router.executeAutomation(
            alice, NFPM, tokenId, uint8(AutoAction.AUTO_ADJUST), abi.encode(_adjustParams(tokenId)), order, sig
        );
    }

    /// @dev A user cannot reach another account's position through `execute`: no automation record, so the account is
    /// the caller, who does not hold the token.
    function test_execute_cannotSpoofAutomation() public {
        (uint256 tokenId,) = _aliceMints();
        vm.prank(bob);
        vm.expectRevert(IRouterErrors.NotPositionHolder.selector);
        router.execute(abi.encodeCall(ICoreModify.adjustRange, (_adjustParams(tokenId))));
    }

    function test_automationRecordCleared() public {
        (uint256 tokenId,) = _aliceMints();
        _runAdjust(tokenId);
        _assertRecordCleared();
        // and a later plain `execute` by a stranger is not mistaken for automation
        vm.prank(bob);
        vm.expectRevert(IRouterErrors.NotPositionHolder.selector);
        router.execute(abi.encodeCall(ICoreModify.adjustRange, (_adjustParams(tokenId))));
    }
}

/// @notice executeAutomation on positions staked in a new Aero gauge, and an unstaked Aero one (Base fork).
/// Run with `FOUNDRY_EVM_VERSION=cancun`.
contract AutomationStakedTest is AeroFarmBase, AutomationOrders {
    uint256 internal stakerKey;

    function setUp() public {
        _setUpAero(false);
        (, stakerKey) = makeAddrAndKey("aeroStaker");
        _setValidator();
        _approveGauge(staker, GAUGE_A, true);
        vm.prank(staker);
        IERC721(NFPM).setApprovalForAll(address(router), true);
    }

    function _spotA() internal view returns (uint160 price) {
        (price,,,,,) = ITestPool(POOL_A).slot0();
    }

    function _flowTokens() internal pure returns (address[] memory) {
        return _tokens3(WETH, USDC_BASE, AERO);
    }

    /// @dev Prices AERO against WETH (the pool with tickSpacing 200) so the validator lets the reward be swapped or paid
    /// out; the router warms and the guard prices that pool's TWAP.
    function _rewardRef(OrderV6 memory o, address nfpm) internal pure override returns (OrderV6 memory) {
        return _withPriceRef(o, AERO, nfpm, WETH, 0, 200);
    }

    function _run(uint256 tokenId, AutoAction action, bytes memory data) internal returns (bytes memory) {
        return _auto(stakerKey, staker, NFPM, tokenId, action, data);
    }

    function test_auto_adjust_unstaked_and_staked() public {
        // staked: the new NFT is staked for the same account, the old one is emptied into the wallet
        uint256 stakedId = _stakedA();
        (uint256 newId, uint128 liquidity) = abi.decode(
            _run(stakedId, AutoAction.AUTO_ADJUST, abi.encode(_balancedAdjust(stakedId, POOL_A, TS_A))),
            (uint256, uint128)
        );
        assertTrue(newId != stakedId, "new position");
        assertGt(liquidity, 0);
        _assertStaked(GAUGE_A, staker, newId);
        assertEq(IERC721(NFPM).ownerOf(stakedId), staker, "old NFT to the wallet");
        assertEq(_liq(stakedId), 0, "old NFT emptied");
        _assertRouterClean(_flowTokens());
        _assertRecordCleared();

        // unstaked: the new NFT stays in the wallet
        uint256 walletId = _mint(staker, _mintParams(_key(WETH, USDC_BASE, TS_A), POOL_A, 1 ether, 2_500e6, false));
        (newId, liquidity) = abi.decode(
            _run(walletId, AutoAction.AUTO_ADJUST, abi.encode(_balancedAdjust(walletId, POOL_A, TS_A))),
            (uint256, uint128)
        );
        assertEq(IERC721(NFPM).ownerOf(newId), staker, "new NFT in the wallet");
        assertFalse(ITestGauge(GAUGE_A).stakedContains(staker, newId), "not staked");
        assertEq(_liq(newId), liquidity);
        _assertRouterClean(_flowTokens());
        _assertRecordCleared();
    }

    /// The same chain while staked: each new NFT is staked for the staker, so the holder check goes through the farm.
    function test_recurringRebalanceChain_staked() public {
        uint256 r = _stakedA();
        bytes memory data = abi.encode(_balancedAdjust(r, POOL_A, TS_A));
        (bytes memory order, bytes memory sig) =
            _signV6(router, stakerKey, _orderFor(AutoAction.AUTO_ADJUST, NFPM, r, data));
        vm.recordLogs();
        (uint256 r1,) =
            abi.decode(_autoWith(staker, NFPM, r, AutoAction.AUTO_ADJUST, data, order, sig), (uint256, uint128));
        _assertStaked(GAUGE_A, staker, r1);
        _assertRecorded(r1, _spotA());
        data = abi.encode(_balancedAdjust(r1, POOL_A, TS_A));
        vm.recordLogs();
        (uint256 r2,) =
            abi.decode(_autoWith(staker, NFPM, r1, AutoAction.AUTO_ADJUST, data, order, sig), (uint256, uint128));
        _assertStaked(GAUGE_A, staker, r2);
        _assertRecorded(r2, _spotA());
        (uint256 root, uint32 seq) = router.lineage(staker, NFPM, r2);
        assertEq(root, r);
        assertEq(seq, 2);

        vm.warp(block.timestamp + 1);
        data = abi.encode(_balancedAdjust(r2, POOL_A, TS_A));
        (bytes memory order2, bytes memory sig2) =
            _signV6(router, stakerKey, _orderFor(AutoAction.AUTO_ADJUST, NFPM, r2, data));
        (uint256 r3,) =
            abi.decode(_autoWith(staker, NFPM, r2, AutoAction.AUTO_ADJUST, data, order2, sig2), (uint256, uint128));
        (root, seq) = router.lineage(staker, NFPM, r3);
        assertEq(root, r);
        assertEq(seq, 3);

        data = abi.encode(_balancedAdjust(r3, POOL_A, TS_A));
        vm.expectRevert(IRouterErrors.OrderSuperseded.selector);
        _autoWith(staker, NFPM, r3, AutoAction.AUTO_ADJUST, data, order, sig);
    }

    /// A staked position rebalanced by its staker through `execute` joins the staker's chain: the recurring order
    /// signed on it runs on the new (restaked) position.
    function test_manualRebalance_staked_keepsRecurringChain() public {
        uint256 r = _stakedA();
        bytes memory data = abi.encode(_balancedAdjust(r, POOL_A, TS_A));
        (bytes memory order, bytes memory sig) =
            _signV6(router, stakerKey, _orderFor(AutoAction.AUTO_ADJUST, NFPM, r, data));
        vm.recordLogs();
        vm.prank(staker);
        (uint256 m,) =
            abi.decode(router.execute(abi.encodePacked(ICoreModify.adjustRange.selector, data)), (uint256, uint128));
        _assertStaked(GAUGE_A, staker, m);
        _assertRecorded(m, _spotA());
        (uint256 root, uint32 seq) = router.lineage(staker, NFPM, m);
        assertEq(root, r);
        assertEq(seq, 1);

        data = abi.encode(_balancedAdjust(m, POOL_A, TS_A));
        (uint256 m2,) =
            abi.decode(_autoWith(staker, NFPM, m, AutoAction.AUTO_ADJUST, data, order, sig), (uint256, uint128));
        _assertStaked(GAUGE_A, staker, m2);
        (root, seq) = router.lineage(staker, NFPM, m2);
        assertEq(root, r);
        assertEq(seq, 2);
    }

    /// A staked rebalance whose order prices the emissions (AERO ref): they count as value in, are paid to the wallet
    /// (AERO is not a pool token, so it is not re-deposited and not in the re-deposit base), and the run passes.
    function test_auto_adjust_staked_emissionsValued() public {
        uint256 r = _stakedA();
        assertGt(_earned(GAUGE_A, staker, r), 0, "emissions accrued");
        uint256 aero0 = _bal(AERO, staker);
        bytes memory data = abi.encode(_balancedAdjust(r, POOL_A, TS_A));
        OrderV6 memory plain = _orderFor(AutoAction.AUTO_ADJUST, NFPM, r, data);
        uint256 snap = vm.snapshotState();
        uint256 valueInPlain = _adjustValueIn(r, data, plain);
        vm.revertToState(snap);
        uint256 valueInPriced = _adjustValueIn(r, data, _rewardRef(plain, NFPM));
        assertGt(valueInPriced, valueInPlain, "the emissions are valued");
        assertGt(_bal(AERO, staker), aero0, "the emissions reach the wallet");
    }

    /// @dev Runs a rebalance under `o` and returns the guard's `valueIn` (from `ValueChecked`).
    function _adjustValueIn(uint256 tokenId, bytes memory data, OrderV6 memory o) internal returns (uint256) {
        (bytes memory order, bytes memory sig) = _signV6(router, stakerKey, o);
        vm.recordLogs();
        _autoWith(staker, NFPM, tokenId, AutoAction.AUTO_ADJUST, data, order, sig);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] == keccak256("ValueChecked(address,bytes32,uint256,uint256)")) {
                (uint256 valueIn,) = abi.decode(logs[i].data, (uint256, uint256));
                return valueIn;
            }
        }
        revert("no ValueChecked");
    }

    function test_auto_exit_staked_toWallet() public {
        uint256 tokenId = _stakedA();
        DecreaseAndSwapParams memory p;
        p.nfpm = NFPM;
        p.tokenId = tokenId;
        p.decrease =
            DecreaseParams({liquidity: type(uint128).max, amount0Min: 0, amount1Min: 0, deadline: block.timestamp});
        p.destToken = WETH;
        p.performanceFeeX64 = PERF_FEE_X64;
        (uint160 sqrtP,,,,,) = ITestPool(POOL_A).slot0();
        deal(WETH, address(swapper), 100 ether);
        p.swaps = new SwapParams[](1);
        p.swaps[0] = SwapParams({
            tokenIn: USDC_BASE,
            amountIn: 0,
            tokenOut: WETH,
            amountOutMin: 0,
            swapData: abi.encodeCall(MockSwapRouter.swapAt, (USDC_BASE, WETH, RebalanceMath.quote1(sqrtP, 1e12), 1e12))
        });
        uint256 weth0 = _bal(WETH, staker);
        uint256 out = abi.decode(_run(tokenId, AutoAction.AUTO_EXIT, abi.encode(p)), (uint256));
        assertGt(out, 0);
        assertEq(_bal(WETH, staker) - weth0, out, "to the account");
        assertEq(_bal(WETH, routerOperator), 0, "operator got nothing");
        assertEq(_liq(tokenId), 0, "emptied");
        assertEq(IERC721(NFPM).ownerOf(tokenId), staker, "NFT in the wallet");
        assertFalse(ITestGauge(GAUGE_A).stakedContains(staker, tokenId), "unstaked");
        _assertRouterClean(_flowTokens());
        _assertRecordCleared();
    }

    function test_auto_compound_staked_rewards() public {
        uint256 tokenId = _stakedA();
        uint256 claimed = _earned(GAUGE_A, staker, tokenId);
        assertGt(claimed, 0, "no emissions accrued");
        uint256 fee = _fee(claimed, PERF_FEE_X64);
        uint256 net = claimed - fee;
        SwapParams[] memory swaps = new SwapParams[](2);
        swaps[0] = _mockStep(AERO, net / 3, WETH, 0.0003 ether);
        swaps[1] = _mockStep(AERO, net / 3, USDC_BASE, 1e6);
        uint128 l0 = _liq(tokenId);
        uint128 added =
            abi.decode(_run(tokenId, AutoAction.AUTO_COMPOUND, abi.encode(_compoundParams(tokenId, swaps))), (uint128));
        assertGt(added, 0, "added");
        assertEq(_liq(tokenId), l0 + added, "liquidity");
        _assertStaked(GAUGE_A, staker, tokenId);
        assertEq(_bal(AERO, routerFeeTaker), fee, "performance fee on the reward");
        assertEq(_bal(AERO, routerOperator), 0, "operator got nothing");
        _assertRouterClean(_flowTokens());
        _assertRecordCleared();
    }

    function test_auto_harvest_staked_rewards() public {
        uint256 tokenId = _stakedA();
        uint256 claimed = _earned(GAUGE_A, staker, tokenId);
        uint256 a0 = _bal(AERO, staker);
        uint256 out = abi.decode(
            _run(tokenId, AutoAction.AUTO_HARVEST, abi.encode(_harvestParams(tokenId, AERO, _noSwaps()))), (uint256)
        );
        assertEq(out, claimed - _fee(claimed, PERF_FEE_X64));
        assertEq(_bal(AERO, staker) - a0, out);
        _assertStaked(GAUGE_A, staker, tokenId);
        _assertRecordCleared();
    }

    /// @dev A position someone else staked: the operator cannot run it for the wrong account.
    function test_auto_notHolder_staked_reverts() public {
        uint256 tokenId = _stakedA();
        (address mallory, uint256 malloryKey) = makeAddrAndKey("aeroMallory");
        (bytes memory order, bytes memory sig) = _signV6(router, malloryKey, _order(NFPM, tokenId));
        bytes memory data = abi.encode(_balancedAdjust(tokenId, POOL_A, TS_A));
        vm.expectRevert(IRouterErrors.NotPositionHolder.selector);
        _autoWith(mallory, NFPM, tokenId, AutoAction.AUTO_ADJUST, data, order, sig);
        _assertStaked(GAUGE_A, staker, tokenId);
    }

    function test_auto_paramsTargetMismatch_staked_reverts() public {
        uint256 tokenId = _stakedA();
        uint256 other = _mint(staker, _mintParams(_key(WETH, USDC_BASE, TS_A), POOL_A, 1 ether, 2_500e6, true));
        bytes memory data = abi.encode(_balancedAdjust(other, POOL_A, TS_A));
        (bytes memory order, bytes memory sig) = _signV6(router, stakerKey, _order(NFPM, tokenId));
        vm.expectRevert(IOrderValidator.WrongTarget.selector);
        _autoWith(staker, NFPM, tokenId, AutoAction.AUTO_ADJUST, data, order, sig);
        _assertStaked(GAUGE_A, staker, other);
    }

    /// @dev A plain `execute` by a stranger on a staked position is not mistaken for automation after a bot run.
    function test_execute_cannotSpoofAutomation_staked() public {
        uint256 tokenId = _stakedA();
        bytes memory call = abi.encodeCall(ICoreModify.adjustRange, (_adjustParams(tokenId, POOL_A, TS_A)));
        vm.prank(attacker);
        vm.expectRevert(IRouterErrors.NotPositionHolder.selector);
        router.execute(call);
    }
}
