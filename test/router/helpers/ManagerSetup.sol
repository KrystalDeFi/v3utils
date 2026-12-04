// SPDX-License-Identifier: MIT
pragma solidity 0.8.15;

import {IAccessManager} from "../../../src/router/access/IAccessManager.sol";
import {RouterAccess} from "../../../src/router/access/RouterAccess.sol";
import {V3UtilsRouter} from "../../../src/router/V3UtilsRouter.sol";

interface IVmSetup {
    function readFile(string calldata path) external view returns (string memory);
    function parseBytes(string calldata b) external pure returns (bytes memory);
    function etch(address target, bytes calldata code) external;
    function prank(address caller) external;
    function startPrank(address caller) external;
    function stopPrank() external;
}

/// @notice Test helper: deploys the OZ 5.3.0 AccessManager (paris build, from the fixture) and wires a router to it.
library ManagerSetup {
    IVmSetup private constant vm = IVmSetup(address(uint160(uint256(keccak256("hevm cheat code")))));

    bytes private constant ARACHNID_RUNTIME =
        hex"7fffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffe03601600081602082378035828234f58015156039578182fd5b8082525050506014600cf3";

    function creationCode() internal view returns (bytes memory) {
        string memory hexStr = vm.readFile("test/router/fixtures/AccessManager.creationCode.hex");
        return vm.parseBytes(_trim(hexStr));
    }

    /// @dev Plain CREATE of the manager with `admin` as initial admin.
    function deploy(address admin) internal returns (IAccessManager m) {
        bytes memory initCode = abi.encodePacked(creationCode(), abi.encode(admin));
        address addr;
        assembly {
            addr := create(0, add(initCode, 0x20), mload(initCode))
        }
        require(addr != address(0), "manager deploy failed");
        m = IAccessManager(addr);
    }

    /// @dev Deploys through the CREATE2 factory at the canonical address (no-op if already deployed).
    function deployCreate2(address admin) internal returns (IAccessManager) {
        bytes memory cc = creationCode();
        address expected = RouterAccess.managerAddress(cc, admin);
        if (expected.code.length > 0) return IAccessManager(expected);
        if (RouterAccess.CREATE2_FACTORY.code.length == 0) {
            vm.etch(RouterAccess.CREATE2_FACTORY, ARACHNID_RUNTIME);
        }
        (bool ok, ) = RouterAccess.CREATE2_FACTORY.call(
            abi.encodePacked(RouterAccess.MANAGER_SALT, cc, abi.encode(admin))
        );
        require(ok && expected.code.length > 0, "create2 manager deploy failed");
        return IAccessManager(expected);
    }

    /// @dev As `admin`: label roles, map the router's restricted selectors, grant roles with delay 0.
    function wireRouter(IAccessManager m, address admin, address router, address operator, address withdrawer)
        internal
    {
        vm.startPrank(admin);
        m.labelRole(RouterAccess.V3_ROUTER_OPERATOR, RouterAccess.V3_ROUTER_OPERATOR_LABEL);
        m.labelRole(RouterAccess.WITHDRAWER, RouterAccess.WITHDRAWER_LABEL);

        bytes4[] memory opSel = new bytes4[](1);
        opSel[0] = V3UtilsRouter.executeAutomation.selector;
        m.setTargetFunctionRole(router, opSel, RouterAccess.V3_ROUTER_OPERATOR);

        bytes4[] memory wSel = new bytes4[](3);
        wSel[0] = V3UtilsRouter.withdrawERC20.selector;
        wSel[1] = V3UtilsRouter.withdrawERC721.selector;
        wSel[2] = V3UtilsRouter.withdrawNative.selector;
        m.setTargetFunctionRole(router, wSel, RouterAccess.WITHDRAWER);

        m.grantRole(RouterAccess.V3_ROUTER_OPERATOR, operator, 0);
        m.grantRole(RouterAccess.WITHDRAWER, withdrawer, 0);
        vm.stopPrank();
    }

    function _trim(string memory s) private pure returns (string memory) {
        bytes memory b = bytes(s);
        uint256 n = b.length;
        while (n > 0 && (b[n - 1] == 0x0a || b[n - 1] == 0x0d || b[n - 1] == 0x20)) n--;
        bytes memory out = new bytes(n);
        for (uint256 i; i < n; i++) out[i] = b[i];
        return string(out);
    }
}
