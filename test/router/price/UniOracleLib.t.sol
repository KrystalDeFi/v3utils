// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.0;

import "forge-std/Test.sol";
import {IRouterErrors} from "../../../src/router/IRouterErrors.sol";
import {UniOracleLib} from "../../../src/router/price/UniOracleLib.sol";
import {MockOraclePool} from "./MockOraclePool.sol";

contract OracleLibHarness {
    function ensure(address pool, uint16 target) external returns (bool) {
        return UniOracleLib.ensure(pool, target);
    }

    function ticks(address pool) external view returns (int24, int24) {
        return UniOracleLib.ticks(pool);
    }
}

contract UniOracleLibTest is Test {
    MockOraclePool internal pool;
    OracleLibHarness internal h;

    function setUp() public {
        vm.warp(1_000_000);
        pool = new MockOraclePool();
        h = new OracleLibHarness();
    }

    /// Below the target the ring grows toward it, at most MAX_GROWTH_PER_CALL slots a call.
    function test_ensure_belowTarget_bumpsTowardTarget() public {
        pool.setState(0, 0, 1, 1);
        pool.setSlot(0, uint32(block.timestamp - 5), true);
        pool.setObserve(true, 0, 0);
        assertFalse(h.ensure(address(pool), 40));
        assertEq(pool.next(), 1 + UniOracleLib.MAX_GROWTH_PER_CALL);
        assertFalse(h.ensure(address(pool), 40));
        assertEq(pool.next(), 40);
        assertEq(pool.bumps(), 2);
    }

    function test_ensure_warming_noWrite() public {
        // cardinality 10 of next 40: the ring is still filling
        pool.setState(0, 3, 10, 40);
        pool.setSlot(4, uint32(block.timestamp - 10), true);
        pool.setObserve(true, 0, 0);
        assertFalse(h.ensure(address(pool), 40));
        assertEq(pool.next(), 40);
        assertEq(pool.bumps(), 0);
    }

    function test_ensure_fullAndShort_doubles() public {
        pool.setState(0, 39, 40, 40);
        pool.setSlot(0, uint32(block.timestamp - 30), true);
        pool.setObserve(true, 0, 0);
        assertFalse(h.ensure(address(pool), 40));
        assertEq(pool.next(), 40 + UniOracleLib.MAX_GROWTH_PER_CALL, "doubling, capped per call");
    }

    function test_ensure_fullButOldestUninitialized_noWrite() public {
        pool.setState(0, 39, 40, 40);
        pool.setObserve(true, 0, 0);
        assertFalse(h.ensure(address(pool), 40));
        assertEq(pool.bumps(), 0);
    }

    function test_ensure_growthCapped() public {
        pool.setState(0, 149, 150, 150);
        pool.setSlot(0, uint32(block.timestamp - 30), true);
        pool.setObserve(true, 0, 0);
        h.ensure(address(pool), 40);
        assertEq(pool.next(), 160);
        // already at the cap: no further growth
        pool.setState(0, 159, 160, 160);
        pool.setSlot(0, uint32(block.timestamp - 30), true);
        h.ensure(address(pool), 40);
        assertEq(pool.bumps(), 1);
    }

    function test_ensure_ready_noWrite() public {
        pool.setState(0, 39, 40, 40);
        pool.setSlot(0, uint32(block.timestamp - 30), true);
        pool.setObserve(false, 0, 600);
        assertTrue(h.ensure(address(pool), 40));
        assertEq(pool.bumps(), 0);
    }

    function test_ticks_negativeMeanRoundsDown() public {
        pool.setState(-3, 0, 40, 40);
        pool.setObserve(false, 1000, 550); // -450 / 60 = -7.5
        (int24 spot, int24 twap) = h.ticks(address(pool));
        assertEq(spot, -3);
        assertEq(twap, -8);
        pool.setObserve(false, 0, -120);
        (, twap) = h.ticks(address(pool));
        assertEq(twap, -2);
        pool.setObserve(false, 0, 450); // +7.5 -> 7
        (, twap) = h.ticks(address(pool));
        assertEq(twap, 7);
    }

    function test_ticks_shortHistory_reverts() public {
        pool.setState(0, 0, 40, 40);
        pool.setObserve(true, 0, 0);
        vm.expectRevert(abi.encodeWithSelector(IRouterErrors.TwapUnavailable.selector, address(pool)));
        h.ticks(address(pool));
    }
}
