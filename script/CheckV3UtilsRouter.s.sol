// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.0;

import "forge-std/Script.sol";
import {V3UtilsRouter} from "../src/router/V3UtilsRouter.sol";
import {ICoreMint} from "../src/router/interfaces/ICoreMint.sol";
import {ICoreModify} from "../src/router/interfaces/ICoreModify.sol";
import {AutoAction} from "../src/router/RouterTypes.sol";
import {IAccessManager} from "../src/router/access/IAccessManager.sol";
import {RouterAccess} from "../src/router/access/RouterAccess.sol";
import {ManagerSetup} from "../test/router/helpers/ManagerSetup.sol";

/// @notice Read-only state check of a V3UtilsRouter after its Safe batch executed: the authority is the expected
/// AccessManager, the role mapping and memberships are in place, every module / automation selector / adapter / farm
/// is registered, and the router is not locked yet. Reverts with a reason on the first mismatch.
/// Env for `run`: V3ROUTER, OPERATOR, WITHDRAWER, ADAPTERS (same format as the deploy script), ADMIN (the manager's
/// admin; defaults to the Krystal Safe), optionally AERO_GAUGE_FACTORY (then every `aerodrome` NFPM must have a farm).
contract CheckV3UtilsRouterScript is Script {
    function run() external view {
        check(
            vm.envAddress("V3ROUTER"),
            vm.envAddress("OPERATOR"),
            vm.envAddress("WITHDRAWER"),
            vm.envString("ADAPTERS")
        );
        console.log("V3UtilsRouter state OK:", vm.envAddress("V3ROUTER"));
    }

    function check(address routerAddr, address operator, address withdrawer, string memory adapters) public view {
        V3UtilsRouter r = V3UtilsRouter(payable(routerAddr));
        require(routerAddr.code.length > 0, "router has no code");
        address manager =
            RouterAccess.managerAddress(ManagerSetup.creationCode(), vm.envOr("ADMIN", RouterAccess.SAFE));
        require(r.authority() == manager, "authority is not the expected AccessManager");
        IAccessManager m = IAccessManager(manager);

        require(
            m.getTargetFunctionRole(routerAddr, V3UtilsRouter.executeAutomation.selector)
                == RouterAccess.V3_ROUTER_OPERATOR,
            "executeAutomation not mapped to V3_ROUTER_OPERATOR"
        );
        require(
            m.getTargetFunctionRole(routerAddr, V3UtilsRouter.withdrawERC20.selector) == RouterAccess.WITHDRAWER
                && m.getTargetFunctionRole(routerAddr, V3UtilsRouter.withdrawERC721.selector) == RouterAccess.WITHDRAWER
                && m.getTargetFunctionRole(routerAddr, V3UtilsRouter.withdrawNative.selector) == RouterAccess.WITHDRAWER,
            "withdraw* not mapped to WITHDRAWER"
        );
        (bool isOp,) = m.hasRole(RouterAccess.V3_ROUTER_OPERATOR, operator);
        require(isOp, "OPERATOR lacks V3_ROUTER_OPERATOR");
        (bool isW,) = m.hasRole(RouterAccess.WITHDRAWER, withdrawer);
        require(isW, "WITHDRAWER lacks WITHDRAWER role");

        bytes4[6] memory sels = [
            ICoreMint.swapAndMint.selector,
            ICoreMint.swapAndIncrease.selector,
            ICoreModify.decreaseAndSwap.selector,
            ICoreModify.adjustRange.selector,
            ICoreModify.compound.selector,
            ICoreModify.harvest.selector
        ];
        for (uint256 i = 0; i < sels.length; i++) {
            require(r.module(sels[i]).code.length > 0, "module missing or has no code");
        }
        require(r.module(sels[0]) == r.module(sels[1]), "mint modules differ");
        require(
            r.module(sels[2]) == r.module(sels[3]) && r.module(sels[3]) == r.module(sels[4])
                && r.module(sels[4]) == r.module(sels[5]),
            "modify modules differ"
        );
        require(r.module(sels[0]) != r.module(sels[2]), "mint and modify share a module");

        require(
            r.autoSelector(uint8(AutoAction.AUTO_ADJUST)) == ICoreModify.adjustRange.selector, "AUTO_ADJUST unmapped"
        );
        require(
            r.autoSelector(uint8(AutoAction.AUTO_EXIT)) == ICoreModify.decreaseAndSwap.selector, "AUTO_EXIT unmapped"
        );
        require(
            r.autoSelector(uint8(AutoAction.AUTO_COMPOUND)) == ICoreModify.compound.selector, "AUTO_COMPOUND unmapped"
        );
        require(
            r.autoSelector(uint8(AutoAction.AUTO_HARVEST)) == ICoreModify.harvest.selector, "AUTO_HARVEST unmapped"
        );

        require(r.orderValidator().code.length > 0, "order validator unset");
        require(r.priceGuard().code.length > 0, "price guard unset");

        bool wantFarm = vm.envOr("AERO_GAUGE_FACTORY", address(0)) != address(0);
        string[] memory pairs = vm.split(adapters, ",");
        for (uint256 i = 0; i < pairs.length; i++) {
            string[] memory kv = vm.split(pairs[i], ":");
            require(kv.length == 2, "ADAPTERS entry must be nfpm:kind");
            address nfpm = vm.parseAddress(kv[0]);
            require(r.adapter(nfpm).code.length > 0, "adapter missing or has no code");
            if (wantFarm && keccak256(bytes(kv[1])) == keccak256("aerodrome")) {
                require(r.farm(nfpm).code.length > 0, "aerodrome farm missing");
            }
        }
        require(!r.locked(), "router is locked");
    }

    // To ignore from test coverage
    function test() external {}
}
