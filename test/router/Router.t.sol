// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.0;

import "forge-std/Test.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC721/IERC721.sol";
import "@openzeppelin/contracts/token/ERC721/IERC721Receiver.sol";
import {V3UtilsRouter} from "../../src/router/V3UtilsRouter.sol";
import {IAccessManager} from "../../src/router/access/IAccessManager.sol";
import {IAccessManaged} from "../../src/router/access/IAccessManaged.sol";
import {RouterAccess} from "../../src/router/access/RouterAccess.sol";
import {ManagerSetup} from "./helpers/ManagerSetup.sol";
import {ICoreModify} from "../../src/router/interfaces/ICoreModify.sol";
import {RouterStorage} from "../../src/router/RouterStorage.sol";
import {IRouterErrors} from "../../src/router/IRouterErrors.sol";
import {FeeType, AutoAction} from "../../src/router/RouterTypes.sol";
import {Position, PoolKey, PositionView} from "../../src/router/RouterTypes.sol";
import {OrderV6, OrderHashV6} from "../../src/router/order/OrderV6.sol";
import {OrderV6Builder} from "./order/OrderV6Builder.sol";
import {MockOrderValidator} from "./mocks/MockOrderValidator.sol";
import {MockPriceGuard} from "./mocks/MockPriceGuard.sol";
import {IPriceGuard} from "../../src/router/interfaces/IPriceGuard.sol";
import {
    MockModule,
    MockFarm,
    MockRevertingFarm,
    MockNfpm,
    MockDecimalsToken,
    MockReentrantModule,
    MockERC20,
    MockERC721,
    MockNativePayer,
    MockRevertingFlow
} from "./mocks/MockModule.sol";

contract RouterTest is Test, OrderV6Builder {
    uint64 constant GAS_CAP = 5534023222112865280;
    uint64 constant PROTOCOL_CAP = 5534023222112865280;
    uint64 constant PERFORMANCE_CAP = 5902958103587057000;

    event CancelOrder(address user, bytes32 hash, bytes signature);
    event AutoSelectorSet(uint8 indexed action, bytes4 selector);
    event OrderValidatorSet(address validator);
    event NoncesInvalidated(address indexed account, uint256 newMinNonce);
    event OrderExecuted(address indexed account, bytes32 indexed digest, address nfpm, uint256 tokenId, uint8 action);
    event PositionLinked(
        address indexed account, address indexed nfpm, uint256 oldTokenId, uint256 newTokenId, uint256 root, uint32 seq
    );
    event PriceGuardSet(address guard);
    event TwapWarming(address indexed account, bytes32 indexed digest, address pool);
    event ValueChecked(address indexed account, bytes32 indexed digest, uint256 valueIn, uint256 valueOut);

    V3UtilsRouter router;
    IAccessManager manager;
    MockPriceGuard guard;
    MockModule module;
    MockNfpm nfpm;
    MockOrderValidator validator;

    address deployer = makeAddr("routerDeployer");
    address admin = makeAddr("routerAdmin");
    address operator = makeAddr("routerOperator");
    address withdrawer = makeAddr("routerWithdrawer");
    address swapRouter = makeAddr("routerSwapRouter");
    address feeTaker = makeAddr("routerFeeTaker");
    address weth = makeAddr("routerWeth");
    address alice;
    uint256 aliceKey;
    address bob;
    uint256 bobKey;

    function setUp() public {
        (alice, aliceKey) = makeAddrAndKey("routerAlice");
        (bob, bobKey) = makeAddrAndKey("routerBob");
        router = _deploy();
        manager = ManagerSetup.deploy(admin);
        vm.prank(deployer, deployer);
        router.initialize(address(manager), swapRouter, feeTaker, weth, 0);
        ManagerSetup.wireRouter(manager, admin, address(router), operator, withdrawer);
        _mapAutoSelectors();
        module = new MockModule();
        nfpm = new MockNfpm();
        validator = new MockOrderValidator();
        guard = new MockPriceGuard();
        vm.startPrank(admin);
        router.setOrderValidator(address(validator));
        router.setPriceGuard(address(guard));
        router.setModule(MockModule.setView.selector, address(module));
        router.setModule(MockModule.setMint.selector, address(module));
        router.setModule(MockModule.setReady.selector, address(module));
        router.setModule(MockModule.setEarn.selector, address(module));
        router.setModule(MockModule.setFee.selector, address(module));
        router.setModule(MockModule.earn.selector, address(module));
        router.setModule(MockModule.earnedLengths.selector, address(module));
        vm.stopPrank();
        _setView(_view(), 79228162514264337593543950336, 7, 10);
    }

    function _view() internal pure returns (Position memory p) {
        p.key = PoolKey(address(0xA1), address(0xB2), 500, 10, address(0));
        p.tickLower = -100;
        p.tickUpper = 100;
        p.liquidity = 12345;
    }

    /// @dev Sets what the adapter stand-in reports; it runs delegatecalled, so it stores in the router's context.
    function _setView(Position memory p, uint160 sqrtPriceX96, int24 tick, int24 tickSpacing) internal {
        _setViewFor(TOKEN_ID, p, sqrtPriceX96, tick, tickSpacing);
    }

    function _setViewFor(uint256 id, Position memory p, uint160 sqrtPriceX96, int24 tick, int24 tickSpacing) internal {
        router.execute(abi.encodeCall(MockModule.setView, (p, sqrtPriceX96, tick, tickSpacing, id)));
    }

    // ------------------------------------------------------------------ helpers

    function _deploy() internal returns (V3UtilsRouter r) {
        vm.etch(swapRouter, hex"00"); // a non-zero swap router needs code
        vm.prank(deployer, deployer);
        r = new V3UtilsRouter();
    }

    function _unauthorized(address account) internal pure returns (bytes memory) {
        return abi.encodeWithSelector(IAccessManaged.AccessManagedUnauthorized.selector, account);
    }

    function _slot(uint256 offset) internal view returns (bytes32) {
        return vm.load(address(router), bytes32(uint256(RouterStorage.SLOT) + offset));
    }

    /// @dev A recurring rebalance order (reusable); tests that need another kind build it with the builders.
    function _order(address nfpm_, uint256 tokenId) internal view returns (bytes memory) {
        return abi.encode(_rebalanceOrder(nfpm_, tokenId, true));
    }

    function _sign(uint256 key, bytes memory order) internal view returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(key, router.hashOrder(order));
        return abi.encodePacked(r, s, v);
    }

    /// @dev The deploy script's action -> flow mapping.
    function _mapAutoSelectors() internal {
        vm.startPrank(admin);
        router.setAutoSelector(uint8(AutoAction.AUTO_ADJUST), ICoreModify.adjustRange.selector);
        router.setAutoSelector(uint8(AutoAction.AUTO_EXIT), ICoreModify.decreaseAndSwap.selector);
        router.setAutoSelector(uint8(AutoAction.AUTO_COMPOUND), ICoreModify.compound.selector);
        router.setAutoSelector(uint8(AutoAction.AUTO_HARVEST), ICoreModify.harvest.selector);
        vm.stopPrank();
    }

    function _setModule(bytes4 sel) internal {
        vm.prank(admin);
        router.setModule(sel, address(module));
    }

    // ------------------------------------------------------------------ storage and types

    function test_storageSlot_matchesErc7201() public view {
        bytes32 expected =
            keccak256(abi.encode(uint256(keccak256("krystal.v3utils.router.storage")) - 1)) & ~bytes32(uint256(0xff));
        assertEq(RouterStorage.SLOT, expected);
        // layout() points at the slot: config written by initialize sits at its field offsets
        assertEq(address(uint160(uint256(_slot(0)))), swapRouter);
        assertEq(address(uint160(uint256(_slot(1)))), feeTaker);
        assertEq(address(uint160(uint256(_slot(2)))), weth);
        assertEq(uint256(_slot(3)), 1); // nativeScale (WRAPPED)
    }

    function test_feeTypeOrdinals() public pure {
        assertEq(uint8(FeeType.GAS_FEE), 0);
        assertEq(uint8(FeeType.PERFORMANCE_FEE), 1);
        assertEq(uint8(FeeType.PROTOCOL_FEE), 2);
    }

    // ------------------------------------------------------------------ initialize

    function test_initialize_onlyDeployerOnce_andDefaults() public {
        V3UtilsRouter r = _deploy();
        address rando = makeAddr("routerFrontRunner");

        // a front-runner, also when the deployer is only the tx.origin and not the caller, cannot initialize
        vm.prank(rando, rando);
        vm.expectRevert(IRouterErrors.NotInitializer.selector);
        r.initialize(address(manager), rando, rando, rando, 0);
        vm.prank(rando, deployer);
        vm.expectRevert(IRouterErrors.NotInitializer.selector);
        r.initialize(address(manager), rando, rando, rando, 0);

        vm.startPrank(deployer, deployer);
        vm.expectRevert(abi.encodeWithSelector(IAccessManaged.AccessManagedInvalidAuthority.selector, address(0)));
        r.initialize(address(0), swapRouter, feeTaker, weth, 0);
        vm.expectRevert(IRouterErrors.ZeroAddress.selector);
        r.initialize(address(manager), swapRouter, address(0), weth, 0);
        vm.expectRevert(IRouterErrors.ZeroAddress.selector);
        r.initialize(address(manager), swapRouter, feeTaker, address(0), 0);
        vm.expectRevert(IRouterErrors.InvalidNativeConfig.selector);
        r.initialize(address(manager), swapRouter, feeTaker, weth, 2);
        address token19 = address(new MockDecimalsToken(19));
        vm.expectRevert(IRouterErrors.InvalidNativeConfig.selector);
        r.initialize(address(manager), swapRouter, feeTaker, token19, 1);

        r.initialize(address(manager), swapRouter, feeTaker, weth, 0);
        vm.expectRevert(IRouterErrors.AlreadyInitialized.selector);
        r.initialize(address(manager), swapRouter, feeTaker, weth, 0);
        vm.stopPrank();

        assertEq(r.maxFeeX64(FeeType.GAS_FEE), GAS_CAP);
        assertEq(r.maxFeeX64(FeeType.PROTOCOL_FEE), PROTOCOL_CAP);
        assertEq(r.maxFeeX64(FeeType.PERFORMANCE_FEE), PERFORMANCE_CAP);
        assertEq(r.swapRouter(), swapRouter);
        assertEq(r.feeTaker(), feeTaker);
        assertEq(r.weth(), weth);
        assertEq(r.nativeMode(), 0);
        assertEq(r.nativeScale(), 1);
        assertFalse(r.locked());
        assertEq(r.authority(), address(manager));
        (bool isAdmin,) = manager.hasRole(RouterAccess.ADMIN_ROLE, admin);
        assertTrue(isAdmin);
        (bool isOp,) = manager.hasRole(RouterAccess.V3_ROUTER_OPERATOR, operator);
        assertTrue(isOp);
        (bool isW,) = manager.hasRole(RouterAccess.WITHDRAWER, withdrawer);
        assertTrue(isW);
        // the deployer gets no role
        (bool depAdmin,) = manager.hasRole(RouterAccess.ADMIN_ROLE, deployer);
        assertFalse(depAdmin);

        // ENSHRINED derives the scale from the token's decimals
        V3UtilsRouter e = _deploy();
        address token6 = address(new MockDecimalsToken(6));
        vm.prank(deployer, deployer);
        e.initialize(address(manager), swapRouter, feeTaker, token6, 1);
        assertEq(e.nativeMode(), 1);
        assertEq(e.nativeScale(), 1e12);
    }

    /// A codeless swap router would take native-input swaps' value and pass a 0 `amountOutMin` (PR #65 review).
    function test_swapRouter_requiresCodeOrZero() public {
        address eoa = makeAddr("routerEoaSwapRouter");

        V3UtilsRouter r = _deploy();
        vm.startPrank(deployer, deployer);
        vm.expectRevert(IRouterErrors.InvalidTarget.selector);
        r.initialize(address(manager), eoa, feeTaker, weth, 0);
        r.initialize(address(manager), address(0), feeTaker, weth, 0); // swaps off
        vm.stopPrank();
        assertEq(r.swapRouter(), address(0));

        vm.startPrank(admin);
        vm.expectRevert(IRouterErrors.InvalidTarget.selector);
        router.setSwapRouter(eoa);
        assertEq(router.swapRouter(), swapRouter);
        router.setSwapRouter(address(0));
        assertEq(router.swapRouter(), address(0));
        router.setSwapRouter(address(module));
        assertEq(router.swapRouter(), address(module));
        vm.stopPrank();
    }

    // ------------------------------------------------------------------ execute

    function test_execute_dispatchesBySelector_preservesSender() public {
        _setModule(MockModule.ping.selector);
        assertEq(router.module(MockModule.ping.selector), address(module));
        vm.deal(alice, 1 ether);
        vm.prank(alice);
        bytes memory ret = router.execute{value: 1 wei}(abi.encodeCall(MockModule.ping, ()));
        (address sender, address self) = abi.decode(ret, (address, address));
        assertEq(sender, alice);
        assertEq(self, address(router));

        // the module writes the router's RouterStorage
        _setModule(MockModule.poke.selector);
        address newTaker = makeAddr("routerPokedTaker");
        vm.prank(alice);
        router.execute(abi.encodeCall(MockModule.poke, (newTaker)));
        assertEq(router.feeTaker(), newTaker);

        // reverts bubble unchanged
        _setModule(MockModule.boom.selector);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(MockModule.Boom.selector, 42));
        router.execute(abi.encodeCall(MockModule.boom, ()));
    }

    function test_execute_unknownSelector_reverts() public {
        vm.prank(alice);
        vm.expectRevert(IRouterErrors.UnknownSelector.selector);
        router.execute(abi.encodeCall(MockModule.ping, ()));
        // shorter than a selector
        vm.prank(alice);
        vm.expectRevert(IRouterErrors.UnknownSelector.selector);
        router.execute(hex"01");
    }

    // ------------------------------------------------------------------ registries and lock

    function test_registries_requireCode_andAdminRole() public {
        address eoa = makeAddr("routerEoaTarget");
        address n = address(nfpm);
        address code = address(module);

        vm.startPrank(admin);
        vm.expectRevert(IRouterErrors.InvalidTarget.selector);
        router.setModule(MockModule.ping.selector, eoa);
        vm.expectRevert(IRouterErrors.InvalidTarget.selector);
        router.setAdapter(n, eoa);
        vm.expectRevert(IRouterErrors.InvalidTarget.selector);
        router.setFarm(n, eoa);
        vm.stopPrank();

        bytes memory err = _unauthorized(alice);
        vm.startPrank(alice);
        vm.expectRevert(err);
        router.setModule(MockModule.ping.selector, code);
        vm.expectRevert(err);
        router.setAdapter(n, code);
        vm.expectRevert(err);
        router.setFarm(n, code);
        vm.expectRevert(err);
        router.setSwapRouter(code);
        vm.expectRevert(err);
        router.setFeeTaker(code);
        vm.expectRevert(err);
        router.setNativeConfig(code, 0);
        vm.expectRevert(err);
        router.setMaxFeeX64(FeeType.GAS_FEE, 0);
        vm.expectRevert(err);
        router.lock();
        vm.stopPrank();

        vm.startPrank(admin);
        router.setModule(MockModule.ping.selector, code);
        router.setAdapter(n, code);
        router.setFarm(n, code);
        assertEq(router.module(MockModule.ping.selector), code);
        assertEq(router.adapter(n), code);
        assertEq(router.farm(n), code);
        router.setModule(MockModule.ping.selector, address(0));
        router.setAdapter(n, address(0));
        router.setFarm(n, address(0));
        vm.stopPrank();
        assertEq(router.module(MockModule.ping.selector), address(0));
        assertEq(router.adapter(n), address(0));
        assertEq(router.farm(n), address(0));
    }

    function test_lock_freezesRegistriesSwapRouterNative_capsOnlyDown() public {
        address code = address(module);
        vm.startPrank(admin);
        // before lock, caps can go up
        router.setMaxFeeX64(FeeType.GAS_FEE, GAS_CAP + 1);
        assertEq(router.maxFeeX64(FeeType.GAS_FEE), GAS_CAP + 1);

        router.lock();
        assertTrue(router.locked());
        vm.expectRevert(IRouterErrors.Locked.selector);
        router.setModule(MockModule.ping.selector, code);
        vm.expectRevert(IRouterErrors.Locked.selector);
        router.setModule(MockModule.ping.selector, address(0));
        vm.expectRevert(IRouterErrors.Locked.selector);
        router.setAdapter(address(nfpm), code);
        vm.expectRevert(IRouterErrors.Locked.selector);
        router.setFarm(address(nfpm), code);
        vm.expectRevert(IRouterErrors.Locked.selector);
        router.setSwapRouter(code);
        vm.expectRevert(IRouterErrors.Locked.selector);
        router.setNativeConfig(weth, 0);

        router.setMaxFeeX64(FeeType.PERFORMANCE_FEE, 1 << 60);
        assertEq(router.maxFeeX64(FeeType.PERFORMANCE_FEE), 1 << 60);
        router.setMaxFeeX64(FeeType.PERFORMANCE_FEE, 1 << 60); // equal is not a raise
        vm.expectRevert(IRouterErrors.Locked.selector);
        router.setMaxFeeX64(FeeType.PERFORMANCE_FEE, PERFORMANCE_CAP);
        assertEq(router.maxFeeX64(FeeType.PERFORMANCE_FEE), 1 << 60);

        address newTaker = makeAddr("routerNewTaker");
        router.setFeeTaker(newTaker);
        assertEq(router.feeTaker(), newTaker);
        vm.expectRevert(IRouterErrors.ZeroAddress.selector);
        router.setFeeTaker(address(0));
        vm.stopPrank();
        assertEq(router.swapRouter(), swapRouter);
        assertEq(router.weth(), weth);
    }

    // ------------------------------------------------------------------ receivers

    /// @dev `execute` calldata: `n` delivers `tokenId` from `from` into the router while a module holds `record`.
    function _receiveCall(MockNfpm n, address from, uint256 tokenId, bytes32 record)
        internal
        pure
        returns (bytes memory)
    {
        return abi.encodeCall(MockModule.receiveNft, (n, from, tokenId, record));
    }

    function test_onERC721Received_onlyExpected() public {
        address from = makeAddr("routerNftFrom");
        bytes32 record = keccak256(abi.encode(address(nfpm), from, uint256(7)));
        _setModule(MockModule.receiveNft.selector);

        // unregistered NFPM, even with a matching record
        vm.expectRevert(IRouterErrors.UnexpectedNft.selector);
        router.execute(_receiveCall(nfpm, from, 7, record));

        // registered, no record
        vm.prank(admin);
        router.setAdapter(address(nfpm), address(module));
        vm.expectRevert(IRouterErrors.UnexpectedNft.selector);
        nfpm.deliver(address(router), from, 7);
        vm.expectRevert(IRouterErrors.UnexpectedNft.selector);
        router.execute(_receiveCall(nfpm, from, 7, bytes32(0)));

        // mismatched token, sender or NFPM
        vm.expectRevert(IRouterErrors.UnexpectedNft.selector);
        router.execute(_receiveCall(nfpm, from, 8, record));
        vm.expectRevert(IRouterErrors.UnexpectedNft.selector);
        router.execute(_receiveCall(nfpm, alice, 7, record));
        MockNfpm other = new MockNfpm();
        vm.prank(admin);
        router.setAdapter(address(other), address(module));
        vm.expectRevert(IRouterErrors.UnexpectedNft.selector);
        router.execute(_receiveCall(other, from, 7, record));

        // match
        bytes memory ret = router.execute(_receiveCall(nfpm, from, 7, record));
        assertEq(abi.decode(ret, (bytes4)), IERC721Receiver.onERC721Received.selector);
    }

    /// A record a module leaves behind is cleared by the router when the module returns.
    function test_expectedNft_clearedAfterModuleCall() public {
        address from = makeAddr("routerNftFrom");
        bytes32 record = keccak256(abi.encode(address(nfpm), from, uint256(7)));
        vm.prank(admin);
        router.setAdapter(address(nfpm), address(module));
        _setModule(MockModule.expectNft.selector);
        router.execute(abi.encodeCall(MockModule.expectNft, (record)));
        assertEq(_slot(10), bytes32(0));
        vm.expectRevert(IRouterErrors.UnexpectedNft.selector);
        nfpm.deliver(address(router), from, 7);
        // the executeAutomation path is covered in test_executeAutomation_dispatchesEachAction
    }

    function test_receive_onlyWeth() public {
        vm.deal(alice, 1 ether);
        vm.deal(weth, 1 ether);

        vm.prank(alice);
        (bool sent, bytes memory ret) = address(router).call{value: 1}("");
        assertFalse(sent);
        assertEq(ret, abi.encodeWithSelector(IRouterErrors.UnexpectedNative.selector));

        vm.prank(weth);
        (sent,) = address(router).call{value: 1}("");
        assertTrue(sent);
        assertEq(address(router).balance, 1);

        // ENSHRINED: there is no wrapper to unwrap from, so nothing is accepted
        address token6 = address(new MockDecimalsToken(6));
        vm.prank(admin);
        router.setNativeConfig(token6, 1);
        assertEq(router.weth(), token6);
        assertEq(router.nativeMode(), 1);
        assertEq(router.nativeScale(), 1e12);
        vm.deal(token6, 1 ether);
        vm.prank(token6);
        (sent, ret) = address(router).call{value: 1}("");
        assertFalse(sent);
        assertEq(ret, abi.encodeWithSelector(IRouterErrors.UnexpectedNative.selector));
    }

    /// While a flow runs (`execute` or `executeAutomation` holds the reentrancy guard), native is accepted from anyone,
    /// in both native modes: an aggregator step that outputs native, a swap router's refund, a farm or NFPM paying
    /// native. The flow's ledger scopes it to the call. Outside a flow the same sender is still refused.
    function test_receive_duringFlow_fromAnyone() public {
        MockNativePayer payer = new MockNativePayer();
        vm.deal(address(payer), 10 ether);
        _setModule(MockModule.receiveNative.selector);

        // outside a flow: refused
        vm.expectRevert(IRouterErrors.UnexpectedNative.selector);
        payer.pay(address(router), 1);

        // WRAPPED, mid-flow: accepted from a non-weth sender
        router.execute(abi.encodeCall(MockModule.receiveNative, (payer, 1 ether)));
        assertEq(address(router).balance, 1 ether);

        // and through executeAutomation (the module answers under a mapped action's selector)
        _setUpAutomation();
        vm.startPrank(admin);
        router.setAdapter(address(nfpm), address(module));
        router.setAutoSelector(7, MockModule.receiveNative.selector);
        vm.stopPrank();
        vm.prank(operator);
        router.executeAutomation(alice, address(nfpm), TOKEN_ID, 7, abi.encode(payer, uint256(2 ether)), aOrder, aSig);
        assertEq(address(router).balance, 3 ether);

        // ENSHRINED, mid-flow: accepted too; outside a flow: refused
        address token6 = address(new MockDecimalsToken(6));
        vm.prank(admin);
        router.setNativeConfig(token6, 1);
        router.execute(abi.encodeCall(MockModule.receiveNative, (payer, 1 ether)));
        assertEq(address(router).balance, 4 ether);
        vm.expectRevert(IRouterErrors.UnexpectedNative.selector);
        payer.pay(address(router), 1);
    }

    // ------------------------------------------------------------------ pause and rescue

    function test_pause_blocksExecuteAndAutomation() public {
        _setModule(MockModule.ping.selector);
        bytes memory err = _unauthorized(alice);
        vm.prank(alice);
        vm.expectRevert(err);
        router.pause();

        vm.prank(admin);
        router.pause();
        vm.prank(alice);
        vm.expectRevert("Pausable: paused");
        router.execute(abi.encodeCall(MockModule.ping, ()));
        bytes memory order = _order(address(nfpm), 1);
        vm.prank(operator);
        vm.expectRevert("Pausable: paused");
        router.executeAutomation(alice, address(nfpm), 1, uint8(AutoAction.AUTO_EXIT), "", order, "");

        vm.prank(admin);
        router.unpause();
        vm.prank(alice);
        router.execute(abi.encodeCall(MockModule.ping, ()));
    }

    function test_withdraw_onlyWithdrawer() public {
        address to = makeAddr("routerRescueTo");
        MockERC20 token = new MockERC20();
        MockERC721 nft = new MockERC721();
        token.mint(address(router), 100);
        nft.mint(address(router), 3);
        vm.deal(address(router), 1 ether);

        bytes memory err = _unauthorized(alice);
        vm.startPrank(alice);
        vm.expectRevert(err);
        router.withdrawERC20(IERC20(address(token)), to);
        vm.expectRevert(err);
        router.withdrawERC721(IERC721(address(nft)), 3, to);
        vm.expectRevert(err);
        router.withdrawNative(to);
        vm.stopPrank();
        // the admin is not a withdrawer either
        err = _unauthorized(admin);
        vm.prank(admin);
        vm.expectRevert(err);
        router.withdrawERC20(IERC20(address(token)), to);

        vm.startPrank(withdrawer);
        router.withdrawERC20(IERC20(address(token)), to);
        router.withdrawERC721(IERC721(address(nft)), 3, to);
        router.withdrawNative(to);
        vm.stopPrank();
        assertEq(token.balanceOf(to), 100);
        assertEq(token.balanceOf(address(router)), 0);
        assertEq(nft.ownerOf(3), to);
        assertEq(to.balance, 1 ether);
        assertEq(address(router).balance, 0);
    }

    // ------------------------------------------------------------------ orders

    function test_cancelOrder_andHashOrder_domain() public {
        bytes32 domain = keccak256(
            abi.encode(
                keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"),
                keccak256("V3UtilsRouter"),
                keccak256("1"),
                block.chainid,
                address(router)
            )
        );
        assertEq(router.DOMAIN_SEPARATOR(), domain);

        bytes memory order = _order(address(nfpm), 1);
        bytes32 digest = router.hashOrder(order);
        assertEq(
            digest, keccak256(abi.encodePacked("\x19\x01", domain, OrderHashV6.hash(abi.decode(order, (OrderV6)))))
        );

        // a signature by someone else cannot cancel alice's order
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(bobKey, digest);
        vm.prank(alice);
        vm.expectRevert(IRouterErrors.InvalidSignature.selector);
        router.cancelOrder(digest, abi.encodePacked(r, s, v));

        (v, r, s) = vm.sign(aliceKey, digest);
        bytes memory sig = abi.encodePacked(r, s, v);
        assertFalse(router.isOrderCancelled(alice, digest));
        vm.expectEmit(address(router));
        emit CancelOrder(alice, digest, sig);
        vm.prank(alice);
        router.cancelOrder(digest, sig);
        // scoped per actor
        assertTrue(router.isOrderCancelled(alice, digest));
        assertFalse(router.isOrderCancelled(bob, digest));
    }

    // ------------------------------------------------------------------ automation checks (unit; e2e in Task 10)

    uint256 constant TOKEN_ID = 5;
    bytes aOrder;
    bytes aSig;
    bytes aData = abi.encode(uint256(123), address(0xBEEF));

    function _setUpAutomation() internal {
        nfpm.setOwner(TOKEN_ID, alice);
        aOrder = _order(address(nfpm), TOKEN_ID);
        aSig = _sign(aliceKey, aOrder);
    }

    /// @dev The operator runs `action` for `account` on TOKEN_ID with the given order and signature.
    function _auto(address account, AutoAction action, bytes memory order, bytes memory sig)
        internal
        returns (bytes memory)
    {
        return _autoRaw(account, uint8(action), order, sig);
    }

    /// @dev `_auto` with a raw action number, for actions the enum does not name.
    function _autoRaw(address account, uint8 action, bytes memory order, bytes memory sig)
        internal
        returns (bytes memory)
    {
        vm.prank(operator);
        return router.executeAutomation(account, address(nfpm), TOKEN_ID, action, aData, order, sig);
    }

    function test_executeAutomation_checksInOrder() public {
        _setUpAutomation();
        AutoAction a = AutoAction.AUTO_ADJUST;
        uint8 a8 = uint8(a);

        // 1. operator only
        bytes memory err = _unauthorized(alice);
        vm.prank(alice);
        vm.expectRevert(err);
        router.executeAutomation(alice, address(nfpm), TOKEN_ID, a8, aData, aOrder, aSig);

        // 2. adapter registered; checked before the holder (ownerOf of token 999 reverts) and the order
        vm.expectRevert(IRouterErrors.UnsupportedNfpm.selector);
        _auto(alice, a, aOrder, aSig);
        bytes memory bobSig = _sign(bobKey, aOrder);
        vm.prank(operator);
        vm.expectRevert(IRouterErrors.UnsupportedNfpm.selector);
        router.executeAutomation(alice, address(nfpm), 999, a8, aData, aOrder, bobSig);
        vm.prank(admin);
        router.setAdapter(address(nfpm), address(module));

        // 3. holder: bob neither owns nor (no farm) stakes it, even with a valid order of his own; and the holder
        // check comes before the signature check
        vm.expectRevert(IRouterErrors.NotPositionHolder.selector);
        _auto(bob, a, aOrder, bobSig);
        vm.expectRevert(IRouterErrors.NotPositionHolder.selector);
        _auto(bob, a, aOrder, aSig);

        // 4. order: chain, NFPM, signature
        OrderV6 memory o = abi.decode(aOrder, (OrderV6));
        o.chainId = 999;
        bytes memory bad = abi.encode(o);
        bytes memory badSig = _sign(aliceKey, bad);
        vm.expectRevert(IRouterErrors.WrongChainId.selector);
        _auto(alice, a, bad, badSig);
        vm.expectRevert(IRouterErrors.WrongChainId.selector); // chain is checked before the signature
        _auto(alice, a, bad, bobSig);
        o.chainId = int64(int256(block.chainid));
        o.nfpmAddress = makeAddr("routerOtherNfpm");
        bad = abi.encode(o);
        badSig = _sign(aliceKey, bad);
        vm.expectRevert(IRouterErrors.WrongPositionManager.selector);
        _auto(alice, a, bad, badSig);
        vm.expectRevert(IRouterErrors.WrongPositionManager.selector); // NFPM is checked before the signature
        _auto(alice, a, bad, bobSig);
        vm.expectRevert(IRouterErrors.InvalidSignature.selector);
        _auto(alice, a, aOrder, bobSig);

        // all checks pass, but no module for the action's flow yet
        vm.expectRevert(IRouterErrors.UnknownSelector.selector);
        _auto(alice, a, aOrder, aSig);

        // ... and not cancelled
        _setModule(ICoreModify.adjustRange.selector);
        _auto(alice, a, aOrder, aSig);
        bytes32 digest = router.hashOrder(aOrder);
        vm.prank(alice);
        router.cancelOrder(digest, aSig);
        vm.expectRevert(IRouterErrors.OrderCancelled.selector);
        _auto(alice, a, aOrder, aSig);
    }

    /// Each action dispatches its flow's selector with the bot's actionData, under the recorded account and target,
    /// and the record is cleared afterwards.
    function test_executeAutomation_dispatchesEachAction() public {
        _setUpAutomation();
        vm.prank(admin);
        router.setAdapter(address(nfpm), address(module));
        bytes4[4] memory sels = [
            ICoreModify.adjustRange.selector,
            ICoreModify.decreaseAndSwap.selector,
            ICoreModify.compound.selector,
            ICoreModify.harvest.selector
        ];
        for (uint256 i; i < 4; ++i) {
            _setModule(sels[i]);
            bytes memory ret = _autoRaw(alice, uint8(i), aOrder, aSig);
            (address account, bytes32 target, bytes memory data) = abi.decode(ret, (address, bytes32, bytes));
            assertEq(account, alice);
            assertEq(target, keccak256(abi.encode(address(nfpm), TOKEN_ID)));
            assertEq(data, abi.encodePacked(sels[i], aData));
            // slot 8 packs `locked` (false here) with automationAccount; slot 9 is automationTarget
            assertEq(_slot(8), bytes32(0));
            assertEq(_slot(9), bytes32(0));
            // the stale NFT record the module left is cleared by the router
            assertEq(_slot(10), bytes32(0));
        }
    }

    /// With a farm registered, the staker passes (the NFT is not in their wallet), and the wallet owner still does.
    function test_executeAutomation_farmHolder() public {
        _setUpAutomation();
        vm.startPrank(admin);
        router.setAdapter(address(nfpm), address(module));
        router.setModule(ICoreModify.decreaseAndSwap.selector, address(module));
        router.setFarm(address(nfpm), address(new MockFarm(bob)));
        vm.stopPrank();
        bytes memory ret = _auto(bob, AutoAction.AUTO_EXIT, aOrder, _sign(bobKey, aOrder));
        (address account,,) = abi.decode(ret, (address, bytes32, bytes));
        assertEq(account, bob);
        ret = _auto(alice, AutoAction.AUTO_EXIT, aOrder, aSig);
        (account,,) = abi.decode(ret, (address, bytes32, bytes));
        assertEq(account, alice);
        address carol = makeAddr("routerCarol");
        vm.expectRevert(IRouterErrors.NotPositionHolder.selector);
        _auto(carol, AutoAction.AUTO_EXIT, aOrder, aSig);
    }

    /// The wallet check comes first, so a farm whose holder check reverts never blocks the wallet holder.
    function test_executeAutomation_revertingFarm_walletHolderPasses() public {
        _setUpAutomation();
        vm.startPrank(admin);
        router.setAdapter(address(nfpm), address(module));
        router.setModule(ICoreModify.decreaseAndSwap.selector, address(module));
        router.setFarm(address(nfpm), address(new MockRevertingFarm()));
        vm.stopPrank();
        bytes memory ret = _auto(alice, AutoAction.AUTO_EXIT, aOrder, aSig);
        (address account,,) = abi.decode(ret, (address, bytes32, bytes));
        assertEq(account, alice);
        // a non-owner falls through to the farm, whose revert bubbles
        bytes memory bobSig = _sign(bobKey, aOrder);
        vm.expectRevert(MockRevertingFarm.FarmDown.selector);
        _auto(bob, AutoAction.AUTO_EXIT, aOrder, bobSig);
    }

    /// The action -> flow selector registry: admin only, 0 unsets, frozen by lock, stored after `expectedNft`.
    function test_autoSelector_adminOnly_unset_frozenByLock() public {
        // the deploy mapping (set in setUp)
        assertEq(router.autoSelector(0), ICoreModify.adjustRange.selector);
        assertEq(router.autoSelector(1), ICoreModify.decreaseAndSwap.selector);
        assertEq(router.autoSelector(2), ICoreModify.compound.selector);
        assertEq(router.autoSelector(3), ICoreModify.harvest.selector);
        assertEq(router.autoSelector(4), bytes4(0));

        bytes4 sel = MockModule.ping.selector;
        vm.prank(alice);
        vm.expectRevert(_unauthorized(alice));
        router.setAutoSelector(7, sel);
        vm.prank(operator);
        vm.expectRevert(_unauthorized(operator));
        router.setAutoSelector(7, sel);

        vm.expectEmit(address(router));
        emit AutoSelectorSet(7, sel);
        vm.prank(admin);
        router.setAutoSelector(7, sel);
        assertEq(router.autoSelector(7), sel);
        // RouterStorage.Layout appends `autoSelector` at slot 11 (after `expectedNft`); bytesN sit low-order aligned
        bytes32 key = keccak256(abi.encode(uint256(7), uint256(RouterStorage.SLOT) + 11));
        assertEq(uint256(vm.load(address(router), key)), uint256(uint32(sel)));

        vm.expectEmit(address(router));
        emit AutoSelectorSet(7, bytes4(0));
        vm.prank(admin);
        router.setAutoSelector(7, bytes4(0));
        assertEq(router.autoSelector(7), bytes4(0));

        vm.startPrank(admin);
        router.lock();
        vm.expectRevert(IRouterErrors.Locked.selector);
        router.setAutoSelector(7, sel);
        vm.expectRevert(IRouterErrors.Locked.selector);
        router.setAutoSelector(0, bytes4(0));
        vm.stopPrank();
        assertEq(router.autoSelector(0), ICoreModify.adjustRange.selector);
    }

    /// An action with no selector, or whose selector has no module, reverts `UnknownSelector()` after every check.
    function test_executeAutomation_unmappedAction_reverts() public {
        _setUpAutomation();
        vm.prank(admin);
        router.setAdapter(address(nfpm), address(module));
        _setModule(ICoreModify.adjustRange.selector);

        // actions the deploy does not map, including ones past the enum
        vm.expectRevert(IRouterErrors.UnknownSelector.selector);
        _autoRaw(alice, 4, aOrder, aSig);
        vm.expectRevert(IRouterErrors.UnknownSelector.selector);
        _autoRaw(alice, 255, aOrder, aSig);

        // a mapped action whose selector has no module
        vm.expectRevert(IRouterErrors.UnknownSelector.selector);
        _auto(alice, AutoAction.AUTO_EXIT, aOrder, aSig);

        // unsetting a mapped action turns it off even though its module is registered
        _auto(alice, AutoAction.AUTO_ADJUST, aOrder, aSig);
        vm.prank(admin);
        router.setAutoSelector(uint8(AutoAction.AUTO_ADJUST), bytes4(0));
        vm.expectRevert(IRouterErrors.UnknownSelector.selector);
        _auto(alice, AutoAction.AUTO_ADJUST, aOrder, aSig);
    }

    /// A new action (or a new params struct for an old one) needs only a module and a mapping, no new router.
    function test_executeAutomation_newlyMappedAction_dispatches() public {
        _setUpAutomation();
        bytes4 sel = bytes4(keccak256("rebalanceV2((address,uint256,bytes))"));
        vm.startPrank(admin);
        router.setAdapter(address(nfpm), address(module));
        router.setModule(sel, address(module));
        router.setAutoSelector(7, sel);
        vm.stopPrank();

        bytes memory ret = _autoRaw(alice, 7, aOrder, aSig);
        (address account, bytes32 target, bytes memory data) = abi.decode(ret, (address, bytes32, bytes));
        assertEq(account, alice);
        assertEq(target, keccak256(abi.encode(address(nfpm), TOKEN_ID)));
        assertEq(data, abi.encodePacked(sel, aData));
        assertEq(_slot(8), bytes32(0));
        assertEq(_slot(9), bytes32(0));
        assertEq(_slot(10), bytes32(0));

        // an existing action can be repointed the same way
        vm.prank(admin);
        router.setAutoSelector(uint8(AutoAction.AUTO_ADJUST), sel);
        ret = _auto(alice, AutoAction.AUTO_ADJUST, aOrder, aSig);
        (,, data) = abi.decode(ret, (address, bytes32, bytes));
        assertEq(data, abi.encodePacked(sel, aData));
    }

    // ------------------------------------------------------------------ v6 order authorization

    function _readyAuto() internal {
        _setUpAutomation();
        vm.startPrank(admin);
        router.setAdapter(address(nfpm), address(module));
        router.setModule(ICoreModify.adjustRange.selector, address(module));
        router.setModule(ICoreModify.decreaseAndSwap.selector, address(module));
        router.setModule(ICoreModify.compound.selector, address(module));
        router.setModule(ICoreModify.harvest.selector, address(module));
        vm.stopPrank();
    }

    /// @dev Signs `o` as alice and runs `action` as the operator.
    function _run(OrderV6 memory o, AutoAction action) internal returns (bytes32 digest) {
        (bytes memory order, bytes memory sig) = _signV6(router, aliceKey, o);
        digest = router.hashOrder(order);
        _auto(alice, action, order, sig);
    }

    function test_auto_expiredOrder_reverts() public {
        _readyAuto();
        OrderV6 memory o = _rebalanceOrder(address(nfpm), TOKEN_ID, true);
        o.expiration = uint64(block.timestamp + 100);
        _run(o, AutoAction.AUTO_ADJUST); // exactly at expiration is still valid (warp below)
        vm.warp(o.expiration);
        _run(o, AutoAction.AUTO_ADJUST);
        vm.warp(uint256(o.expiration) + 1);
        (bytes memory order, bytes memory sig) = _signV6(router, aliceKey, o);
        vm.expectRevert(IRouterErrors.OrderExpired.selector);
        _auto(alice, AutoAction.AUTO_ADJUST, order, sig);
        // expiry is checked before the signature
        bytes memory bobSig = _sign(bobKey, order);
        vm.expectRevert(IRouterErrors.OrderExpired.selector);
        _auto(alice, AutoAction.AUTO_ADJUST, order, bobSig);
    }

    function test_auto_expirationZero_neverExpires() public {
        _readyAuto();
        OrderV6 memory o = _rebalanceOrder(address(nfpm), TOKEN_ID, true);
        assertEq(o.expiration, 0);
        vm.warp(block.timestamp + 3650 days);
        _run(o, AutoAction.AUTO_ADJUST);
    }

    function test_auto_nonceBelowMin_reverts() public {
        _readyAuto();
        vm.prank(alice);
        router.invalidateNonces(5);
        OrderV6 memory o = _rebalanceOrder(address(nfpm), TOKEN_ID, true);
        o.nonce = 4;
        (bytes memory order, bytes memory sig) = _signV6(router, aliceKey, o);
        vm.expectRevert(IRouterErrors.InvalidNonce.selector);
        _auto(alice, AutoAction.AUTO_ADJUST, order, sig);
        // nonce is checked before the signature
        bytes memory bobSig = _sign(bobKey, order);
        vm.expectRevert(IRouterErrors.InvalidNonce.selector);
        _auto(alice, AutoAction.AUTO_ADJUST, order, bobSig);
        o.nonce = 5; // equal to the minimum is valid
        _run(o, AutoAction.AUTO_ADJUST);
        o.nonce = type(uint256).max;
        _run(o, AutoAction.AUTO_ADJUST);
    }

    function test_invalidateNonces_mustIncrease() public {
        assertEq(router.minNonce(alice), 0);
        vm.startPrank(alice);
        vm.expectRevert(IRouterErrors.InvalidNonce.selector);
        router.invalidateNonces(0);
        vm.expectEmit(address(router));
        emit NoncesInvalidated(alice, 3);
        router.invalidateNonces(3);
        assertEq(router.minNonce(alice), 3);
        vm.expectRevert(IRouterErrors.InvalidNonce.selector);
        router.invalidateNonces(3);
        vm.expectRevert(IRouterErrors.InvalidNonce.selector);
        router.invalidateNonces(2);
        router.invalidateNonces(type(uint256).max);
        vm.stopPrank();
        assertEq(router.minNonce(alice), type(uint256).max);
    }

    function test_invalidateNonces_onlyOwnAccount() public {
        vm.prank(alice);
        router.invalidateNonces(9);
        assertEq(router.minNonce(alice), 9);
        assertEq(router.minNonce(bob), 0);
        vm.prank(bob);
        router.invalidateNonces(1);
        assertEq(router.minNonce(bob), 1);
        assertEq(router.minNonce(alice), 9);
    }

    function test_auto_oneShot_secondRunReverts() public {
        _readyAuto();
        OrderV6[3] memory os = [
            _rebalanceOrder(address(nfpm), TOKEN_ID, false),
            _exitOrder(address(nfpm), TOKEN_ID, address(0), true),
            _rangeOrder(address(nfpm), TOKEN_ID, true)
        ];
        AutoAction[3] memory actions = [AutoAction.AUTO_ADJUST, AutoAction.AUTO_EXIT, AutoAction.AUTO_EXIT];
        for (uint256 i; i < 3; ++i) {
            (bytes memory order, bytes memory sig) = _signV6(router, aliceKey, os[i]);
            bytes32 digest = router.hashOrder(order);
            assertFalse(router.isOrderUsed(alice, digest));
            _auto(alice, actions[i], order, sig);
            assertTrue(router.isOrderUsed(alice, digest), "marked");
            assertFalse(router.isOrderUsed(bob, digest), "scoped per account");
            vm.expectRevert(IRouterErrors.OrderUsed.selector);
            _auto(alice, actions[i], order, sig);
        }
        // a fresh order of the same kind (different nonce, so a different digest) runs
        OrderV6 memory again = _exitOrder(address(nfpm), TOKEN_ID, address(0), true);
        again.nonce = 1;
        _run(again, AutoAction.AUTO_EXIT);
    }

    function test_auto_recurringAndCompound_reusable() public {
        _readyAuto();
        OrderV6[3] memory os = [
            _rebalanceOrder(address(nfpm), TOKEN_ID, true),
            _compoundOrder(address(nfpm), TOKEN_ID),
            _harvestOrder(address(nfpm), TOKEN_ID, address(0), true)
        ];
        AutoAction[3] memory actions = [AutoAction.AUTO_ADJUST, AutoAction.AUTO_COMPOUND, AutoAction.AUTO_HARVEST];
        for (uint256 i; i < 3; ++i) {
            bytes32 digest = _run(os[i], actions[i]);
            _run(os[i], actions[i]);
            _run(os[i], actions[i]);
            assertFalse(router.isOrderUsed(alice, digest));
        }
    }

    /// A one-shot order whose flow reverts stays unused and can be retried.
    function test_oneShot_revertedRunNotMarked() public {
        _readyAuto();
        OrderV6 memory o = _exitOrder(address(nfpm), TOKEN_ID, address(0), true);
        (bytes memory order, bytes memory sig) = _signV6(router, aliceKey, o);
        bytes32 digest = router.hashOrder(order);

        address failing = address(new MockRevertingFlow());
        vm.prank(admin);
        router.setModule(ICoreModify.decreaseAndSwap.selector, failing);
        vm.expectRevert(MockRevertingFlow.FlowFailed.selector);
        _auto(alice, AutoAction.AUTO_EXIT, order, sig);
        assertFalse(router.isOrderUsed(alice, digest));

        vm.prank(admin);
        router.setModule(ICoreModify.decreaseAndSwap.selector, address(module));
        _auto(alice, AutoAction.AUTO_EXIT, order, sig);
        assertTrue(router.isOrderUsed(alice, digest));
    }

    function test_auto_noValidator_reverts() public {
        _readyAuto();
        vm.prank(admin);
        router.setOrderValidator(address(0));
        assertEq(router.orderValidator(), address(0));
        vm.expectRevert(IRouterErrors.NoOrderValidator.selector);
        _auto(alice, AutoAction.AUTO_ADJUST, aOrder, aSig);
        vm.prank(admin);
        router.setOrderValidator(address(validator));
        _auto(alice, AutoAction.AUTO_ADJUST, aOrder, aSig);
    }

    function test_auto_validatorRevertBubbles() public {
        _readyAuto();
        validator.setReject(true, 9);
        vm.expectRevert(abi.encodeWithSelector(MockOrderValidator.Rejected.selector, 9));
        _auto(alice, AutoAction.AUTO_ADJUST, aOrder, aSig);
        // a rejected one-shot run is not marked
        OrderV6 memory o = _exitOrder(address(nfpm), TOKEN_ID, address(0), true);
        (bytes memory order, bytes memory sig) = _signV6(router, aliceKey, o);
        vm.expectRevert(abi.encodeWithSelector(MockOrderValidator.Rejected.selector, 9));
        _auto(alice, AutoAction.AUTO_EXIT, order, sig);
        assertFalse(router.isOrderUsed(alice, router.hashOrder(order)));
    }

    /// The validator gets the action, the flow's params, the order and the position as the adapter reports it.
    function test_auto_validatorGetsPositionView() public {
        _readyAuto();
        Position memory p = _view();
        p.tickLower = -887270;
        p.tickUpper = 887270;
        p.liquidity = 777;
        p.key.fee = 3000;
        p.key.tickSpacing = 60;
        _setView(p, 4295128740, -42, 60);
        PositionView memory pv = PositionView(address(nfpm), TOKEN_ID, p, 4295128740, -42, 60, address(0), weth, 0);

        validator.expect(uint8(AutoAction.AUTO_ADJUST), aData, aOrder, pv);
        _auto(alice, AutoAction.AUTO_ADJUST, aOrder, aSig);

        // the expectation has teeth: any difference makes the mock refuse
        pv.tick = -41;
        validator.expect(uint8(AutoAction.AUTO_ADJUST), aData, aOrder, pv);
        vm.expectRevert(abi.encodeWithSelector(MockOrderValidator.Mismatch.selector, "view"));
        _auto(alice, AutoAction.AUTO_ADJUST, aOrder, aSig);
        pv.weth = address(0xBAD);
        validator.expect(uint8(AutoAction.AUTO_ADJUST), aData, aOrder, pv);
        vm.expectRevert(abi.encodeWithSelector(MockOrderValidator.Mismatch.selector, "view"));
        _auto(alice, AutoAction.AUTO_ADJUST, aOrder, aSig);
        pv.weth = weth;
        pv.tick = -42;
        validator.expect(uint8(AutoAction.AUTO_EXIT), aData, aOrder, pv);
        vm.expectRevert(abi.encodeWithSelector(MockOrderValidator.Mismatch.selector, "action"));
        _auto(alice, AutoAction.AUTO_ADJUST, aOrder, aSig);

        // and the adapter stubs answer only for the position and pool the view was set for
        validator.expect(uint8(AutoAction.AUTO_ADJUST), aData, aOrder, pv);
        _setViewFor(TOKEN_ID + 1, p, 4295128740, -42, 60);
        vm.expectRevert(MockModule.WrongView.selector);
        _auto(alice, AutoAction.AUTO_ADJUST, aOrder, aSig);
    }

    /// `reward` is the farm's reward token for a staked position, and stays zero for a wallet holder even when the
    /// NFPM has a farm.
    function test_auto_validatorGetsReward_onlyWhenStaked() public {
        _readyAuto();
        MockFarm farm = new MockFarm(bob);
        vm.prank(admin);
        router.setFarm(address(nfpm), address(farm));
        Position memory p = _view();
        _setView(p, 4295128740, -42, 60);
        PositionView memory pv = PositionView(address(nfpm), TOKEN_ID, p, 4295128740, -42, 60, address(0), weth, 0);

        // wallet holder: no reward even though a farm is registered
        validator.expect(uint8(AutoAction.AUTO_ADJUST), aData, aOrder, pv);
        _auto(alice, AutoAction.AUTO_ADJUST, aOrder, aSig);

        // staker: the farm's reward token
        bytes memory bobSig = _sign(bobKey, aOrder);
        pv.reward = farm.rewardToken();
        validator.expect(uint8(AutoAction.AUTO_ADJUST), aData, aOrder, pv);
        _auto(bob, AutoAction.AUTO_ADJUST, aOrder, bobSig);
        // teeth: a view with no reward no longer matches what the router passes for a staker
        // (a fresh order, since the first one is spent)
        pv.reward = address(0);
        validator.expect(uint8(AutoAction.AUTO_ADJUST), aData, aOrder, pv);
        vm.expectRevert(abi.encodeWithSelector(MockOrderValidator.Mismatch.selector, "view"));
        _auto(bob, AutoAction.AUTO_ADJUST, aOrder, bobSig);
    }

    function test_setOrderValidator_lockedAndCodeChecks() public {
        address v2 = address(new MockOrderValidator());
        vm.prank(alice);
        vm.expectRevert(_unauthorized(alice));
        router.setOrderValidator(v2);

        vm.startPrank(admin);
        vm.expectRevert(IRouterErrors.InvalidTarget.selector);
        router.setOrderValidator(makeAddr("routerNoCode"));
        vm.expectEmit(address(router));
        emit OrderValidatorSet(v2);
        router.setOrderValidator(v2);
        assertEq(router.orderValidator(), v2);
        router.setOrderValidator(address(0));
        assertEq(router.orderValidator(), address(0));
        router.setOrderValidator(address(validator));
        router.lock();
        vm.expectRevert(IRouterErrors.Locked.selector);
        router.setOrderValidator(v2);
        vm.expectRevert(IRouterErrors.Locked.selector);
        router.setOrderValidator(address(0));
        vm.stopPrank();
        assertEq(router.orderValidator(), address(validator));
    }

    function test_auto_emitsOrderExecuted() public {
        _readyAuto();
        bytes32 digest = router.hashOrder(aOrder);
        vm.expectEmit(address(router));
        emit OrderExecuted(alice, digest, address(nfpm), TOKEN_ID, uint8(AutoAction.AUTO_ADJUST));
        _auto(alice, AutoAction.AUTO_ADJUST, aOrder, aSig);
    }

    function test_reentrancy_blocked() public {
        _setUpAutomation();
        MockReentrantModule re = new MockReentrantModule();
        vm.startPrank(admin);
        router.setModule(MockReentrantModule.reenter.selector, address(re));
        router.setModule(ICoreModify.adjustRange.selector, address(re));
        router.setModule(MockModule.ping.selector, address(module));
        router.setAdapter(address(nfpm), address(module));
        vm.stopPrank();
        // the router holds the operator role so an inner executeAutomation passes `restricted` and meets the guard
        vm.prank(admin);
        manager.grantRole(RouterAccess.V3_ROUTER_OPERATOR, address(router), 0);

        bytes memory pingCall = abi.encodeCall(V3UtilsRouter.execute, (abi.encodeCall(MockModule.ping, ())));
        bytes memory autoCall = abi.encodeCall(
            V3UtilsRouter.executeAutomation,
            (alice, address(nfpm), TOKEN_ID, uint8(AutoAction.AUTO_EXIT), aData, aOrder, aSig)
        );

        // positive control: the module's call-back path works for a non-guarded function
        router.execute(abi.encodeCall(MockReentrantModule.reenter, (abi.encodeCall(V3UtilsRouter.feeTaker, ()))));

        // execute -> execute, execute -> executeAutomation
        vm.expectRevert("ReentrancyGuard: reentrant call");
        router.execute(abi.encodeCall(MockReentrantModule.reenter, (pingCall)));
        vm.expectRevert("ReentrancyGuard: reentrant call");
        router.execute(abi.encodeCall(MockReentrantModule.reenter, (autoCall)));

        // executeAutomation -> execute, executeAutomation -> executeAutomation
        vm.prank(operator);
        vm.expectRevert("ReentrancyGuard: reentrant call");
        router.executeAutomation(
            alice, address(nfpm), TOKEN_ID, uint8(AutoAction.AUTO_ADJUST), abi.encode(pingCall), aOrder, aSig
        );
        vm.prank(operator);
        vm.expectRevert("ReentrancyGuard: reentrant call");
        router.executeAutomation(
            alice, address(nfpm), TOKEN_ID, uint8(AutoAction.AUTO_ADJUST), abi.encode(autoCall), aOrder, aSig
        );
    }

    // ------------------------------------------------------------------ lineage and supersede

    uint256 constant R = 10;

    /// @dev Runs `action` as the operator on `id` for `account` under `o` (signed by `key`); the flow reports `mint`.
    /// @dev Set before `_runOn` to make its `executeAutomation` call expect this revert.
    bytes4 internal nextRevert;

    function _runOn(address account, uint256 key, uint256 id, OrderV6 memory o, AutoAction action, uint256 mint)
        internal
    {
        _setViewFor(id, _view(), 79228162514264337593543950336, 7, 10);
        router.execute(abi.encodeCall(MockModule.setMint, (mint)));
        (bytes memory order, bytes memory sig) = _signV6(router, key, o);
        vm.prank(operator);
        if (nextRevert != 0) {
            vm.expectRevert(nextRevert);
            nextRevert = 0;
        }
        router.executeAutomation(account, address(nfpm), id, uint8(action), aData, order, sig);
    }

    function _rebal(uint256 id) internal view returns (OrderV6 memory) {
        return _rebalanceOrder(address(nfpm), id, true);
    }

    function _lin(address account, uint256 id) internal view returns (uint256 root, uint32 seq) {
        return router.lineage(account, address(nfpm), id);
    }

    function test_lineage_threeGenerations() public {
        _readyAuto();
        for (uint256 i = R; i <= R + 3; ++i) {
            nfpm.setOwner(i, alice);
        }
        OrderV6 memory o = _rebal(R);
        for (uint256 i; i < 3; ++i) {
            _runOn(alice, aliceKey, R + i, o, AutoAction.AUTO_ADJUST, R + i + 1);
            (uint256 root, uint32 seq) = _lin(alice, R + i + 1);
            assertEq(root, R);
            assertEq(seq, i + 1);
        }
        _runOn(alice, aliceKey, R + 3, o, AutoAction.AUTO_ADJUST, 0); // runs on the last generation too
        (uint256 r0, uint32 s0) = _lin(alice, R);
        assertEq(r0, R);
        assertEq(s0, 0);
    }

    function test_lineage_orderOnChildNotValidForParent() public {
        _readyAuto();
        nfpm.setOwner(R, alice);
        nfpm.setOwner(R + 1, alice);
        _runOn(alice, aliceKey, R, _rebal(R), AutoAction.AUTO_ADJUST, R + 1);
        nextRevert = IRouterErrors.NotInLineage.selector;
        _runOn(alice, aliceKey, R, _rebal(R + 1), AutoAction.AUTO_ADJUST, 0);
    }

    function test_lineage_siblingRootRefused() public {
        _readyAuto();
        nfpm.setOwner(R, alice);
        nfpm.setOwner(R + 100, alice);
        nextRevert = IRouterErrors.NotInLineage.selector;
        _runOn(alice, aliceKey, R, _rebal(R + 100), AutoAction.AUTO_ADJUST, 0);
        // a child of one root is not in the other's lineage either
        nfpm.setOwner(R + 1, alice);
        _runOn(alice, aliceKey, R, _rebal(R), AutoAction.AUTO_ADJUST, R + 1);
        nextRevert = IRouterErrors.NotInLineage.selector;
        _runOn(alice, aliceKey, R + 1, _rebal(R + 100), AutoAction.AUTO_ADJUST, 0);
    }

    function test_lineage_transferBreaksAndRevives() public {
        _readyAuto();
        nfpm.setOwner(R, alice);
        nfpm.setOwner(R + 1, alice);
        _runOn(alice, aliceKey, R, _rebal(R), AutoAction.AUTO_ADJUST, R + 1);

        nfpm.setOwner(R + 1, bob); // A -> B
        // B holds it, but its lineage is A's: B's order on the root does not reach it
        nextRevert = IRouterErrors.NotInLineage.selector;
        _runOn(bob, bobKey, R + 1, _rebal(R), AutoAction.AUTO_ADJUST, 0);
        // A's order is refused by the holder check
        nextRevert = IRouterErrors.NotPositionHolder.selector;
        _runOn(alice, aliceKey, R + 1, _rebal(R), AutoAction.AUTO_ADJUST, 0);
        // B's own order on the position runs (B's lineage for it is itself)
        _runOn(bob, bobKey, R + 1, _rebal(R + 1), AutoAction.AUTO_ADJUST, 0);

        nfpm.setOwner(R + 1, alice); // back to A: the chain revives
        _runOn(alice, aliceKey, R + 1, _rebal(R), AutoAction.AUTO_ADJUST, 0);
    }

    function test_supersede_newerOnChildKillsRootOrder() public {
        _readyAuto();
        nfpm.setOwner(R, alice);
        nfpm.setOwner(R + 1, alice);
        OrderV6 memory old = _rebal(R);
        _runOn(alice, aliceKey, R, old, AutoAction.AUTO_ADJUST, R + 1);
        _runOn(alice, aliceKey, R + 1, old, AutoAction.AUTO_ADJUST, 0); // still fine: nothing newer yet
        vm.warp(block.timestamp + 1);
        _runOn(alice, aliceKey, R + 1, _rebal(R + 1), AutoAction.AUTO_ADJUST, 0);
        nextRevert = IRouterErrors.OrderSuperseded.selector;
        _runOn(alice, aliceKey, R + 1, old, AutoAction.AUTO_ADJUST, 0);
    }

    function test_supersede_isPerOrderType() public {
        _readyAuto();
        nfpm.setOwner(R, alice);
        nfpm.setOwner(R + 1, alice);
        OrderV6 memory comp = _compoundOrder(address(nfpm), R);
        _runOn(alice, aliceKey, R, _rebal(R), AutoAction.AUTO_ADJUST, R + 1);
        vm.warp(block.timestamp + 1);
        _runOn(alice, aliceKey, R + 1, _rebal(R + 1), AutoAction.AUTO_ADJUST, 0);
        // the re-signed rebalance does not stop the root compound order
        _runOn(alice, aliceKey, R + 1, comp, AutoAction.AUTO_COMPOUND, 0);
    }

    function test_supersede_laterSignatureSamePosition() public {
        _readyAuto();
        nfpm.setOwner(R, alice);
        OrderV6 memory first = _rebal(R);
        vm.warp(block.timestamp + 10);
        OrderV6 memory second = _rebal(R);
        _runOn(alice, aliceKey, R, second, AutoAction.AUTO_ADJUST, 0);
        nextRevert = IRouterErrors.OrderSuperseded.selector;
        _runOn(alice, aliceKey, R, first, AutoAction.AUTO_ADJUST, 0);
        _runOn(alice, aliceKey, R, second, AutoAction.AUTO_ADJUST, 0); // the newest keeps running
    }

    function test_lineage_writtenForOneOffRebalance() public {
        _readyAuto();
        nfpm.setOwner(R, alice);
        nfpm.setOwner(R + 1, alice);
        _runOn(alice, aliceKey, R, _rebalanceOrder(address(nfpm), R, false), AutoAction.AUTO_ADJUST, R + 1);
        (uint256 root, uint32 seq) = _lin(alice, R + 1);
        assertEq(root, R);
        assertEq(seq, 1);
    }

    function test_lineage_onlyAdjustWrites() public {
        _readyAuto();
        nfpm.setOwner(R, alice);
        // a compound that (oddly) reports a mint writes no link
        _runOn(alice, aliceKey, R, _compoundOrder(address(nfpm), R), AutoAction.AUTO_COMPOUND, R + 1);
        (uint256 root, uint32 seq) = _lin(alice, R + 1);
        assertEq(root, R + 1);
        assertEq(seq, 0);
        assertEq(_slot(12), bytes32(0), "mint record cleared");
    }

    function test_positionLinked_emitted() public {
        _readyAuto();
        nfpm.setOwner(R, alice);
        nfpm.setOwner(R + 1, alice);
        nfpm.setOwner(R + 2, alice);
        _runOn(alice, aliceKey, R, _rebal(R), AutoAction.AUTO_ADJUST, R + 1);
        _setViewFor(R + 1, _view(), 79228162514264337593543950336, 7, 10);
        router.execute(abi.encodeCall(MockModule.setMint, (R + 2)));
        (bytes memory order, bytes memory sig) = _signV6(router, aliceKey, _rebal(R));
        vm.expectEmit(address(router));
        emit PositionLinked(alice, address(nfpm), R + 1, R + 2, R, 2);
        vm.prank(operator);
        router.executeAutomation(alice, address(nfpm), R + 1, uint8(AutoAction.AUTO_ADJUST), aData, order, sig);
    }

    function test_lineage_tokenIdTooLarge() public {
        _readyAuto();
        uint256 big = uint256(type(uint224).max) + 1;
        nfpm.setOwner(big, alice);
        nfpm.setOwner(R, alice);
        nextRevert = IRouterErrors.TokenIdTooLarge.selector;
        _runOn(alice, aliceKey, big, _rebal(big), AutoAction.AUTO_ADJUST, R);
        // the largest root is fine
        uint256 max = type(uint224).max;
        nfpm.setOwner(max, alice);
        _runOn(alice, aliceKey, max, _rebal(max), AutoAction.AUTO_ADJUST, R);
        (uint256 root, uint32 seq) = _lin(alice, R);
        assertEq(root, max);
        assertEq(seq, 1);
    }

    function test_userAdjustRange_writesNoLineage() public {
        _readyAuto();
        router.execute(abi.encodeCall(MockModule.setMint, (R + 1)));
        router.execute(abi.encodePacked(ICoreModify.adjustRange.selector)); // the stand-in reports a mint
        assertEq(_slot(12), bytes32(0), "mintedTokenId cleared");
        (uint256 root, uint32 seq) = _lin(address(this), R + 1);
        assertEq(root, R + 1);
        assertEq(seq, 0);
    }

    /// @dev The recorded reference price of `(nfpm, id)`: RouterStorage slot offset 17 is `refSqrtPriceX96`.
    function _refRecord(uint256 id) internal view returns (uint256) {
        bytes32 key = keccak256(abi.encode(address(nfpm), id));
        return uint256(vm.load(address(router), keccak256(abi.encode(key, uint256(RouterStorage.SLOT) + 17))));
    }

    function _recordedCount() internal returns (uint256 n) {
        bytes32 topic = keccak256("ReferencePriceRecorded(address,uint256,uint160)");
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(router) && logs[i].topics[0] == topic) ++n;
        }
    }

    function test_userAdjustRange_recordsNoReference() public {
        _readyAuto();
        router.execute(abi.encodeCall(MockModule.setMint, (R + 1)));
        vm.recordLogs();
        router.execute(abi.encodePacked(ICoreModify.adjustRange.selector)); // user-initiated: not under executeAutomation
        assertEq(_recordedCount(), 0, "no ReferencePriceRecorded");
        assertEq(_refRecord(R + 1), 0, "no record written");
    }

    /// @dev Positive control for the test above: the same mint under an automated recurring rebalance records.
    function test_recurringAutoAdjust_recordsReference() public {
        _readyAuto();
        nfpm.setOwner(R, alice);
        vm.recordLogs();
        _runOn(alice, aliceKey, R, _rebal(R), AutoAction.AUTO_ADJUST, R + 1);
        assertEq(_recordedCount(), 1, "one ReferencePriceRecorded");
        assertEq(_refRecord(R + 1), 79228162514264337593543950336, "record written");
    }

    // ------------------------------------------------------------------ price enforcement

    function _recurring(uint64 timeBuffer) internal view returns (OrderV6 memory o) {
        o = _rebalanceOrder(address(nfpm), TOKEN_ID, true);
        o.config.rebalanceConfig.rebalanceCondition.timeBuffer = timeBuffer;
    }

    function _setReady(bool ready) internal {
        router.execute(abi.encodeCall(MockModule.setReady, (ready)));
    }

    function _earnedLengths() internal returns (uint256 n, uint256 m) {
        (n, m) = abi.decode(router.execute(abi.encodeCall(MockModule.earnedLengths, ())), (uint256, uint256));
    }

    function test_auto_warming_returnsWithoutFlow() public {
        _readyAuto();
        _setReady(false);
        OrderV6 memory o = _rebalanceOrder(address(nfpm), TOKEN_ID, false);
        (bytes memory order, bytes memory sig) = _signV6(router, aliceKey, o);
        bytes32 digest = router.hashOrder(order);
        vm.expectEmit(address(router));
        emit TwapWarming(alice, digest, address(0xBEEF));
        bytes memory ret = _auto(alice, AutoAction.AUTO_ADJUST, order, sig);
        assertEq(ret.length, 0, "no flow result");
    }

    function test_auto_warming_emitsPerPool() public {
        _readyAuto();
        _setReady(false);
        OrderV6 memory o = _withPriceRef(
            _rebalanceOrder(address(nfpm), TOKEN_ID, true), address(0xA1), address(nfpm), address(0xC3), 500, 10
        );
        (bytes memory order, bytes memory sig) = _signV6(router, aliceKey, o);
        bytes32 digest = router.hashOrder(order);
        vm.expectEmit(address(router));
        emit TwapWarming(alice, digest, address(0xBEEF));
        vm.expectEmit(address(router));
        emit TwapWarming(alice, digest, address(0xBEEF));
        _auto(alice, AutoAction.AUTO_ADJUST, order, sig);
    }

    function test_auto_warming_writesNothing() public {
        _readyAuto();
        vm.warp(block.timestamp + 100);
        nfpm.setOwner(R, alice);
        nfpm.setOwner(R + 1, alice);
        OrderV6 memory o = _recurring(600);
        o.tokenId = R;
        // an older order of the same type: it runs after the warming call only if that call wrote no supersede record
        OrderV6 memory older = _recurring(600);
        older.tokenId = R;
        older.signatureTime = o.signatureTime - 10;
        _setViewFor(R, _view(), 79228162514264337593543950336, 7, 10);
        router.execute(abi.encodeCall(MockModule.setMint, (R + 1)));
        (bytes memory order, bytes memory sig) = _signV6(router, aliceKey, o);
        (bytes memory olderOrder, bytes memory olderSig) = _signV6(router, aliceKey, older);
        bytes32 digest = router.hashOrder(order);
        _setReady(false);
        vm.prank(operator);
        router.executeAutomation(alice, address(nfpm), R, uint8(AutoAction.AUTO_ADJUST), aData, order, sig);
        assertFalse(router.isOrderUsed(alice, digest));
        assertEq(router.lastRunAt(alice, address(nfpm), R), 0, "lastRunAt");
        (uint256 root, uint32 seq) = _lin(alice, R + 1);
        assertEq(root, R + 1, "no link");
        assertEq(seq, 0);
        // the supersede record is unset: the OLDER order is not rejected as superseded once ready
        _setReady(true);
        vm.prank(operator);
        router.executeAutomation(alice, address(nfpm), R, uint8(AutoAction.AUTO_ADJUST), aData, olderOrder, olderSig);
        assertGt(router.lastRunAt(alice, address(nfpm), R), 0);
        (root, seq) = _lin(alice, R + 1);
        assertEq(seq, 1, "linked after the real run");
    }

    function test_auto_warming_oneShotStaysUnused() public {
        _readyAuto();
        _setReady(false);
        OrderV6 memory o = _exitOrder(address(nfpm), TOKEN_ID, address(0), true);
        (bytes memory order, bytes memory sig) = _signV6(router, aliceKey, o);
        bytes32 digest = router.hashOrder(order);
        _auto(alice, AutoAction.AUTO_EXIT, order, sig);
        assertFalse(router.isOrderUsed(alice, digest));
        _setReady(true);
        _auto(alice, AutoAction.AUTO_EXIT, order, sig);
        assertTrue(router.isOrderUsed(alice, digest));
    }

    function test_auto_noPriceGuard_reverts() public {
        _readyAuto();
        vm.prank(admin);
        router.setPriceGuard(address(0));
        vm.expectRevert(IRouterErrors.NoPriceGuard.selector);
        _auto(alice, AutoAction.AUTO_ADJUST, aOrder, aSig);
    }

    function test_auto_guardRevertBubbles() public {
        _readyAuto();
        bytes memory err = abi.encodeWithSelector(IPriceGuard.PriceDeviation.selector, address(0x77));
        guard.setSnapshotRevert(err);
        vm.expectRevert(err);
        _auto(alice, AutoAction.AUTO_ADJUST, aOrder, aSig);
        guard.setSnapshotRevert("");
        bytes memory err2 = abi.encodeWithSelector(IPriceGuard.ValueLoss.selector, 10, 5);
        guard.setCheckRevert(err2);
        vm.expectRevert(err2);
        _auto(alice, AutoAction.AUTO_ADJUST, aOrder, aSig);
        // and a reverted run leaves nothing behind
        assertEq(router.lastRunAt(alice, address(nfpm), TOKEN_ID), 0);
        guard.setCheckRevert("");
        _auto(alice, AutoAction.AUTO_ADJUST, aOrder, aSig);
    }

    function test_auto_spacing_tooSoonReverts() public {
        _readyAuto();
        OrderV6 memory o = _recurring(600);
        uint256 t0 = block.timestamp;
        _run(o, AutoAction.AUTO_ADJUST);
        assertEq(router.lastRunAt(alice, address(nfpm), TOKEN_ID), t0);
        vm.warp(t0 + 599);
        (bytes memory order, bytes memory sig) = _signV6(router, aliceKey, o);
        vm.expectRevert(IRouterErrors.TooSoon.selector);
        _auto(alice, AutoAction.AUTO_ADJUST, order, sig);
        vm.warp(t0 + 600);
        _auto(alice, AutoAction.AUTO_ADJUST, order, sig);
        assertEq(router.lastRunAt(alice, address(nfpm), TOKEN_ID), t0 + 600);
    }

    function test_auto_spacing_clampedAt12h() public {
        _readyAuto();
        OrderV6 memory o = _recurring(100 days);
        uint256 t0 = block.timestamp;
        _run(o, AutoAction.AUTO_ADJUST);
        vm.warp(t0 + 12 hours - 1);
        (bytes memory order, bytes memory sig) = _signV6(router, aliceKey, o);
        vm.expectRevert(IRouterErrors.TooSoon.selector);
        _auto(alice, AutoAction.AUTO_ADJUST, order, sig);
        vm.warp(t0 + 12 hours);
        _auto(alice, AutoAction.AUTO_ADJUST, order, sig);
    }

    function test_auto_spacing_zeroBuffer_unspaced() public {
        _readyAuto();
        OrderV6 memory o = _recurring(0);
        _run(o, AutoAction.AUTO_ADJUST);
        _run(o, AutoAction.AUTO_ADJUST);
        assertEq(router.lastRunAt(alice, address(nfpm), TOKEN_ID), block.timestamp);
    }

    function test_auto_spacing_sharedByMintedChild() public {
        _readyAuto();
        nfpm.setOwner(R, alice);
        nfpm.setOwner(R + 1, alice);
        OrderV6 memory o = _recurring(600);
        o.tokenId = R;
        _runOn(alice, aliceKey, R, o, AutoAction.AUTO_ADJUST, R + 1);
        nextRevert = IRouterErrors.TooSoon.selector;
        _runOn(alice, aliceKey, R + 1, o, AutoAction.AUTO_ADJUST, 0);
        vm.warp(block.timestamp + 600);
        _runOn(alice, aliceKey, R + 1, o, AutoAction.AUTO_ADJUST, 0);
        assertEq(router.lastRunAt(alice, address(nfpm), R), block.timestamp);
    }

    function test_auto_spacing_onlyRecurringRebalance() public {
        _readyAuto();
        OrderV6 memory c = _compoundOrder(address(nfpm), TOKEN_ID);
        _run(c, AutoAction.AUTO_COMPOUND);
        _run(c, AutoAction.AUTO_COMPOUND);
        OrderV6 memory h = _harvestOrder(address(nfpm), TOKEN_ID, address(0), true);
        _run(h, AutoAction.AUTO_HARVEST);
        _run(h, AutoAction.AUTO_HARVEST);
        // a one-shot rebalance's timeBuffer is its trigger delay, not a spacing
        OrderV6 memory one = _rebalanceOrder(address(nfpm), TOKEN_ID, false);
        one.config.rebalanceConfig.rebalanceCondition.timeBuffer = 600;
        _run(one, AutoAction.AUTO_ADJUST);
        assertEq(router.lastRunAt(alice, address(nfpm), TOKEN_ID), 0, "only recurring rebalances record");
    }

    function test_auto_earningsPassedAndCleared() public {
        _readyAuto();
        address[] memory tokens = new address[](2);
        tokens[0] = address(0xA1);
        tokens[1] = address(0xB2);
        uint256[] memory amounts = new uint256[](2);
        amounts[0] = 11;
        amounts[1] = 22;
        router.execute(abi.encodeCall(MockModule.setEarn, (tokens[0], 11, tokens[1], 22)));
        guard.expectCheck(R, tokens, amounts);
        router.execute(abi.encodeCall(MockModule.setMint, (R)));
        _auto(alice, AutoAction.AUTO_ADJUST, aOrder, aSig); // reverts Mismatch unless check saw them and the mint
        (uint256 n, uint256 m) = _earnedLengths();
        assertEq(n, 0);
        assertEq(m, 0);
    }

    function test_auto_feesPassedAndCleared() public {
        _readyAuto();
        address[] memory none = new address[](0);
        uint256[] memory zero = new uint256[](0);
        address[] memory ft = new address[](1);
        ft[0] = address(0xF1);
        uint256[] memory fa = new uint256[](1);
        fa[0] = 33;
        router.execute(abi.encodeCall(MockModule.setFee, (ft[0], 33)));
        guard.expectCheck(0, none, zero);
        guard.expectFees(ft, fa);
        _auto(alice, AutoAction.AUTO_ADJUST, aOrder, aSig); // reverts Mismatch unless check saw the fee report
        (uint256 n, uint256 m) = _earnedLengths(); // counts earned + fee lists
        assertEq(n, 0);
        assertEq(m, 0);
    }

    function test_auto_zeroEarningsNotRecorded() public {
        _readyAuto();
        address[] memory none = new address[](0);
        uint256[] memory zero = new uint256[](0);
        router.execute(abi.encodeCall(MockModule.setEarn, (address(0xA1), 0, address(0xB2), 0)));
        guard.expectCheck(0, none, zero);
        _auto(alice, AutoAction.AUTO_ADJUST, aOrder, aSig);
    }

    function test_execute_reportsNothing() public {
        _readyAuto();
        router.execute(abi.encodeCall(MockModule.earn, (address(0xA1), 5)));
        (uint256 n, uint256 m) = _earnedLengths();
        assertEq(n, 0);
        assertEq(m, 0);
    }

    function test_setPriceGuard_lockedAndCodeChecks() public {
        address g2 = address(new MockPriceGuard());
        vm.prank(alice);
        vm.expectRevert(_unauthorized(alice));
        router.setPriceGuard(g2);

        vm.startPrank(admin);
        vm.expectRevert(IRouterErrors.InvalidTarget.selector);
        router.setPriceGuard(makeAddr("routerNoCodeGuard"));
        vm.expectEmit(address(router));
        emit PriceGuardSet(g2);
        router.setPriceGuard(g2);
        assertEq(router.priceGuard(), g2);
        router.setPriceGuard(address(0));
        assertEq(router.priceGuard(), address(0));
        router.setPriceGuard(address(guard));
        router.lock();
        vm.expectRevert(IRouterErrors.Locked.selector);
        router.setPriceGuard(g2);
        vm.stopPrank();
        assertEq(router.priceGuard(), address(guard));
    }

    function test_auto_emitsValueChecked() public {
        _readyAuto();
        guard.setValues(777, 770);
        bytes32 digest = router.hashOrder(aOrder);
        vm.expectEmit(address(router));
        emit ValueChecked(alice, digest, 777, 770);
        _auto(alice, AutoAction.AUTO_ADJUST, aOrder, aSig);
    }

    function test_auto_priceRefUnsupportedNfpm_reverts() public {
        _readyAuto();
        OrderV6 memory o = _withPriceRef(
            _rebalanceOrder(address(nfpm), TOKEN_ID, true), address(0xA1), address(0xDEAD), address(0xC3), 500, 10
        );
        (bytes memory order, bytes memory sig) = _signV6(router, aliceKey, o);
        vm.expectRevert(IRouterErrors.UnsupportedNfpm.selector);
        _auto(alice, AutoAction.AUTO_ADJUST, order, sig);
    }

    // ---- access

    function _callAuto(address who) internal returns (bool ok, bytes memory ret) {
        vm.prank(who);
        (ok, ret) = address(router).call(
            abi.encodeCall(
                V3UtilsRouter.executeAutomation,
                (alice, address(nfpm), TOKEN_ID, uint8(AutoAction.AUTO_ADJUST), aData, aOrder, aSig)
            )
        );
    }

    /// @dev Past `restricted` the unregistered NFPM stops the run at UnsupportedNfpm (before any order check).
    function _assertPassesAccess(address who) internal {
        (bool ok, bytes memory ret) = _callAuto(who);
        assertFalse(ok);
        assertEq(bytes4(ret), IRouterErrors.UnsupportedNfpm.selector);
    }

    function _assertRefused(address who) internal {
        (bool ok, bytes memory ret) = _callAuto(who);
        assertFalse(ok);
        assertEq(ret, _unauthorized(who));
    }

    function test_initialize_authorityMustHaveCode() public {
        V3UtilsRouter r = _deploy();
        address eoa = makeAddr("routerEoaAuthority");
        vm.startPrank(deployer, deployer);
        vm.expectRevert(abi.encodeWithSelector(IAccessManaged.AccessManagedInvalidAuthority.selector, address(0)));
        r.initialize(address(0), swapRouter, feeTaker, weth, 0);
        vm.expectRevert(abi.encodeWithSelector(IAccessManaged.AccessManagedInvalidAuthority.selector, eoa));
        r.initialize(eoa, swapRouter, feeTaker, weth, 0);
        vm.stopPrank();
    }

    function test_access_beforeBatch_operatorRefused() public {
        V3UtilsRouter r = _deploy();
        IAccessManager m = ManagerSetup.deploy(admin);
        vm.prank(deployer, deployer);
        r.initialize(address(m), swapRouter, feeTaker, weth, 0);
        _setUpAutomation();

        vm.prank(operator);
        vm.expectRevert(_unauthorized(operator));
        r.executeAutomation(alice, address(nfpm), TOKEN_ID, 0, aData, aOrder, aSig);

        // admin (role 0) is not refused by access control: it fails later, at the unregistered NFPM
        vm.prank(admin);
        vm.expectRevert(IRouterErrors.UnsupportedNfpm.selector);
        r.executeAutomation(alice, address(nfpm), TOKEN_ID, 0, aData, aOrder, aSig);
    }

    function test_access_operatorRotation() public {
        _setUpAutomation();
        address newOp = makeAddr("routerNewOperator");
        vm.prank(admin);
        manager.grantRole(RouterAccess.V3_ROUTER_OPERATOR, newOp, 0);
        _assertPassesAccess(operator);
        _assertPassesAccess(newOp);

        vm.prank(admin);
        manager.revokeRole(RouterAccess.V3_ROUTER_OPERATOR, operator);
        _assertRefused(operator);
        _assertPassesAccess(newOp);
    }

    function test_access_adminFunctions_unmappedAdminOnly() public {
        bytes[13] memory calls = [
            abi.encodeCall(V3UtilsRouter.setModule, (MockModule.ping.selector, address(module))),
            abi.encodeCall(V3UtilsRouter.setAdapter, (address(nfpm), address(module))),
            abi.encodeCall(V3UtilsRouter.setFarm, (address(nfpm), address(module))),
            abi.encodeCall(V3UtilsRouter.setAutoSelector, (7, MockModule.ping.selector)),
            abi.encodeCall(V3UtilsRouter.setOrderValidator, (address(validator))),
            abi.encodeCall(V3UtilsRouter.setPriceGuard, (address(guard))),
            abi.encodeCall(V3UtilsRouter.setSwapRouter, (address(0))),
            abi.encodeCall(V3UtilsRouter.setNativeConfig, (weth, 0)),
            abi.encodeCall(V3UtilsRouter.setFeeTaker, (feeTaker)),
            abi.encodeCall(V3UtilsRouter.setMaxFeeX64, (FeeType.GAS_FEE, GAS_CAP)),
            abi.encodeCall(V3UtilsRouter.lock, ()),
            abi.encodeCall(V3UtilsRouter.pause, ()),
            abi.encodeCall(V3UtilsRouter.unpause, ())
        ];
        for (uint256 i; i < calls.length; i++) {
            vm.prank(operator);
            (bool ok, bytes memory ret) = address(router).call(calls[i]);
            assertFalse(ok);
            assertEq(ret, _unauthorized(operator));
            vm.prank(withdrawer);
            (ok, ret) = address(router).call(calls[i]);
            assertFalse(ok);
            assertEq(ret, _unauthorized(withdrawer));
        }
        // admin direct (not lock: it would freeze the rest)
        for (uint256 i; i < calls.length; i++) {
            if (i == 10) continue;
            vm.prank(admin);
            (bool ok,) = address(router).call(calls[i]);
            assertTrue(ok);
        }
        // and through the manager
        vm.startPrank(admin);
        manager.execute(address(router), abi.encodeCall(V3UtilsRouter.pause, ()));
        assertTrue(router.paused());
        manager.execute(address(router), abi.encodeCall(V3UtilsRouter.unpause, ()));
        assertFalse(router.paused());
        address ft = makeAddr("routerNewFeeTaker");
        manager.execute(address(router), abi.encodeCall(V3UtilsRouter.setFeeTaker, (ft)));
        assertEq(router.feeTaker(), ft);
        vm.stopPrank();
        // lock last: it freezes the registries, so it is the end of the admin loop
        vm.prank(admin);
        router.lock();
        assertTrue(router.locked());
    }

    function test_access_targetClosed_freezesPrivilegedOnly() public {
        _setModule(MockModule.ping.selector);
        _setUpAutomation();
        vm.prank(admin);
        manager.setTargetClosed(address(router), true);

        vm.prank(admin);
        vm.expectRevert(_unauthorized(admin));
        router.pause();
        _assertRefused(operator);

        vm.prank(alice);
        router.execute(abi.encodeCall(MockModule.ping, ()));
    }

    function test_access_delayedOperator_scheduleThenExecute() public {
        _setUpAutomation();
        address slow = makeAddr("routerSlowOperator");
        vm.prank(admin);
        manager.grantRole(RouterAccess.V3_ROUTER_OPERATOR, slow, 1 hours);

        bytes memory data = abi.encodeCall(
            V3UtilsRouter.executeAutomation,
            (alice, address(nfpm), TOKEN_ID, uint8(AutoAction.AUTO_ADJUST), aData, aOrder, aSig)
        );
        bytes32 opId = manager.hashOperation(slow, address(router), data);
        vm.prank(slow);
        vm.expectRevert(abi.encodeWithSelector(IAccessManager.AccessManagerNotScheduled.selector, opId));
        router.executeAutomation(alice, address(nfpm), TOKEN_ID, uint8(AutoAction.AUTO_ADJUST), aData, aOrder, aSig);

        vm.prank(slow);
        manager.schedule(address(router), data, 0);
        vm.warp(block.timestamp + 1 hours);
        // same revert the immediate-operator path gives for this order, not an access error
        _assertPassesAccess(slow);
    }

    function test_setAuthority_onlyManager() public {
        IAccessManager m2 = ManagerSetup.deploy(admin);
        vm.prank(admin);
        vm.expectRevert(_unauthorized(admin));
        router.setAuthority(address(m2));

        vm.prank(admin);
        manager.updateAuthority(address(router), address(m2));
        assertEq(router.authority(), address(m2));

        // lock() does not freeze the authority: the (new) manager can still replace itself on the router
        IAccessManager m3 = ManagerSetup.deploy(admin);
        vm.prank(admin);
        router.lock();
        assertTrue(router.locked());
        vm.prank(admin);
        m2.updateAuthority(address(router), address(m3));
        assertEq(router.authority(), address(m3));
    }
}
