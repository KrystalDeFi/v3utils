// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.0;

import "forge-std/Test.sol";
import {V3UtilsRouter} from "../../src/router/V3UtilsRouter.sol";
import {CoreMint} from "../../src/router/modules/CoreMint.sol";
import {CoreModify} from "../../src/router/modules/CoreModify.sol";
import {UniV3Adapter} from "../../src/router/adapters/UniV3Adapter.sol";
import {AlgebraV1Adapter} from "../../src/router/adapters/AlgebraV1Adapter.sol";
import {AerodromeAdapter} from "../../src/router/adapters/AerodromeAdapter.sol";
import {RamsesV3Adapter} from "../../src/router/adapters/RamsesV3Adapter.sol";
import {AlgebraIntegralAdapter} from "../../src/router/adapters/AlgebraIntegralAdapter.sol";
import {OrderValidator} from "../../src/router/validator/OrderValidator.sol";
import {PriceGuard} from "../../src/router/price/PriceGuard.sol";
import {AutomationPrice} from "../../src/router/price/AutomationPrice.sol";
import {AeroGaugeFarm} from "../../src/router/farms/AeroGaugeFarm.sol";
import {ICoreMint} from "../../src/router/interfaces/ICoreMint.sol";
import {ICoreModify} from "../../src/router/interfaces/ICoreModify.sol";
import {IAdapter} from "../../src/router/interfaces/IAdapter.sol";
import {IFarm} from "../../src/router/interfaces/IFarm.sol";
import {IOrderValidator} from "../../src/router/interfaces/IOrderValidator.sol";
import {IPriceGuard} from "../../src/router/interfaces/IPriceGuard.sol";

/// @notice Guards that need no fork: module selectors never shadow the router's own, and every deployed piece fits
/// the contract size limit.
contract SelectorsTest is Test {
    uint256 internal constant MAX_SIZE = 24_576;

    /// @dev The router's external selectors, listed by hand from its ABI (53 entries, as `forge inspect V3UtilsRouter methodIdentifiers` lists them).
    function _routerSelectors() internal pure returns (bytes4[] memory s) {
        s = new bytes4[](53);
        uint256 i;
        s[i++] = V3UtilsRouter.execute.selector;
        s[i++] = V3UtilsRouter.executeAutomation.selector;
        s[i++] = V3UtilsRouter.initialize.selector;
        s[i++] = V3UtilsRouter.cancelOrder.selector;
        s[i++] = V3UtilsRouter.setModule.selector;
        s[i++] = V3UtilsRouter.setAdapter.selector;
        s[i++] = V3UtilsRouter.setFarm.selector;
        s[i++] = V3UtilsRouter.setAutoSelector.selector;
        s[i++] = V3UtilsRouter.setSwapRouter.selector;
        s[i++] = V3UtilsRouter.setNativeConfig.selector;
        s[i++] = V3UtilsRouter.setFeeTaker.selector;
        s[i++] = V3UtilsRouter.setMaxFeeX64.selector;
        s[i++] = V3UtilsRouter.lock.selector;
        s[i++] = V3UtilsRouter.pause.selector;
        s[i++] = V3UtilsRouter.unpause.selector;
        s[i++] = V3UtilsRouter.withdrawERC20.selector;
        s[i++] = V3UtilsRouter.withdrawERC721.selector;
        s[i++] = V3UtilsRouter.withdrawNative.selector;
        s[i++] = V3UtilsRouter.module.selector;
        s[i++] = V3UtilsRouter.adapter.selector;
        s[i++] = V3UtilsRouter.farm.selector;
        s[i++] = V3UtilsRouter.autoSelector.selector;
        s[i++] = V3UtilsRouter.swapRouter.selector;
        s[i++] = V3UtilsRouter.feeTaker.selector;
        s[i++] = V3UtilsRouter.maxFeeX64.selector;
        s[i++] = V3UtilsRouter.weth.selector;
        s[i++] = V3UtilsRouter.locked.selector;
        s[i++] = V3UtilsRouter.nativeMode.selector;
        s[i++] = V3UtilsRouter.nativeScale.selector;
        s[i++] = V3UtilsRouter.onERC721Received.selector;
        s[i++] = V3UtilsRouter.setOrderValidator.selector;
        s[i++] = V3UtilsRouter.setPriceGuard.selector;
        s[i++] = V3UtilsRouter.priceGuard.selector;
        s[i++] = V3UtilsRouter.lastRunAt.selector;
        // inherited from OrderAuth: not reachable as a member of the router type
        s[i++] = bytes4(keccak256("hashOrder(bytes)"));
        s[i++] = bytes4(keccak256("isOrderCancelled(address,bytes32)"));
        s[i++] = bytes4(keccak256("isOrderUsed(address,bytes32)"));
        s[i++] = bytes4(keccak256("minNonce(address)"));
        s[i++] = bytes4(keccak256("invalidateNonces(uint256)"));
        s[i++] = bytes4(keccak256("orderValidator()"));
        s[i++] = bytes4(keccak256("lineage(address,address,uint256)"));
        s[i++] = bytes4(keccak256("DOMAIN_SEPARATOR()"));
        s[i++] = bytes4(keccak256("ADMIN_ROLE()"));
        s[i++] = bytes4(keccak256("OPERATOR_ROLE()"));
        s[i++] = bytes4(keccak256("WITHDRAWER_ROLE()"));
        s[i++] = bytes4(keccak256("DEFAULT_ADMIN_ROLE()"));
        s[i++] = bytes4(keccak256("hasRole(bytes32,address)"));
        s[i++] = bytes4(keccak256("getRoleAdmin(bytes32)"));
        s[i++] = bytes4(keccak256("grantRole(bytes32,address)"));
        s[i++] = bytes4(keccak256("revokeRole(bytes32,address)"));
        s[i++] = bytes4(keccak256("renounceRole(bytes32,address)"));
        s[i++] = bytes4(keccak256("paused()"));
        s[i++] = bytes4(keccak256("supportsInterface(bytes4)"));
        require(i == s.length, "selector list length");
    }

    function _moduleSelectors() internal pure returns (bytes4[] memory s) {
        s = new bytes4[](6 + 10 + 11);
        uint256 i;
        // ICoreMint / ICoreModify: the registered flows
        s[i++] = ICoreMint.swapAndMint.selector;
        s[i++] = ICoreMint.swapAndIncrease.selector;
        s[i++] = ICoreModify.decreaseAndSwap.selector;
        s[i++] = ICoreModify.adjustRange.selector;
        s[i++] = ICoreModify.compound.selector;
        s[i++] = ICoreModify.harvest.selector;
        // IAdapter
        s[i++] = IAdapter.position.selector;
        s[i++] = IAdapter.pool.selector;
        s[i++] = IAdapter.poolState.selector;
        s[i++] = IAdapter.mint.selector;
        s[i++] = IAdapter.increase.selector;
        s[i++] = IAdapter.decrease.selector;
        s[i++] = IAdapter.collect.selector;
        s[i++] = IAdapter.ensureObservations.selector;
        s[i++] = IAdapter.poolTicks.selector;
        s[i++] = IAdapter.positionView.selector;
        // IFarm
        s[i++] = IFarm.isStakedBy.selector;
        s[i++] = IFarm.canUnstake.selector;
        s[i++] = IFarm.canIncreaseStaked.selector;
        s[i++] = IFarm.earnsTradingFees.selector;
        s[i++] = IFarm.canCompound.selector;
        s[i++] = IFarm.rewardToken.selector;
        s[i++] = IFarm.checkStakeable.selector;
        s[i++] = IFarm.stake.selector;
        s[i++] = IFarm.unstake.selector;
        s[i++] = IFarm.claim.selector;
        s[i++] = IFarm.increaseStaked.selector;
        require(i == s.length, "selector list length");
    }

    function test_moduleSelectors_neverCollideWithRouter() public pure {
        bytes4[] memory r = _routerSelectors();
        bytes4[] memory m = _moduleSelectors();
        for (uint256 i = 0; i < m.length; i++) {
            for (uint256 j = 0; j < r.length; j++) {
                require(m[i] != r[j], "module selector collides with router");
            }
        }
    }

    /// @dev Measured on deployed code (immutables included), which is what the 24,576-byte limit applies to; the
    /// default profile has no `fs_permissions`, so `out/*.json` is not read here. The router links one external
    /// library, `AutomationPrice` (DELEGATECALL-linked; forge auto-deploys and links it here), so its own size is
    /// checked too; every other contract links nothing (`jq '.bytecode.linkReferences' out/<C>.sol/<C>.json`).
    /// @dev The router's ABI copies of the validator and guard errors match the originals.
    function test_routerAbiCarriesValidatorAndGuardErrors() public pure {
        assertEq(V3UtilsRouter.ActionNotAllowed.selector, IOrderValidator.ActionNotAllowed.selector);
        assertEq(V3UtilsRouter.WrongTarget.selector, IOrderValidator.WrongTarget.selector);
        assertEq(V3UtilsRouter.EmptyPosition.selector, IOrderValidator.EmptyPosition.selector);
        assertEq(V3UtilsRouter.FeeAboveSigned.selector, IOrderValidator.FeeAboveSigned.selector);
        assertEq(V3UtilsRouter.CompoundFeesMismatch.selector, IOrderValidator.CompoundFeesMismatch.selector);
        assertEq(V3UtilsRouter.WrongSwapToken.selector, IOrderValidator.WrongSwapToken.selector);
        assertEq(V3UtilsRouter.WrongDestToken.selector, IOrderValidator.WrongDestToken.selector);
        assertEq(V3UtilsRouter.NotFullExit.selector, IOrderValidator.NotFullExit.selector);
        assertEq(V3UtilsRouter.SwapsNotAllowed.selector, IOrderValidator.SwapsNotAllowed.selector);
        assertEq(V3UtilsRouter.RangeMismatch.selector, IOrderValidator.RangeMismatch.selector);
        assertEq(V3UtilsRouter.ConditionNotMet.selector, IOrderValidator.ConditionNotMet.selector);
        assertEq(V3UtilsRouter.NoReferencePrice.selector, IOrderValidator.NoReferencePrice.selector);
        assertEq(V3UtilsRouter.MissingPriceRef.selector, IOrderValidator.MissingPriceRef.selector);
        assertEq(V3UtilsRouter.BadPriceRef.selector, IOrderValidator.BadPriceRef.selector);
        assertEq(V3UtilsRouter.UnpricedRewardSwap.selector, IOrderValidator.UnpricedRewardSwap.selector);
        assertEq(V3UtilsRouter.PriceDeviation.selector, IPriceGuard.PriceDeviation.selector);
        assertEq(V3UtilsRouter.ValueLoss.selector, IPriceGuard.ValueLoss.selector);
        assertEq(V3UtilsRouter.GuardMismatch.selector, IPriceGuard.GuardMismatch.selector);
        assertEq(V3UtilsRouter.InvalidPriceRef.selector, IPriceGuard.InvalidPriceRef.selector);
        assertEq(V3UtilsRouter.NotConverted.selector, IPriceGuard.NotConverted.selector);
        assertEq(V3UtilsRouter.ShortRedeposit.selector, IPriceGuard.ShortRedeposit.selector);
    }

    function test_sizes() public {
        _assertSize("V3UtilsRouter", address(new V3UtilsRouter()).code.length);
        _assertSize("CoreMint", address(new CoreMint()).code.length);
        _assertSize("CoreModify", address(new CoreModify()).code.length);
        _assertSize("UniV3Adapter", address(new UniV3Adapter(40)).code.length);
        _assertSize("AlgebraV1Adapter", address(new AlgebraV1Adapter()).code.length);
        _assertSize("AerodromeAdapter", address(new AerodromeAdapter(40)).code.length);
        _assertSize("RamsesV3Adapter", address(new RamsesV3Adapter(40, address(0))).code.length);
        _assertSize("AlgebraIntegralAdapter", address(new AlgebraIntegralAdapter(new address[](0))).code.length);
        _assertSize("OrderValidator", address(new OrderValidator(18446744073709551)).code.length);
        _assertSize("PriceGuard", address(new PriceGuard(200)).code.length);
        _assertSize("AutomationPrice", address(AutomationPrice).code.length);
        _assertSize("AeroGaugeFarm", address(new AeroGaugeFarm(address(0x1), address(0x2), true)).code.length);
    }

    function _assertSize(string memory name, uint256 size) internal {
        emit log_named_uint(name, size);
        assertGt(size, 0, name);
        assertLe(size, MAX_SIZE, name);
    }
}
