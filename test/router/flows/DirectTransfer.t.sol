// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.0;

import "@openzeppelin/contracts/token/ERC721/IERC721.sol";
import {V3UtilsRouter} from "../../../src/router/V3UtilsRouter.sol";
import {RouterStorage} from "../../../src/router/RouterStorage.sol";
import {CoreModify} from "../../../src/router/modules/CoreModify.sol";
import {ICoreMint} from "../../../src/router/interfaces/ICoreMint.sol";
import {ICoreModify} from "../../../src/router/interfaces/ICoreModify.sol";
import {IRouterErrors} from "../../../src/router/IRouterErrors.sol";
import {
    MintParams,
    IncreaseParams,
    DecreaseParams,
    InputTokenParams,
    SwapParams,
    SwapAndMintParams,
    DecreaseAndSwapParams,
    AdjustRangeParams,
    CompoundParams,
    HarvestParams
} from "../../../src/router/RouterTypes.sol";
import {MockSwapRouter} from "../mocks/MockSwapRouter.sol";
import {UniV3FlowBase} from "./UniV3FlowBase.sol";

/// @notice Flows run by sending the NFT to the router with the flow as `data`, with no approval, on an Arbitrum fork.
contract DirectTransferTest is UniV3FlowBase {
    uint64 internal constant PERF_FEE_X64 = 1844674407370955161; // 10%
    int24 internal constant WIDE_LOWER = -199000;
    int24 internal constant WIDE_UPPER = -197000;

    address internal trader = makeAddr("dtTrader");
    uint256 internal tokenId;
    uint128 internal liquidity;

    /// @dev What a flow leaves behind: who holds what, and the position a rebalance minted.
    struct Outcome {
        uint256[6] bal; // alice then the fee taker: WETH, USDC, native
        uint128 liquidity;
        address owner;
        uint256 root;
        uint32 seq;
        address newOwner;
        uint128 newLiquidity;
        bytes32 refPrice;
    }

    function setUp() public override {
        super.setUp();
        address m = address(new CoreModify());
        _registerModule(ICoreModify.decreaseAndSwap.selector, m);
        _registerModule(ICoreModify.adjustRange.selector, m);
        _registerModule(ICoreModify.compound.selector, m);
        _registerModule(ICoreModify.harvest.selector, m);
        (tokenId, liquidity) = _aliceMints();
        uint256 usdcOut = _poolSwap(trader, WETH, USDC, 100 ether);
        _poolSwap(trader, USDC, WETH, usdcOut);
    }

    // ------------------------------------------------------------------ helpers

    function _send(address from, uint256 id, bytes memory data) internal {
        vm.prank(from);
        IERC721(NFPM).safeTransferFrom(from, address(router), id, data);
    }

    function _outcome(uint256 newId) internal view returns (Outcome memory o) {
        address[2] memory who = [alice, routerFeeTaker];
        for (uint256 i; i < 2; i++) {
            o.bal[3 * i] = _bal(WETH, who[i]);
            o.bal[3 * i + 1] = _bal(USDC, who[i]);
            o.bal[3 * i + 2] = who[i].balance;
        }
        o.liquidity = _liquidityOf(tokenId);
        o.owner = IERC721(NFPM).ownerOf(tokenId);
        if (newId == 0) return o;
        (o.root, o.seq) = router.lineage(alice, NFPM, newId);
        o.newOwner = IERC721(NFPM).ownerOf(newId);
        o.newLiquidity = _liquidityOf(newId);
        bytes32 key = keccak256(abi.encode(NFPM, newId));
        o.refPrice = vm.load(address(router), keccak256(abi.encode(key, uint256(RouterStorage.SLOT) + 13)));
    }

    /// @dev Runs `data` through `execute` with an approval, rewinds, then by direct transfer without one: the two must
    /// leave exactly the same behind.
    function _assertSameAsExecute(bytes memory data, bool mints) internal returns (Outcome memory viaTransfer) {
        uint256 snap = vm.snapshotState();
        vm.prank(alice);
        bytes memory ret = router.execute(data);
        uint256 newId = mints ? abi.decode(ret, (uint256)) : 0;
        Outcome memory viaExecute = _outcome(newId);
        vm.revertToState(snap);

        vm.prank(alice);
        IERC721(NFPM).setApprovalForAll(address(router), false);
        _send(alice, tokenId, data);
        viaTransfer = _outcome(newId);

        assertEq(keccak256(abi.encode(viaTransfer)), keccak256(abi.encode(viaExecute)), "same outcome as execute");
        assertEq(viaTransfer.owner, alice, "NFT back with its sender");
        assertGt(viaTransfer.bal[3] + viaTransfer.bal[4], 0, "fees taken");
        _assertRouterClean(_tokens3(WETH, USDC, address(0)));
        _assertStateCleared();
    }

    function _assertStateCleared() internal view {
        uint256 base = uint256(RouterStorage.SLOT);
        assertEq(uint256(vm.load(address(router), bytes32(base + 8))) >> 8, 0, "automationAccount");
        assertEq(vm.load(address(router), bytes32(base + 9)), bytes32(0), "automationTarget");
        assertEq(vm.load(address(router), bytes32(base + 12)), bytes32(0), "mintedTokenId");
        // the bool packs after `mintedFromTokenId`'s full slot
        assertEq(vm.load(address(router), bytes32(base + 16)), bytes32(0), "delivered");
    }

    function _decreaseData(uint256 id, uint128 liq, SwapParams[] memory swaps) internal view returns (bytes memory) {
        DecreaseAndSwapParams memory p;
        p.nfpm = NFPM;
        p.tokenId = id;
        p.decrease = DecreaseParams({liquidity: liq, amount0Min: 0, amount1Min: 0, deadline: block.timestamp});
        p.swaps = swaps;
        p.destToken = WETH;
        p.protocolFeeX64 = PROTOCOL_FEE_X64;
        p.performanceFeeX64 = PERF_FEE_X64;
        p.gasFeeX64 = GAS_FEE_X64;
        return abi.encodeCall(ICoreModify.decreaseAndSwap, (p));
    }

    function _harvestData(uint256 id, address destToken, SwapParams[] memory swaps)
        internal
        pure
        returns (bytes memory)
    {
        return abi.encodeCall(
            ICoreModify.harvest,
            (HarvestParams({
                    nfpm: NFPM,
                    tokenId: id,
                    swaps: swaps,
                    destToken: destToken,
                    performanceFeeX64: PERF_FEE_X64,
                    gasFeeX64: 0
                }))
        );
    }

    function _none() internal pure returns (SwapParams[] memory) {
        return new SwapParams[](0);
    }

    // ------------------------------------------------------------------ flows

    function test_decrease_withSwap_sameAsExecute() public {
        bytes memory data = _decreaseData(tokenId, liquidity / 2, _swaps1(_step(USDC, WETH, 500e6, 500e6)));
        Outcome memory o = _assertSameAsExecute(data, false);
        assertEq(o.liquidity, liquidity - liquidity / 2, "half removed");
    }

    function test_decrease_full_sameAsExecute() public {
        Outcome memory o = _assertSameAsExecute(_decreaseData(tokenId, type(uint128).max, _none()), false);
        assertEq(o.liquidity, 0, "emptied");
    }

    /// The minted position goes to the sender and joins the replaced one's rebalance chain with a reference price, so
    /// recurring orders follow it.
    function test_adjustRange_sameAsExecute_keepsChain() public {
        AdjustRangeParams memory p;
        p.nfpm = NFPM;
        p.tokenId = tokenId;
        p.mint = MintParams({tickLower: WIDE_LOWER, tickUpper: WIDE_UPPER, minLiquidity: 1, deadline: block.timestamp});
        p.compoundFees = true;
        p.protocolFeeX64 = PROTOCOL_FEE_X64;
        p.performanceFeeX64 = PERF_FEE_X64;
        p.gasFeeX64 = GAS_FEE_X64;
        Outcome memory o = _assertSameAsExecute(abi.encodeCall(ICoreModify.adjustRange, (p)), true);
        assertEq(o.newOwner, alice, "new NFT with the sender");
        assertGt(o.newLiquidity, 0, "minted");
        assertEq(o.root, tokenId, "linked to the replaced position");
        assertEq(o.seq, 1);
        assertTrue(o.refPrice != bytes32(0), "reference price recorded");
    }

    function test_compound_sameAsExecute() public {
        bytes memory data = abi.encodeCall(
            ICoreModify.compound,
            (CompoundParams({
                    nfpm: NFPM,
                    tokenId: tokenId,
                    swaps: _none(),
                    increase: IncreaseParams({minLiquidity: 1, deadline: block.timestamp}),
                    performanceFeeX64: PERF_FEE_X64,
                    gasFeeX64: 0
                }))
        );
        Outcome memory o = _assertSameAsExecute(data, false);
        assertGt(o.liquidity, liquidity, "fees compounded");
    }

    function test_harvest_toNative_sameAsExecute() public {
        Outcome memory o =
            _assertSameAsExecute(_harvestData(tokenId, address(0), _swaps1(_convert(WETH, address(0)))), false);
        assertGt(o.bal[2], 0, "native paid to the sender");
    }

    /// An approved operator of the owner sends the NFT: the owner, not the operator, is the account.
    function test_sentByOperator_ownerIsTheAccount() public {
        vm.prank(alice);
        IERC721(NFPM).setApprovalForAll(bob, true);
        uint256 before = _bal(WETH, alice);
        vm.prank(bob);
        IERC721(NFPM).safeTransferFrom(alice, address(router), tokenId, _harvestData(tokenId, address(0), _none()));
        assertEq(IERC721(NFPM).ownerOf(tokenId), alice);
        assertGt(_bal(WETH, alice), before);
        assertEq(_bal(WETH, bob), 0);
    }

    // ------------------------------------------------------------------ rejections

    /// @dev Sending `id` with `data` reverts with `err`, and the sender keeps the NFT.
    function _assertRejected(address from, uint256 id, bytes memory data, bytes memory err) internal {
        vm.prank(from);
        vm.expectRevert(err);
        IERC721(NFPM).safeTransferFrom(from, address(router), id, data);
        assertEq(IERC721(NFPM).ownerOf(id), from, "sender keeps the NFT");
        _assertStateCleared();
    }

    function test_noData_reverts() public {
        _assertRejected(alice, tokenId, "", abi.encodeWithSelector(IRouterErrors.UnexpectedNft.selector));
    }

    function test_unknownSelector_reverts() public {
        _assertRejected(alice, tokenId, hex"01", abi.encodeWithSelector(IRouterErrors.UnknownSelector.selector));
    }

    /// Bob sends his own NFT with data naming alice's, which the router is approved for.
    function test_dataNamesAnotherPosition_reverts() public {
        _dealAndApprove(USDC, bob, IN_USDC);
        (uint256 bobId,) = _mint(bob, _mintParams(BELOW_LOWER, BELOW_UPPER, _inputs1(USDC, IN_USDC), _none(), 0, 0), 0);
        _assertRejected(
            bob,
            bobId,
            _decreaseData(tokenId, type(uint128).max, _none()),
            abi.encodeWithSelector(IRouterErrors.NotAutomation.selector)
        );
        assertEq(_liquidityOf(tokenId), liquidity, "alice's position untouched");
    }

    /// A flow that ignores the sent NFT would leave it in the router.
    function test_flowThatKeepsTheNft_reverts() public {
        address idle = address(new IdleModule());
        _registerModule(IdleModule.idle.selector, idle);
        _assertRejected(
            alice,
            tokenId,
            abi.encodeCall(IdleModule.idle, ()),
            abi.encodeWithSelector(IRouterErrors.NftNotReturned.selector)
        );
    }

    function test_swapAndMint_reverts() public {
        SwapAndMintParams memory p = _mintParams(IN_LOWER, IN_UPPER, new InputTokenParams[](0), _none(), 0, 0);
        vm.prank(alice);
        vm.expectRevert();
        IERC721(NFPM).safeTransferFrom(alice, address(router), tokenId, abi.encodeCall(ICoreMint.swapAndMint, (p)));
        assertEq(IERC721(NFPM).ownerOf(tokenId), alice);
    }

    function test_paused_reverts() public {
        vm.prank(routerAdmin);
        router.pause();
        _assertRejected(alice, tokenId, _decreaseData(tokenId, 1, _none()), "Pausable: paused");
    }

    /// Only a registered NFPM is believed about who sent what.
    function test_hookCalledDirectly_reverts() public {
        vm.prank(bob);
        vm.expectRevert(IRouterErrors.UnexpectedNft.selector);
        router.onERC721Received(bob, alice, tokenId, _decreaseData(tokenId, type(uint128).max, _none()));
    }

    /// An NFT sent while another flow runs is refused, whatever that flow is.
    function test_midFlow_reverts() public {
        MockSwapRouter mock = new MockSwapRouter();
        vm.prank(routerAdmin);
        router.setSwapRouter(address(mock));
        deal(WETH, address(mock), 100 ether);
        _dealAndApprove(USDC, bob, IN_USDC);
        (uint256 bobId,) = _mint(bob, _mintParams(BELOW_LOWER, BELOW_UPPER, _inputs1(USDC, IN_USDC), _none(), 0, 0), 0);
        vm.prank(bob);
        IERC721(NFPM).setApprovalForAll(address(mock), true);

        bytes memory inner = abi.encodeWithSignature(
            "safeTransferFrom(address,address,uint256,bytes)",
            bob,
            address(router),
            bobId,
            _decreaseData(bobId, type(uint128).max, _none())
        );
        SwapParams memory s = SwapParams({tokenIn: USDC, tokenOut: WETH, amountIn: 1e6, amountOutMin: 0, swapData: ""});
        s.swapData = abi.encodeCall(MockSwapRouter.swapAtAndCall, (USDC, WETH, 1, 1, NFPM, inner));
        bytes memory outer = _decreaseData(tokenId, liquidity / 2, _swaps1(s));
        _assertRejected(
            alice, tokenId, outer, abi.encodeWithSelector(IRouterErrors.SwapFailed.selector, s.swapData, uint256(0))
        );

        // the same inner transfer works on its own, so it is the running flow that stopped it
        vm.prank(address(mock));
        (bool ok,) = NFPM.call(inner);
        assertTrue(ok, "accepted outside a flow");
        assertEq(IERC721(NFPM).ownerOf(bobId), bob);
    }
}

contract IdleModule {
    function idle() external {}
}
