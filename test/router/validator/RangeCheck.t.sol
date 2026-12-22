// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.0;
pragma abicoder v2;

import "forge-std/Test.sol";
import {TickMath} from "v3-core/libraries/TickMath.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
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

    /// @dev A ratio action with token0 ratio 0.5: the range is centred on the tick.
    function _ratio(uint32 w, int24 tick, int24 s, int24 lo, int24 hi) internal view returns (bool) {
        return _ratioAt(w, int256(1 << 63), tick, s, lo, hi);
    }

    function _ratioAt(uint32 w, int256 ratioX64, int24 tick, int24 s, int24 lo, int24 hi) internal view returns (bool) {
        return h.matches(
            OrderV6Enums.ACTION_RATIO,
            TickOffsetAction(0, 0),
            PriceOffsetAction(0, 0, 0),
            TokenRatioAction(w, ratioX64),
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

    function test_tick_exactWidths() public view {
        assertTrue(_tick(600, 600, 1234, 10, 630, 1830));
        assertTrue(_tick(600, 600, 1234, 10, 630, 1840));
        assertFalse(_tick(600, 600, 1234, 10, 630, 1850));
        assertFalse(_tick(600, 600, 1234, 10, 640, 1830));
    }

    function test_tick_shiftedRangeStillContainingTick() public view {
        assertFalse(_tick(1200, 1200, 0, 60, -2400, 0));
        assertTrue(_tick(1200, 1200, 0, 60, -2340, 60));
        assertTrue(_tick(1200, 1200, 0, 60, -60, 2340));
    }

    function test_unalignedOrInvalidBounds() public view {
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

    function test_containsTick_boundaries() public view {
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

    function test_ratio_width() public view {
        assertTrue(_ratio(1000, 500, 10, 0, 1000));
        assertTrue(_ratio(1000, 500, 10, 0, 1010));
        assertFalse(_ratio(1000, 500, 10, 0, 1020));
        assertFalse(_ratio(1000, 500, 10, 0, 990));
        // tickWidth 0 -> one spacing
        assertTrue(_ratio(0, 5, 10, 0, 10));
        assertTrue(_ratio(0, 5, 10, 0, 20));
        assertFalse(_ratio(0, 5, 10, 0, 30));
    }

    function test_tick_clampedAtMinMax() public view {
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

    // ---- PRICE action under price drift (2026-12-11). The backend computes the range from its trigger block's price;
    // the router checks it at the execution price. A price offset is absolute, so the width in ticks moves with the
    // price: any width between the ones expected at the current price -5% and +5% is accepted.

    /// Port of lp-auto-txn `getNewTicks` for a PRICE action (service/executor/util.go), exact integer math.
    function _goPrice(uint32 base, uint160 lowOff, uint160 upOff, uint160 sp, int24 s)
        internal
        pure
        returns (int24 lo, int24 hi)
    {
        uint256 p = base == 1 ? (uint256(1) << 192) / sp : sp;
        uint256 p2 = p * p;
        int256 tl = TickMath.getTickAtSqrtRatio(uint160(Math.sqrt(p2 - uint256(lowOff) * lowOff)));
        int256 th = TickMath.getTickAtSqrtRatio(uint160(Math.sqrt(p2 + uint256(upOff) * upOff)));
        if (base == 1) (tl, th) = (-th, -tl);
        int256 r = (tl / s) * s;
        if (r > tl) r -= s;
        lo = int24(r);
        r = (th / s) * s;
        if (r < th) r += s;
        hi = int24(r);
    }

    /// sqrtPrice of a price moved by `bps` basis points (signed).
    function _moved(uint160 sp, int256 bps) internal pure returns (uint160) {
        return uint160(Math.sqrt(uint256(sp) * uint256(sp) / 10000 * uint256(10000 + bps)));
    }

    /// Offsets as a share of the price (bps), sqrt-encoded as the order signs them.
    function _off(uint160 sp, uint32 base, uint256 bps) internal pure returns (uint160) {
        uint256 p = base == 1 ? (uint256(1) << 192) / sp : sp;
        return uint160(Math.sqrt(p * p / 10000 * bps));
    }

    function _driftOk(uint32 base, uint256 lowBps, uint256 upBps, int24 s, int256 driftBps) internal view returns (bool) {
        uint160 trigger = TickMath.getSqrtRatioAtTick(-197003);
        uint160 lowOff = _off(trigger, base, lowBps);
        uint160 upOff = _off(trigger, base, upBps);
        (int24 lo, int24 hi) = _goPrice(base, lowOff, upOff, trigger, s);
        uint160 now_ = _moved(trigger, driftBps);
        return _price(base, lowOff, upOff, now_, TickMath.getTickAtSqrtRatio(now_), s, lo, hi);
    }

    function test_price_backendRangeAcceptedAfterDrift() public view {
        int24[3] memory ss = [int24(1), 10, 60];
        uint256[3] memory offs = [uint256(500), 1000, 3000];
        int16[6] memory drifts = [int16(-400), -200, -50, 50, 200, 400];
        for (uint256 i; i < ss.length; i++) {
            for (uint256 j; j < offs.length; j++) {
                for (uint256 k; k < drifts.length; k++) {
                    for (uint32 b; b < 2; b++) {
                        assertTrue(_driftOk(b, offs[j], offs[j] * 2, ss[i], drifts[k]), "drift within 5% accepted");
                    }
                }
            }
        }
    }

    function test_price_backendRangeRefusedBeyondBand() public view {
        // +-30% range from a trigger price 15% away: still holds the tick, but its width is outside the band
        assertFalse(_driftOk(0, 3000, 3000, 1, 1500), "15% up");
        assertFalse(_driftOk(0, 3000, 3000, 1, -1500), "15% down");
        assertFalse(_driftOk(1, 3000, 3000, 1, 1500), "base 1, 15% up");
    }

    // Vectors from the backend's CalculateRebalanceActionOutput (lp-auto-txn/service/executor/util.go),
    // run in a scratch Go module. (sqrtPriceX96, baseToken, lowerOffset, upperOffset, s) -> (lower, upper).
    function _vec(uint32 base, uint160 lowOff, uint160 upOff, uint160 sp, int24 s, int24 lo, int24 hi) internal view {
        int24 tick = TickMath.getTickAtSqrtRatio(sp);
        assertTrue(tick >= lo && tick < hi, "backend range contains the pool tick");
        assertTrue(_price(base, lowOff, upOff, sp, tick, s, lo, hi), "vector range");
        // the width may move with a 5% price drift (a few % of it here), not by a fifth
        int24 w = ((hi - lo) / 5 / s + 1) * s;
        assertFalse(_price(base, lowOff, upOff, sp, tick, s, lo, hi + w), "vector range + width/5");
        assertFalse(_price(base, lowOff, upOff, sp, tick, s, lo - w, hi), "vector range lo - width/5");
    }

    function test_price_matchesBackendVectors() public view {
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
        int24[2] memory spacings = [int24(1), int24(200)];
        for (uint256 i; i < 2; i++) {
            for (uint32 b; b < 2; b++) {
                for (uint256 j; j < 2; j++) {
                    _extreme(prices[i], b, spacings[j]);
                }
            }
        }
    }

    // Expected ranges collapsed by the clamp at the extremes (s = 1): [MIN, MIN+1) and [MAX-1, MAX).
    function test_price_extremePrices_clampedCases() public view {
        uint160 big = type(uint160).max >> 1;
        uint160 pMin = TickMath.MIN_SQRT_RATIO + 1;
        uint160 pMax = TickMath.MAX_SQRT_RATIO - 1;
        assertTrue(_price(0, big, 1, pMin, TickMath.MIN_TICK, 1, TickMath.MIN_TICK, TickMath.MIN_TICK + 1), "min");
        assertFalse(_price(0, big, 1, pMin, TickMath.MIN_TICK, 1, TickMath.MIN_TICK, TickMath.MIN_TICK + 5), "min wide");
        assertTrue(_price(0, 1, big, pMax, TickMath.MAX_TICK - 1, 1, TickMath.MAX_TICK - 1, TickMath.MAX_TICK), "max");
        // 5% below pMax the expected range starts ~500 ticks lower, so the band reaches that far, not further
        assertFalse(
            _price(0, 1, big, pMax, TickMath.MAX_TICK - 1, 1, TickMath.MAX_TICK - 2000, TickMath.MAX_TICK), "max wide"
        );
    }

    function _extreme(uint160 price, uint32 b, int24 s) internal view {
        uint160 big = type(uint160).max >> 1;
        int24 tick = TickMath.getTickAtSqrtRatio(price);
        int24 lo = (tick / s) * s - s;
        int24 hi = (tick / s) * s + s;
        // huge offsets: the expected range is wide, a one-spacing range is refused
        assertFalse(_price(b, big, big, price, tick, s, lo, hi), "narrow range refused");
        // other offsets: must not overflow
        _price(b, 0, 0, price, tick, s, lo, hi);
        _price(b, big, 1, price, tick, s, lo, hi);
        _price(b, 1, big, price, tick, s, lo, hi);
    }

    // F1: clamping comes from the EXPECTED range, not the operator's range.
    function test_price_probeRangesTouchingBoundsRefused() public view {
        uint160 sp = 3543191142285914378072636784640; // vector 2: expected [71520, 81000)
        int24 tick = TickMath.getTickAtSqrtRatio(sp);
        int24 minU = (TickMath.MIN_TICK / 60) * 60;
        int24 maxU = (TickMath.MAX_TICK / 60) * 60;
        assertTrue(_p2(sp, tick, 71520, 81000));
        assertFalse(_p2(sp, tick, minU, (tick / 60) * 60 + 60), "[minU, tick+s)");
        assertFalse(_p2(sp, tick, (tick / 60) * 60, maxU), "[tick, maxU)");
        assertFalse(_p2(sp, tick, minU, maxU), "full range");
    }

    function _p2(uint160 sp, int24 tick, int24 lo, int24 hi) internal view returns (bool) {
        return _price(0, 2125914685371548626843582070784, 2834552913828731502458109427712, sp, tick, 60, lo, hi);
    }

    // A genuinely clamped expected range near MIN/MAX still passes.
    function test_price_clampedLowAccepted() public view {
        int24 minU = (TickMath.MIN_TICK / 60) * 60;
        uint160 sp = TickMath.getSqrtRatioAtTick(minU + 600);
        int24 tick = TickMath.getTickAtSqrtRatio(sp);
        // lowOff == p, so the lower tick is MIN_TICK: expected range starts at minU
        assertTrue(_price(0, sp, sp / 4, sp, tick, 60, minU, minU + 1260), "clamped low accepted");
        assertFalse(_price(0, sp, sp / 4, sp, tick, 60, minU, minU + 2460), "too wide");
    }

    function test_price_clampedHighAccepted() public view {
        int24 maxU = (TickMath.MAX_TICK / 60) * 60;
        uint160 sp = TickMath.getSqrtRatioAtTick(maxU - 600);
        int24 tick = TickMath.getTickAtSqrtRatio(sp);
        uint160 big = type(uint160).max >> 1;
        // huge upper offset: expected range ends at maxU
        (bool ok, int24 lo) = _expectedLo(sp, big, tick);
        assertTrue(ok, "expected range found");
        assertTrue(_price(0, sp / 4, big, sp, tick, 60, lo, maxU), "clamped high accepted");
        assertFalse(_price(0, sp / 4, big, sp, tick, 60, lo + 600, maxU), "narrower refused");
    }

    /// finds the expected lower bound by scanning candidate lows (test helper; range must end at maxU)
    function _expectedLo(uint160 sp, uint160 big, int24 tick) internal view returns (bool, int24) {
        int24 maxU = (TickMath.MAX_TICK / 60) * 60;
        for (int24 lo = (tick / 60) * 60 - 60; lo > tick - 20000; lo -= 60) {
            if (_price(0, sp / 4, big, sp, tick, 60, lo, maxU)) return (true, lo);
        }
        return (false, 0);
    }

    // F1: TICK/RATIO accept a clamped (narrower) range only on the side the expected range clamps.
    function test_tick_clampOnlyOnExpectedSide() public view {
        int24 s = 60;
        int24 maxU = (TickMath.MAX_TICK / s) * s;
        int24 minU = (TickMath.MIN_TICK / s) * s;
        // expected [tick-1000, tick+50) does not reach maxU; a narrower range ending at maxU is refused
        int24 tick = maxU - 150;
        assertTrue(_tick(1000, 50, tick, s, maxU - 1200, maxU - 60), "exact width ok");
        assertFalse(_tick(1000, 50, tick, s, maxU - 600, maxU), "hi == maxU but expected not clamped");
        // same on the low side
        int24 tickL = minU + 150;
        assertFalse(_tick(50, 1000, tickL, s, minU, minU + 600), "lo == minU but expected not clamped");
        // expected does clamp high (upper offset crosses maxU): narrower range ending at maxU passes
        assertTrue(_tick(1000, 600, tick, s, maxU - 600, maxU), "expected clamped high");
        // clamped high expected, but operator clamps the low side instead: tick not in [minU, ..) anyway
        assertFalse(_tick(1000, 600, tick, s, minU, minU + 1800), "wrong side");
    }

    function test_ratio_clamped() public view {
        int24 s = 60;
        int24 maxU = (TickMath.MAX_TICK / s) * s;
        // a clamped (narrower) range near the bound is accepted, a wider-than-base+s one is not
        assertTrue(_ratio(6000, maxU - 120, s, maxU - 3000, maxU), "clamped");
        assertFalse(_ratio(6000, maxU - 120, s, maxU - 6120, maxU), "wider than base + s");
        // a narrow range that does not touch a bound is refused
        assertFalse(_ratio(6000, 1000, s, 600, 1200), "narrow, unclamped");
    }

    // ---------- one-sided ranges (the signed shape puts the whole range above or below the price)

    /// TICK with no upper offset at an aligned tick: the backend's range ends at the tick, all token1.
    function test_tick_oneSidedBelow_accepted() public view {
        assertTrue(_tick(600, 0, 1200, 60, 600, 1200), "as derived");
        assertTrue(_tick(600, 0, 1200, 60, 540, 1140), "shifted away by a spacing");
        assertTrue(_tick(600, 0, 1200, 60, 660, 1260), "shifted onto the price");
        assertFalse(_tick(600, 0, 1200, 60, 0, 600), "a width away");
    }

    /// RATIO above 1 (all token0, range above the price) and below 0 (all token1, range below).
    function test_ratio_oneSided_accepted() public view {
        int256 r150 = int256(3 << 63); // 1.5
        assertTrue(_ratioAt(1200, r150, 0, 60, 600, 1800), "above, as derived");
        assertTrue(_ratioAt(1200, r150, 0, 60, 660, 1860), "above, shifted away");
        assertTrue(_ratioAt(1200, r150, 0, 60, 540, 1740), "above, shifted toward");
        assertFalse(_ratioAt(1200, r150, 0, 60, 1800, 3000), "above, a width away");
        assertFalse(_ratioAt(1200, r150, 0, 60, -600, 600), "centred instead of above");

        int256 rNeg = -int256(1 << 63); // -0.5
        assertTrue(_ratioAt(1200, rNeg, 0, 60, -1800, -600), "below, as derived");
        assertFalse(_ratioAt(1200, rNeg, 0, 60, -600, 600), "centred instead of below");

        assertTrue(_ratioAt(1200, 0, 1200, 60, 0, 1200), "ratio 0 at an aligned tick: ends at the tick");
    }

    /// A two-sided expected range still needs the tick inside the new one.
    function test_ratio_twoSided_stillContainsTick() public view {
        assertFalse(_ratio(1200, 0, 60, 60, 1260), "overlaps but misses the tick");
        assertTrue(_ratio(1200, 0, 60, -540, 660));
    }

    function test_ratio_extremeRatio_noOverflow() public view {
        assertFalse(_ratioAt(1200, type(int256).max, 0, 60, 600, 1800));
        assertFalse(_ratioAt(1200, type(int256).min, 0, 60, -1800, -600));
    }
}
