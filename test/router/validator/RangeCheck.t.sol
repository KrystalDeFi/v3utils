// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.0;
pragma abicoder v2;

import "forge-std/Test.sol";
import {TickMath} from "v3-core/libraries/TickMath.sol";
import {RangeCheck} from "../../../src/router/validator/RangeCheck.sol";
import {
    OrderV6Enums,
    TickOffsetAction,
    PriceOffsetAction,
    TokenRatioAction
} from "../../../src/router/order/OrderV6.sol";

contract RangeCheckHarness {
    function matches(
        uint8 actionType,
        TickOffsetAction memory t,
        PriceOffsetAction memory p,
        TokenRatioAction memory r,
        uint160 sqrtPriceX96,
        int24 tick,
        int24 spacing,
        int24 lo,
        int24 hi
    ) external pure returns (bool) {
        return RangeCheck.matches(actionType, t, p, r, sqrtPriceX96, tick, spacing, lo, hi);
    }
}

contract RangeCheckTest is Test {
    RangeCheckHarness h;

    function setUp() public {
        h = new RangeCheckHarness();
    }

    function _tick(uint32 a, uint32 b, int24 tick, int24 s, int24 lo, int24 hi) internal view returns (bool) {
        return h.matches(
            OrderV6Enums.ACTION_TICK,
            TickOffsetAction(a, b),
            PriceOffsetAction(0, 0, 0),
            TokenRatioAction(0, 0),
            0,
            tick,
            s,
            lo,
            hi
        );
    }

    function _ratio(uint32 w, int24 tick, int24 s, int24 lo, int24 hi) internal view returns (bool) {
        return h.matches(
            OrderV6Enums.ACTION_RATIO,
            TickOffsetAction(0, 0),
            PriceOffsetAction(0, 0, 0),
            TokenRatioAction(w, 0),
            0,
            tick,
            s,
            lo,
            hi
        );
    }

    function _price(uint32 base, uint160 lowOff, uint160 upOff, uint160 sp, int24 tick, int24 s, int24 lo, int24 hi)
        internal
        view
        returns (bool)
    {
        return h.matches(
            OrderV6Enums.ACTION_PRICE,
            TickOffsetAction(0, 0),
            PriceOffsetAction(base, lowOff, upOff),
            TokenRatioAction(0, 0),
            sp,
            tick,
            s,
            lo,
            hi
        );
    }

    function test_tick_exactWidths() public {
        assertTrue(_tick(600, 600, 1234, 10, 630, 1830));
        assertTrue(_tick(600, 600, 1234, 10, 630, 1840));
        assertFalse(_tick(600, 600, 1234, 10, 630, 1850));
        assertFalse(_tick(600, 600, 1234, 10, 640, 1830));
    }

    function test_tick_shiftedRangeStillContainingTick() public {
        assertFalse(_tick(1200, 1200, 0, 60, -2400, 0));
        assertTrue(_tick(1200, 1200, 0, 60, -2340, 60));
        assertTrue(_tick(1200, 1200, 0, 60, -60, 2340));
    }

    function test_unalignedOrInvalidBounds() public {
        assertFalse(_tick(600, 600, 1234, 10, 635, 1835));
        assertFalse(_tick(600, 600, 1234, 10, 1830, 630));
        assertFalse(_tick(600, 600, 1234, 0, 630, 1830));
        assertFalse(
            h.matches(
                9,
                TickOffsetAction(600, 600),
                PriceOffsetAction(0, 0, 0),
                TokenRatioAction(1200, 0),
                0,
                1234,
                10,
                630,
                1830
            )
        );
    }

    function test_containsTick_boundaries() public {
        // s = 1: width 10
        assertTrue(_tick(5, 5, 100, 1, 100, 110));
        assertFalse(_tick(5, 5, 110, 1, 100, 110));
        assertFalse(_tick(5, 5, 99, 1, 100, 110));
        // s = 200: width 400
        assertTrue(_tick(200, 200, 1000, 200, 1000, 1400));
        assertFalse(_tick(200, 200, 1400, 200, 1000, 1400));
        assertTrue(_ratio(400, 1000, 200, 1000, 1400));
        assertFalse(_ratio(400, 1400, 200, 1000, 1400));
    }

    function test_ratio_width() public {
        assertTrue(_ratio(1000, 500, 10, 0, 1000));
        assertTrue(_ratio(1000, 500, 10, 0, 1010));
        assertFalse(_ratio(1000, 500, 10, 0, 1020));
        assertFalse(_ratio(1000, 500, 10, 0, 990));
        // tickWidth 0 -> one spacing
        assertTrue(_ratio(0, 5, 10, 0, 10));
        assertTrue(_ratio(0, 5, 10, 0, 20));
        assertFalse(_ratio(0, 5, 10, 0, 30));
    }

    function test_tick_clampedAtMinMax() public {
        int24 s = 60;
        int24 minU = (TickMath.MIN_TICK / s) * s;
        int24 maxU = (TickMath.MAX_TICK / s) * s;
        // wanted width 12000 but clamped range is much narrower
        assertTrue(_tick(6000, 6000, minU + 100, s, minU, minU + 3000));
        assertTrue(_tick(6000, 6000, maxU - 100, s, maxU - 3000, maxU));
        // not clamped: same narrow range is refused
        assertFalse(_tick(6000, 6000, 100, s, 0, 3000));
        // clamped still cannot exceed width + s
        assertFalse(_tick(6000, 6000, minU + 100, s, minU, minU + 12000 + 2 * s));
    }

    // Vectors from the backend's CalculateRebalanceActionOutput (lp-auto-txn/service/executor/util.go),
    // run in a scratch Go module. (sqrtPriceX96, baseToken, lowerOffset, upperOffset, s) -> (lower, upper).
    function _vec(uint32 base, uint160 lowOff, uint160 upOff, uint160 sp, int24 s, int24 lo, int24 hi) internal view {
        int24 tick = TickMath.getTickAtSqrtRatio(sp);
        // current tick inside the range (reference price is the pool price in token0 terms)
        if (tick < lo || tick >= hi) tick = lo + ((hi - lo) / (2 * s)) * s;
        assertTrue(_price(base, lowOff, upOff, sp, tick, s, lo, hi), "vector range");
        assertFalse(_price(base, lowOff, upOff, sp, tick, s, lo, hi + 3 * s), "vector range + 3s");
    }

    function test_price_matchesBackendVectors() public {
        _vec(
            0,
            1062957342685774313421791035392,
            1771595571142957189036318392320,
            3543191142285914378072636784640,
            1,
            75069,
            78244
        );
        _vec(
            0,
            2125914685371548626843582070784,
            2834552913828731502458109427712,
            3543191142285914378072636784640,
            60,
            71520,
            81000
        );
        _vec(
            1,
            885797785571478508442857965607,
            2657393356714435525328573896821,
            1771595571142957189036318392,
            1,
            -80475,
            -75367
        );
        _vec(
            1,
            1771595571142957016885715931214,
            3188872028057322630394288676186,
            1771595571142957189036318392,
            60,
            -81960,
            -73080
        );
    }

    function test_price_extremePrices_noOverflow() public view {
        uint160[2] memory prices = [uint160(TickMath.MIN_SQRT_RATIO + 1), uint160(TickMath.MAX_SQRT_RATIO - 1)];
        uint160 big = type(uint160).max >> 1;
        int24[2] memory spacings = [int24(1), int24(200)];
        for (uint256 i; i < 2; i++) {
            for (uint32 b; b < 2; b++) {
                for (uint256 j; j < 2; j++) {
                    int24 s = spacings[j];
                    int24 tick = TickMath.getTickAtSqrtRatio(prices[i]);
                    _price(b, big, big, prices[i], tick, s, (tick / s) * s - s, (tick / s) * s + s);
                    _price(b, 0, 0, prices[i], tick, s, (tick / s) * s - s, (tick / s) * s + s);
                    _price(b, big, 1, prices[i], tick, s, (tick / s) * s - s, (tick / s) * s + s);
                    _price(b, 1, big, prices[i], tick, s, (tick / s) * s - s, (tick / s) * s + s);
                }
            }
        }
    }

    function test_price_hugeOffsetsClampToBounds() public view {
        int24 s = 60;
        int24 minU = (TickMath.MIN_TICK / s) * s;
        int24 maxU = (TickMath.MAX_TICK / s) * s;
        uint160 sp = 3543191142285914378072636784640;
        uint160 big = type(uint160).max >> 1;
        assertTrue(_price(0, big, big, sp, 76000, s, minU, maxU));
    }
}
