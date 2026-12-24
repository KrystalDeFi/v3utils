// SPDX-License-Identifier: MIT
pragma solidity ^0.8.0;

import "forge-std/Test.sol";

import "../../src/V3Automation.sol";
import "../../src/V3Utils.sol";

contract InitialRolesTest is Test {
    address constant ROUTER = address(0x1111);
    address constant WETH = address(0x2222);
    address constant ADMIN = address(0xA11CE);

    function test_v3utils_initializeGrantsOnlyAdminRoles() external {
        V3Utils c = new V3Utils();
        vm.prank(tx.origin); // only the deploying EOA may initialize
        c.initialize(ROUTER, ADMIN, ADMIN, WETH, Common.NativeMode.WRAPPED, new address[](0));
        _assertAdminRolesOnly(c);
    }

    function test_v3automation_initializeGrantsOnlyAdminRoles() external {
        V3Automation c = new V3Automation();
        vm.prank(tx.origin); // only the deploying EOA may initialize
        c.initialize(ROUTER, ADMIN, ADMIN, WETH, Common.NativeMode.WRAPPED, new address[](0));
        _assertAdminRolesOnly(c);
        assertFalse(c.hasRole(c.OPERATOR_ROLE(), ADMIN));

        // the admin can still hand out the operational role afterwards
        bytes32 operatorRole = c.OPERATOR_ROLE();
        vm.prank(ADMIN);
        c.grantRole(operatorRole, address(0xB0B));
        assertTrue(c.hasRole(operatorRole, address(0xB0B)));
    }

    function _assertAdminRolesOnly(Common c) internal {
        assertTrue(c.hasRole(c.DEFAULT_ADMIN_ROLE(), ADMIN));
        assertTrue(c.hasRole(c.ADMIN_ROLE(), ADMIN));
        assertFalse(c.hasRole(c.WITHDRAWER_ROLE(), ADMIN));

        vm.prank(ADMIN);
        vm.expectRevert();
        c.withdrawNative(ADMIN);
    }
}
