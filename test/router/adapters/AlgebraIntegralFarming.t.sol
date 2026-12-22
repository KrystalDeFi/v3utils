// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.0;

import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC721/IERC721.sol";
import {IRouterErrors} from "../../../src/router/IRouterErrors.sol";
import {
    AlgebraIntegralAdapter,
    IIntegralFarmingNfpm,
    IFarmingCenter,
    IncentiveKey
} from "../../../src/router/adapters/AlgebraIntegralAdapter.sol";
import {CoreModify} from "../../../src/router/modules/CoreModify.sol";
import {ICoreModify} from "../../../src/router/interfaces/ICoreModify.sol";
import {DecreaseAndSwapParams, DecreaseParams, SwapParams} from "../../../src/router/RouterTypes.sol";
import {RouterTestBase} from "../RouterTestBase.sol";

interface IEternalFarmingRewards {
    function rewards(address owner, address rewardToken) external view returns (uint256);
}

interface IFarmingExit {
    function exitFarming(IncentiveKey memory key, uint256 tokenId) external;
}

/// @notice Blackhole CL (Algebra Integral, Avalanche): a farmed position's rewards stay its owner's through a router
/// flow. A liquidity change credits the rewards accrued so far to the NFT's owner at that moment, which would be the
/// router while it holds the NFT.
contract AlgebraIntegralFarmingTest is RouterTestBase {
    uint256 internal constant BLOCK = 102644899;
    address internal constant NFPM = 0x3fED017EC0f5517Cdf2E8a9a4156c64d74252146;
    address internal constant ETERNAL_FARMING = 0x01A8A00A6fC8106B94f84aAbAef689Fd0D77271A;
    address internal constant WAVAX = 0xB31f66AA3C1e785363F0875A1B74E27b85FD66c7;
    address internal constant REWARD = 0xcd94a87696FAC69Edae3a70fE5725307Ae1c43f6;
    /// @dev WAVAX/USDC, farmed in the incentive paying REWARD, owned by an EOA at BLOCK.
    uint256 internal constant TOKEN_ID = 3547542;
    uint128 internal constant LIQUIDITY = 52971862104680;

    address internal owner;

    function setUp() public {
        vm.createSelectFork(vm.envOr("AVALANCHE_RPC_URL", AVALANCHE_RPC_DEFAULT), BLOCK);
        _deployRouter(WAVAX);
        _register(NFPM, address(new AlgebraIntegralAdapter()), address(0));
        _registerModule(ICoreModify.decreaseAndSwap.selector, address(new CoreModify()));
        owner = IERC721(NFPM).ownerOf(TOKEN_ID);
        vm.prank(owner);
        IERC721(NFPM).setApprovalForAll(address(router), true);
    }

    function test_decrease_farmedPosition_rewardsStayTheOwners() public {
        skip(1 days);
        uint256 ownerBefore = _rewards(owner);

        DecreaseAndSwapParams memory p;
        p.nfpm = NFPM;
        p.tokenId = TOKEN_ID;
        p.decrease = DecreaseParams({liquidity: LIQUIDITY / 2, amount0Min: 0, amount1Min: 0, deadline: block.timestamp});
        p.swaps = new SwapParams[](0);
        vm.prank(owner);
        router.execute(abi.encodeCall(ICoreModify.decreaseAndSwap, (p)));

        assertEq(IERC721(NFPM).ownerOf(TOKEN_ID), owner, "NFT back with the owner");
        assertEq(_rewards(address(router)), 0, "nothing credited to the router");
        assertGt(_rewards(owner), ownerBefore, "the day's rewards credited to the owner");
    }

    /// Sent to the router instead of approved, a farmed position stays put; once out of the farm it works.
    function test_directTransfer_farmedReverts_exitedWorks() public {
        DecreaseAndSwapParams memory p;
        p.nfpm = NFPM;
        p.tokenId = TOKEN_ID;
        p.decrease = DecreaseParams({liquidity: LIQUIDITY / 2, amount0Min: 0, amount1Min: 0, deadline: block.timestamp});
        p.swaps = new SwapParams[](0);
        bytes memory data = abi.encodeCall(ICoreModify.decreaseAndSwap, (p));

        vm.prank(owner);
        vm.expectRevert(IRouterErrors.FarmingPosition.selector);
        IERC721(NFPM).safeTransferFrom(owner, address(router), TOKEN_ID, data);
        assertEq(IERC721(NFPM).ownerOf(TOKEN_ID), owner, "the owner keeps the NFT");

        address center = IIntegralFarmingNfpm(NFPM).farmingCenter();
        IncentiveKey memory key;
        (key.rewardToken, key.bonusRewardToken, key.pool, key.nonce) =
            IFarmingCenter(center).incentiveKeys(IFarmingCenter(center).deposits(TOKEN_ID));
        uint256 before = owner.balance + IERC20(WAVAX).balanceOf(owner);
        vm.startPrank(owner);
        IFarmingExit(center).exitFarming(key, TOKEN_ID);
        IERC721(NFPM).safeTransferFrom(owner, address(router), TOKEN_ID, data);
        vm.stopPrank();
        assertEq(IERC721(NFPM).ownerOf(TOKEN_ID), owner, "NFT back with the owner");
        assertGt(owner.balance + IERC20(WAVAX).balanceOf(owner), before, "principal paid to the owner");
        assertEq(_rewards(address(router)), 0, "nothing credited to the router");
    }

    function _rewards(address who) internal view returns (uint256) {
        return IEternalFarmingRewards(ETERNAL_FARMING).rewards(who, REWARD);
    }
}
