// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.0;

import "@openzeppelin/contracts/token/ERC721/IERC721.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IRouterErrors} from "../../../src/router/IRouterErrors.sol";
import {RamsesV3Adapter, IRamsesNfpm, IRamsesVoter} from "../../../src/router/adapters/RamsesV3Adapter.sol";
import {CoreModify} from "../../../src/router/modules/CoreModify.sol";
import {ICoreModify} from "../../../src/router/interfaces/ICoreModify.sol";
import {DecreaseAndSwapParams, DecreaseParams, SwapParams} from "../../../src/router/RouterTypes.sol";
import {RouterTestBase} from "../RouterTestBase.sol";

/// @notice Ramses V3 on Robinhood, with the voter `script/config/v3router.json` sets for chain 4663: a position's RAM
/// gauge rewards stay its owner's through a router flow; built without the voter, the adapter leaves them on the router.
/// Robinhood's RPC keeps no old state, so this forks the head and skips once the position no longer has liquidity and
/// an EOA owner (`ROBINHOOD_RAMSES_TOKEN_ID` picks another). Run with `FOUNDRY_EVM_VERSION=cancun`.
contract RamsesV3RewardsRobinhoodTest is RouterTestBase {
    string internal constant ROBINHOOD_RPC_DEFAULT = "https://rpc.mainnet.chain.robinhood.com";
    address internal constant NFPM = 0x2eBd7B85a4E08D5B508b04BA147976C94afE6590;
    address internal constant VOTER = 0x30032D41868906f0376eC4D87B3D3Ac4064e7A97;
    address internal constant WETH = 0x0Bd7D308f8E1639FAb988df18A8011f41EAcAD73;
    /// @dev In a pool whose gauge was alive on 2026-12-22.
    uint256 internal constant TOKEN_ID = 50234;

    uint256 internal tokenId;
    address internal owner;
    address internal ram;
    uint256 internal ownerRamBefore;

    function setUp() public {
        vm.createSelectFork(vm.envOr("ROBINHOOD_RPC_URL", ROBINHOOD_RPC_DEFAULT));
        tokenId = vm.envOr("ROBINHOOD_RAMSES_TOKEN_ID", TOKEN_ID);
        ram = IRamsesVoter(VOTER).ram();
        _deployRouter(WETH);
        _registerModule(ICoreModify.decreaseAndSwap.selector, address(new CoreModify()));
    }

    function test_decrease_rewardsStayTheOwners() public {
        _decreaseHalfAfterADay(VOTER);
        assertEq(IERC20(ram).balanceOf(address(router)), 0, "no RAM on the router");
        assertGt(IERC20(ram).balanceOf(owner), ownerRamBefore, "the day's RAM paid to the owner");
    }

    function test_decrease_noVoter_rewardsEndOnTheRouter() public {
        _decreaseHalfAfterADay(address(0));
        assertGt(IERC20(ram).balanceOf(address(router)), 0, "RAM on the router");
    }

    function test_directTransfer_gaugedPool_reverts() public {
        _findPosition();
        _register(NFPM, address(new RamsesV3Adapter(VOTER)), address(0));
        DecreaseAndSwapParams memory p;
        p.nfpm = NFPM;
        p.tokenId = tokenId;
        p.decrease = DecreaseParams({liquidity: 1, amount0Min: 0, amount1Min: 0, deadline: block.timestamp});
        vm.prank(owner);
        vm.expectRevert(IRouterErrors.FarmingPosition.selector);
        IERC721(NFPM)
            .safeTransferFrom(owner, address(router), tokenId, abi.encodeCall(ICoreModify.decreaseAndSwap, (p)));
        assertEq(IERC721(NFPM).ownerOf(tokenId), owner, "the owner keeps the NFT");
    }

    /// @dev Sets `owner` and returns the position's liquidity; skips the test when the position is unusable.
    function _findPosition() internal returns (uint128 liquidity) {
        (bool ok, bytes memory ret) = NFPM.staticcall(abi.encodeCall(IERC721.ownerOf, (tokenId)));
        if (ok) owner = abi.decode(ret, (address));
        if (owner != address(0)) (,,,,, liquidity,,,,) = IRamsesNfpm(NFPM).positions(tokenId);
        vm.skip(liquidity == 0 || owner.code.length > 0, "the position is gone or no longer an EOA's");
    }

    function _decreaseHalfAfterADay(address voter) internal {
        uint128 liquidity = _findPosition();
        _register(NFPM, address(new RamsesV3Adapter(voter)), address(0));
        vm.prank(owner);
        IERC721(NFPM).setApprovalForAll(address(router), true);
        skip(1 days);
        ownerRamBefore = IERC20(ram).balanceOf(owner);

        DecreaseAndSwapParams memory p;
        p.nfpm = NFPM;
        p.tokenId = tokenId;
        p.decrease = DecreaseParams({liquidity: liquidity / 2, amount0Min: 0, amount1Min: 0, deadline: block.timestamp});
        p.swaps = new SwapParams[](0);
        vm.prank(owner);
        router.execute(abi.encodeCall(ICoreModify.decreaseAndSwap, (p)));
        assertEq(IERC721(NFPM).ownerOf(tokenId), owner, "NFT back with the owner");
    }
}
