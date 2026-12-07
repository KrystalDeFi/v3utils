// SPDX-License-Identifier: MIT
pragma solidity 0.8.15;

import "forge-std/Test.sol";
import {IAccessManager} from "../../../src/router/access/IAccessManager.sol";
import {IAccessManaged} from "../../../src/router/access/IAccessManaged.sol";
import {RouterAccess} from "../../../src/router/access/RouterAccess.sol";
import {ManagerSetup} from "../helpers/ManagerSetup.sol";
import {MockManaged} from "../mocks/MockManaged.sol";

contract AccessManagedTest is Test {
    event AuthorityUpdated(address authority);

    address admin = makeAddr("admin");
    address op = makeAddr("op");
    address rando = makeAddr("rando");
    IAccessManager m;
    MockManaged mock;

    function setUp() public {
        m = ManagerSetup.deploy(admin);
        mock = new MockManaged();
        mock.initAuthority(address(m));
    }

    function _mapRole1(bytes4 sel) internal {
        bytes4[] memory s = new bytes4[](1);
        s[0] = sel;
        vm.prank(admin);
        m.setTargetFunctionRole(address(mock), s, 1);
    }

    function test_fixture_matchesExpectedManager() public view {
        assertEq(
            RouterAccess.managerAddress(ManagerSetup.creationCode(), RouterAccess.SAFE), RouterAccess.EXPECTED_MANAGER
        );
    }

    function test_deployCreate2_landsAtExpected() public {
        IAccessManager c = ManagerSetup.deployCreate2(RouterAccess.SAFE);
        assertEq(address(c), RouterAccess.EXPECTED_MANAGER);
        assertGt(address(c).code.length, 0);
        (bool isAdmin, ) = c.hasRole(0, RouterAccess.SAFE);
        assertTrue(isAdmin);
    }

    function test_storageSlot_matchesErc7201() public view {
        bytes32 literal = 0x42e7f8c85b08f07e095f88cdd802fc59b015c39c608d8f7c46d5a2c04c1c8600;
        // the formula and the literal baked into the contract agree...
        assertEq(literal, keccak256(abi.encode(uint256(keccak256("krystal.v3utils.router.access")) - 1)) & ~bytes32(uint256(0xff)));
        // ...and the contract really stores its authority there
        assertEq(vm.load(address(mock), literal), bytes32(uint256(uint160(address(m)))));
    }

    function test_noAuthority_reverts() public {
        MockManaged fresh = new MockManaged();
        vm.expectRevert(abi.encodeWithSelector(IAccessManaged.AccessManagedUnauthorized.selector, address(this)));
        fresh.restrictedPing();
    }

    function test_unmapped_onlyAdmin() public {
        vm.prank(admin);
        mock.restrictedPing();
        assertEq(mock.counter(), 1);
        vm.prank(rando);
        vm.expectRevert(abi.encodeWithSelector(IAccessManaged.AccessManagedUnauthorized.selector, rando));
        mock.restrictedPing();
    }

    function test_mapped_roleMemberImmediate() public {
        _mapRole1(MockManaged.restrictedPing.selector);
        vm.startPrank(admin);
        m.grantRole(1, op, 0);
        vm.stopPrank();
        vm.prank(op);
        mock.restrictedPing();
        assertEq(mock.counter(), 1);

        vm.prank(admin);
        m.revokeRole(1, op);
        vm.prank(op);
        vm.expectRevert(abi.encodeWithSelector(IAccessManaged.AccessManagedUnauthorized.selector, op));
        mock.restrictedPing();
    }

    function test_managerExecute_path() public {
        vm.prank(admin);
        m.execute(address(mock), abi.encodeCall(MockManaged.restrictedPing, ()));
        assertEq(mock.counter(), 1);
    }

    function test_delayed_requiresSchedule() public {
        _mapRole1(MockManaged.restrictedPingWithArg.selector);
        vm.prank(admin);
        m.grantRole(1, op, 1 hours);

        bytes memory data = abi.encodeCall(MockManaged.restrictedPingWithArg, (7));
        bytes32 opId = m.hashOperation(op, address(mock), data);
        vm.prank(op);
        vm.expectRevert(abi.encodeWithSelector(IAccessManager.AccessManagerNotScheduled.selector, opId));
        mock.restrictedPingWithArg(7);

        vm.prank(op);
        m.schedule(address(mock), data, 0);
        vm.warp(block.timestamp + 1 hours);
        vm.prank(op);
        mock.restrictedPingWithArg(7);
        assertEq(mock.counter(), 1);
        assertEq(mock.isConsumingScheduledOp(), bytes4(0));
    }

    function test_setAuthority_onlyCurrent_mustHaveCode() public {
        IAccessManager other = ManagerSetup.deploy(admin);

        vm.prank(rando);
        vm.expectRevert(abi.encodeWithSelector(IAccessManaged.AccessManagedUnauthorized.selector, rando));
        mock.setAuthority(address(other));

        vm.prank(admin);
        vm.expectEmit(false, false, false, true, address(mock));
        emit AuthorityUpdated(address(other));
        m.updateAuthority(address(mock), address(other));
        assertEq(mock.authority(), address(other));

        vm.prank(admin);
        vm.expectRevert(abi.encodeWithSelector(IAccessManaged.AccessManagedInvalidAuthority.selector, rando));
        other.updateAuthority(address(mock), rando);
    }
}
