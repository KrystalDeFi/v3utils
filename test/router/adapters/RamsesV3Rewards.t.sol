// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.0;

import "@openzeppelin/contracts/token/ERC721/IERC721.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IRouterErrors} from "../../../src/router/IRouterErrors.sol";
import {RamsesV3Adapter, IRamsesVoter} from "../../../src/router/adapters/RamsesV3Adapter.sol";
import {CoreModify} from "../../../src/router/modules/CoreModify.sol";
import {ICoreModify} from "../../../src/router/interfaces/ICoreModify.sol";
import {DecreaseAndSwapParams, DecreaseParams, SwapParams} from "../../../src/router/RouterTypes.sol";
import {RouterTestBase} from "../RouterTestBase.sol";

/// @notice Ramses V3 (HyperEVM): a position's RAM/xRAM gauge rewards stay its owner's through a router flow. The NFPM
/// claims them inside `increaseLiquidity`/`decreaseLiquidity` for the NFT's owner at that moment, which would be the
/// router while it holds the NFT. Run with `FOUNDRY_EVM_VERSION=cancun`.
contract RamsesV3RewardsTest is RouterTestBase {
    uint256 internal constant BLOCK = 53500009;
    address internal constant NFPM = 0xB3F77C5134D643483253D22E0Ca24627aE42ED51;
    address internal constant VOTER = 0x9aab8C415aF5936b09C595B09B1ff15cbaDCD843;
    address internal constant WHYPE = 0x5555555555555555555555555555555555555555;
    address internal constant RAM = 0x555570a286F15EbDFE42B66eDE2f724Aa1AB5555;
    address internal constant XRAM = 0xAE6D5FcE541216BDA471D311425B5412D9f1DEb9;
    /// @dev WHYPE/USDT0 in a gauged pool, owned by an EOA at BLOCK.
    uint256 internal constant TOKEN_ID = 0x60ab2;
    uint128 internal constant LIQUIDITY = 39836275161987520;

    address internal owner;
    RamsesV3Adapter internal adapter;

    function setUp() public {
        vm.createSelectFork(vm.envOr("HYPEREVM_RPC_URL", HYPEREVM_RPC_DEFAULT), BLOCK);
        _deployRouter(WHYPE);
        adapter = new RamsesV3Adapter(VOTER);
        _register(NFPM, address(adapter), address(0));
        _registerModule(ICoreModify.decreaseAndSwap.selector, address(new CoreModify()));
        owner = IERC721(NFPM).ownerOf(TOKEN_ID);
        vm.prank(owner);
        IERC721(NFPM).setApprovalForAll(address(router), true);
    }

    function test_constructor_readsRewardTokensFromVoter() public view {
        assertEq(adapter.ram(), RAM);
        assertEq(adapter.xRam(), XRAM);
    }

    function test_decrease_rewardsStayTheOwners() public {
        skip(1 days);
        uint256 ownerBefore = IERC20(RAM).balanceOf(owner);

        DecreaseAndSwapParams memory p;
        p.nfpm = NFPM;
        p.tokenId = TOKEN_ID;
        p.decrease = DecreaseParams({liquidity: LIQUIDITY / 2, amount0Min: 0, amount1Min: 0, deadline: block.timestamp});
        p.swaps = new SwapParams[](0);
        vm.prank(owner);
        router.execute(abi.encodeCall(ICoreModify.decreaseAndSwap, (p)));

        assertEq(IERC721(NFPM).ownerOf(TOKEN_ID), owner, "NFT back with the owner");
        assertEq(IERC20(RAM).balanceOf(address(router)), 0, "no RAM on the router");
        assertEq(IERC20(XRAM).balanceOf(address(router)), 0, "no xRAM on the router");
        assertGt(IERC20(RAM).balanceOf(owner), ownerBefore, "the day's RAM paid to the owner");
    }

    /// Sent to the router instead of approved: the pool has a gauge, so the position is farming and stays put.
    function test_directTransfer_gaugedPool_reverts() public {
        vm.prank(owner);
        vm.expectRevert(IRouterErrors.FarmingPosition.selector);
        IERC721(NFPM).safeTransferFrom(owner, address(router), TOKEN_ID, _decreaseHalf());
        assertEq(IERC721(NFPM).ownerOf(TOKEN_ID), owner, "the owner keeps the NFT");
    }

    /// Without a gauge on the pool (mocked away) the same transfer runs the flow.
    function test_directTransfer_noGauge_works() public {
        vm.mockCall(VOTER, abi.encodeWithSelector(IRamsesVoter.gaugeForPool.selector), abi.encode(address(0)));
        uint256 before = IERC20(WHYPE).balanceOf(owner);
        vm.prank(owner);
        IERC721(NFPM).safeTransferFrom(owner, address(router), TOKEN_ID, _decreaseHalf());
        assertEq(IERC721(NFPM).ownerOf(TOKEN_ID), owner, "NFT back with the owner");
        assertGt(IERC20(WHYPE).balanceOf(owner), before, "principal paid to the owner");
    }

    function _decreaseHalf() internal view returns (bytes memory) {
        DecreaseAndSwapParams memory p;
        p.nfpm = NFPM;
        p.tokenId = TOKEN_ID;
        p.decrease = DecreaseParams({liquidity: LIQUIDITY / 2, amount0Min: 0, amount1Min: 0, deadline: block.timestamp});
        p.swaps = new SwapParams[](0);
        return abi.encodeCall(ICoreModify.decreaseAndSwap, (p));
    }
}
