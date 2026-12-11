// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.0;

import "forge-std/Test.sol";
import {TickMath} from "v3-core/libraries/TickMath.sol";
import {SqrtPriceMath} from "v3-core/libraries/SqrtPriceMath.sol";
import {IRouterErrors} from "../../../src/router/IRouterErrors.sol";
import {PriceMath} from "../../../src/router/price/PriceMath.sol";

contract PriceMathHarness {
    function quote(int24 tick, uint256 amount, address base, address quote_) external pure returns (uint256) {
        return PriceMath.quote(tick, amount, base, quote_);
    }

    function amountsAt(int24 fairTick, int24 lo, int24 hi, uint128 liq) external pure returns (uint256, uint256) {
        return PriceMath.amountsAt(fairTick, lo, hi, liq);
    }
}

contract PriceMathTest is Test {
    PriceMathHarness internal h = new PriceMathHarness();
    address internal constant A = address(0x1000);
    address internal constant B = address(0x2000);

    function test_quote_tick0_isOneToOne() public view {
        assertEq(h.quote(0, 1e18, A, B), 1e18);
        assertEq(h.quote(0, 1e18, B, A), 1e18);
    }

    function test_quote_inverse_roundTripWithin1bp() public view {
        int24 t = 12345;
        uint256 amt = 1e24;
        uint256 there = h.quote(t, amt, A, B);
        uint256 back = h.quote(t, there, B, A); // same tick, opposite direction
        assertApproxEqRel(back, amt, 1e14);
    }

    function test_quote_sameToken_returnsAmount() public view {
        assertEq(h.quote(500, type(uint256).max, A, A), type(uint256).max);
    }

    function test_quote_tooLarge_reverts() public {
        vm.expectRevert(IRouterErrors.AmountTooLarge.selector);
        h.quote(0, uint256(type(uint128).max) + 1, A, B);
    }

    function test_amountsAt_inRange_matchesPool() public view {
        int24 lo = -600;
        int24 hi = 900;
        uint128 L = 1e20;
        (uint256 a0, uint256 a1) = h.amountsAt(100, lo, hi, L);
        uint160 p = TickMath.getSqrtRatioAtTick(100);
        assertEq(a0, SqrtPriceMath.getAmount0Delta(p, TickMath.getSqrtRatioAtTick(hi), L, false));
        assertEq(a1, SqrtPriceMath.getAmount1Delta(TickMath.getSqrtRatioAtTick(lo), p, L, false));
        assertGt(a0, 0);
        assertGt(a1, 0);
    }

    function test_amountsAt_outOfRange() public view {
        (uint256 a0, uint256 a1) = h.amountsAt(-1000, -600, 900, 1e20);
        assertGt(a0, 0);
        assertEq(a1, 0);
        (a0, a1) = h.amountsAt(1000, -600, 900, 1e20);
        assertEq(a0, 0);
        assertGt(a1, 0);
    }

    function testFuzz_amountsAt_noRevert(int24 fairTick, int24 lo, int24 hi, uint128 L) public view {
        fairTick = int24(bound(int256(fairTick), TickMath.MIN_TICK, TickMath.MAX_TICK));
        lo = int24(bound(int256(lo), TickMath.MIN_TICK, TickMath.MAX_TICK - 1));
        hi = int24(bound(int256(hi), int256(lo) + 1, TickMath.MAX_TICK));
        h.amountsAt(fairTick, lo, hi, L);
    }
}
