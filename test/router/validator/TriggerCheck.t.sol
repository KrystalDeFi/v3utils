// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.0;
pragma abicoder v2;

import "forge-std/Test.sol";
import {TickMath} from "v3-core/libraries/TickMath.sol";
import {TriggerCheck} from "../../../src/router/validator/TriggerCheck.sol";
import {
    Condition,
    TickOffsetCondition,
    PriceOffsetCondition,
    TokenRatioCondition
} from "../../../src/router/order/OrderV6.sol";

contract TriggerCheckHarness {
    function tickLimits(uint256 ref, TickOffsetCondition memory c) external pure returns (bool, int256, int256) {
        return TriggerCheck.tickLimits(ref, c);
    }

    function priceLimits(uint256 ref, PriceOffsetCondition memory c) external pure returns (bool, uint256, uint256) {
        return TriggerCheck.priceLimits(ref, c);
    }

    function ratioLimits(TokenRatioCondition memory c, int24 tl, int24 tu) external pure returns (int256, int256) {
        return TriggerCheck.ratioLimits(c, tl, tu);
    }

    function conditionMet(Condition memory c, uint256 ref, uint160 sqrtP, int24 tl, int24 tu)
        external
        pure
        returns (bool)
    {
        return TriggerCheck.conditionMet(c, ref, sqrtP, tl, tu);
    }

    function rangeOrderMet(bool z, int24 tl, int24 tu, uint160 sqrtP) external pure returns (bool) {
        return TriggerCheck.rangeOrderMet(z, tl, tu, sqrtP);
    }

    function hypot(uint256 a, uint256 b) external pure returns (uint256) {
        return TriggerCheck.hypot(a, b);
    }

    function sqrtDiff(uint256 a, uint256 b) external pure returns (uint256) {
        return TriggerCheck.sqrtDiff(a, b);
    }
}

contract TriggerCheckTest is Test {
    TriggerCheckHarness h;
    string json;

    int256 constant GO_MAX = 2147483647;
    int256 constant GO_MIN = -2147483648;

    function setUp() public {
        h = new TriggerCheckHarness();
        json = vm.readFile("test/router/fixtures/trigger-parity.json");
    }

    // ---- fixture helpers ----

    function _u(string memory path) internal view returns (uint256) {
        return vm.parseUint(vm.parseJsonString(json, path));
    }

    function _i(string memory path) internal view returns (int256) {
        return vm.parseInt(vm.parseJsonString(json, path));
    }

    function _p(string memory kind, uint256 i, string memory field) internal pure returns (string memory) {
        return string.concat(".", kind, "[", vm.toString(i), "].", field);
    }

    function _cond() internal pure returns (Condition memory c) {}

    // ---- parity ----

    function test_parity_tick() public {
        vm.pauseGasMetering(); // JSON parsing per row is costly
        uint256 n = uint256(vm.parseJsonInt(json, ".counts.tick"));
        assertGt(n, 0);
        for (uint256 i; i < n; i++) {
            uint256 ref = _u(_p("tick", i, "ref"));
            TickOffsetCondition memory c = TickOffsetCondition({
                gteTickOffset: uint32(_u(_p("tick", i, "gte"))), lteTickOffset: uint32(_u(_p("tick", i, "lte")))
            });
            (bool ok, int256 g, int256 l) = h.tickLimits(ref, c);
            bool goOk = vm.parseJsonBool(json, _p("tick", i, "ok"));
            assertEq(ok, goOk, "ok");
            if (!goOk) continue;
            int256 goG = vm.parseJsonInt(json, _p("tick", i, "gteTick"));
            int256 goL = vm.parseJsonInt(json, _p("tick", i, "lteTick"));
            assertEq(g, goG == GO_MAX ? type(int256).max : goG, "gte");
            assertEq(l, goL == GO_MIN ? type(int256).min : goL, "lte");
        }
    }

    function test_parity_price() public {
        vm.pauseGasMetering(); // JSON parsing per row is costly
        uint256 n = uint256(vm.parseJsonInt(json, ".counts.price"));
        assertGt(n, 0);
        for (uint256 i; i < n; i++) {
            uint256 ref = _u(_p("price", i, "ref"));
            if (ref == 0 || ref >= 1 << 160) continue;
            PriceOffsetCondition memory c = PriceOffsetCondition({
                baseToken: uint32(uint256(vm.parseJsonInt(json, _p("price", i, "base")))),
                gteOffsetSqrtPriceX96: _u(_p("price", i, "gte")),
                lteOffsetSqrtPriceX96: _u(_p("price", i, "lte"))
            });
            (bool ok, uint256 up, uint256 lo) = h.priceLimits(ref, c);
            assertTrue(ok);
            uint256 goUp = _u(_p("price", i, "upper"));
            uint256 goLo = _u(_p("price", i, "lower"));
            assertTrue(up == goUp || (up > TickMath.MAX_SQRT_RATIO && goUp > TickMath.MAX_SQRT_RATIO), "upper");
            assertTrue(lo == goLo || (lo < TickMath.MIN_SQRT_RATIO && goLo < TickMath.MIN_SQRT_RATIO), "lower");
        }
    }

    function test_parity_ratio() public {
        vm.pauseGasMetering(); // JSON parsing per row is costly
        uint256 n = uint256(vm.parseJsonInt(json, ".counts.ratio"));
        assertGt(n, 0);
        for (uint256 i; i < n; i++) {
            int24 tl = int24(vm.parseJsonInt(json, _p("ratio", i, "tl")));
            int24 tu = int24(vm.parseJsonInt(json, _p("ratio", i, "tu")));
            int256 lte = _i(_p("ratio", i, "lteX64"));
            int256 gte = _i(_p("ratio", i, "gteX64"));
            (int256 lo, int256 up) =
                h.ratioLimits(TokenRatioCondition({lteToken0RatioX64: lte, gteToken0RatioX64: gte}), tl, tu);
            int256 goLo = vm.parseJsonInt(json, _p("ratio", i, "lower"));
            int256 goUp = vm.parseJsonInt(json, _p("ratio", i, "upper"));
            if (lte == 0) {
                assertEq(goUp, GO_MAX);
                assertEq(up, type(int256).max);
            } else {
                assertTrue(up >= goUp - 2 && up <= goUp, "upper");
            }
            if (gte == 0) {
                assertEq(goLo, GO_MIN);
                assertEq(lo, type(int256).min);
            } else {
                assertTrue(lo >= goLo && lo <= goLo + 2, "lower");
            }
        }
    }

    // ---- semantics ----

    function test_tickOffset_boundaryStrict() public view {
        uint256 ref = TickMath.getSqrtRatioAtTick(0);
        Condition memory c;
        c.tickOffsetCondition = TickOffsetCondition({gteTickOffset: 60, lteTickOffset: 0});
        assertFalse(h.conditionMet(c, ref, TickMath.getSqrtRatioAtTick(60), 0, 0));
        assertTrue(h.conditionMet(c, ref, TickMath.getSqrtRatioAtTick(61), 0, 0));
        c.tickOffsetCondition = TickOffsetCondition({gteTickOffset: 0, lteTickOffset: 60});
        assertFalse(h.conditionMet(c, ref, TickMath.getSqrtRatioAtTick(-60), 0, 0));
        assertTrue(h.conditionMet(c, ref, TickMath.getSqrtRatioAtTick(-61), 0, 0));
    }

    function test_priceOffset_strict() public view {
        Condition memory c;
        c.priceOffsetCondition =
            PriceOffsetCondition({baseToken: 0, gteOffsetSqrtPriceX96: 1 << 90, lteOffsetSqrtPriceX96: 0});
        uint256 edge = h.hypot(1 << 96, 1 << 90);
        assertFalse(h.conditionMet(c, 1 << 96, uint160(edge), 0, 0));
        assertTrue(h.conditionMet(c, 1 << 96, uint160(edge + 1), 0, 0));
    }

    function test_ratio_inclusive() public view {
        Condition memory c;
        c.tokenRatioCondition = TokenRatioCondition({lteToken0RatioX64: 1 << 62, gteToken0RatioX64: 3 << 62});
        (int256 lo, int256 up) = h.ratioLimits(c.tokenRatioCondition, -600, 600);
        // exact limits are +-300; the 2^-24 tick guard makes the integer limits 1 tick lenient
        assertEq(up, 299);
        assertEq(lo, -299);
        for (int24 t = -298; t <= 298; t++) {
            assertFalse(h.conditionMet(c, 0, TickMath.getSqrtRatioAtTick(t), -600, 600), "inside");
        }
        assertTrue(h.conditionMet(c, 0, TickMath.getSqrtRatioAtTick(-299), -600, 600));
        assertTrue(h.conditionMet(c, 0, TickMath.getSqrtRatioAtTick(299), -600, 600));
        assertTrue(h.conditionMet(c, 0, TickMath.getSqrtRatioAtTick(-300), -600, 600));
        assertTrue(h.conditionMet(c, 0, TickMath.getSqrtRatioAtTick(300), -600, 600));
    }

    function test_ratio_goFloatRegression() public view {
        // (a) g = 0.44, Go lower = -60063
        Condition memory c;
        c.tokenRatioCondition = TokenRatioCondition({lteToken0RatioX64: 0, gteToken0RatioX64: 8116567392432202752});
        (int256 lo,) = h.ratioLimits(c.tokenRatioCondition, -141600, 4000);
        assertTrue(lo >= -60063 && lo <= -60061, "a bounds");
        assertTrue(h.conditionMet(c, 0, TickMath.getSqrtRatioAtTick(-60063), -141600, 4000), "a match");
        // (b) g = 0.3, Go lower = 233879
        c.tokenRatioCondition = TokenRatioCondition({lteToken0RatioX64: 0, gteToken0RatioX64: 5534023222112865484});
        (lo,) = h.ratioLimits(c.tokenRatioCondition, -262000, 446400);
        assertTrue(lo >= 233879 && lo <= 233881, "b bounds");
        assertTrue(h.conditionMet(c, 0, TickMath.getSqrtRatioAtTick(233879), -262000, 446400), "b match");
    }

    function test_alwaysTriggered() public view {
        Condition memory c;
        c.tokenRatioCondition = TokenRatioCondition({lteToken0RatioX64: 1 << 64, gteToken0RatioX64: 1 << 64});
        for (int24 t = -600 - 1000; t <= 600 + 1000; t += 7) {
            assertTrue(h.conditionMet(c, 0, TickMath.getSqrtRatioAtTick(t), -600, 600), "always");
        }
    }

    function test_zeroCondition_neverMatches() public view {
        Condition memory c;
        int24[4] memory ts = [int24(-5000), -1, 0, 7000];
        for (uint256 i; i < 4; i++) {
            assertFalse(h.conditionMet(c, 1 << 96, TickMath.getSqrtRatioAtTick(ts[i]), -600, 600));
        }
    }

    function test_invalidRef_noMatchNoRevert() public view {
        uint256[3] memory refs = [uint256(0), TickMath.MAX_SQRT_RATIO, (1 << 160) - 1];
        Condition memory c;
        c.tickOffsetCondition = TickOffsetCondition({gteTickOffset: 1, lteTickOffset: 1});
        for (uint256 i; i < 3; i++) {
            (bool ok,,) = h.tickLimits(refs[i], c.tickOffsetCondition);
            assertFalse(ok);
            assertFalse(h.conditionMet(c, refs[i], TickMath.getSqrtRatioAtTick(5000), -600, 600), "tick");
            // ratio still decides
            c.tokenRatioCondition = TokenRatioCondition({lteToken0RatioX64: 1 << 62, gteToken0RatioX64: 3 << 62});
            assertTrue(h.conditionMet(c, refs[i], TickMath.getSqrtRatioAtTick(5000), -600, 600), "ratio");
            c.tokenRatioCondition = TokenRatioCondition(0, 0);
        }
        // price offsets: refs 0 and >= 2^160 are invalid (no match, no revert)
        c.priceOffsetCondition =
            PriceOffsetCondition({baseToken: 1, gteOffsetSqrtPriceX96: 5, lteOffsetSqrtPriceX96: 5});
        assertFalse(h.conditionMet(c, 0, TickMath.getSqrtRatioAtTick(5000), -600, 600), "price ref 0");
        assertFalse(h.conditionMet(c, 1 << 160, TickMath.getSqrtRatioAtTick(5000), -600, 600), "price ref 2^160");
        (bool pok,,) = h.priceLimits(0, c.priceOffsetCondition);
        assertFalse(pok);
        (pok,,) = h.priceLimits(1 << 160, c.priceOffsetCondition);
        assertFalse(pok);
    }

    function test_rangeOrder() public view {
        assertFalse(h.rangeOrderMet(true, -600, 600, TickMath.getSqrtRatioAtTick(600)));
        assertTrue(h.rangeOrderMet(true, -600, 600, TickMath.getSqrtRatioAtTick(601)));
        assertFalse(h.rangeOrderMet(false, -600, 600, TickMath.getSqrtRatioAtTick(-600)));
        assertTrue(h.rangeOrderMet(false, -600, 600, TickMath.getSqrtRatioAtTick(-601)));
    }

    // ---- exact square roots ----

    /// @dev 512-bit product a*b as (hi, lo).
    function _mul(uint256 a, uint256 b) internal pure returns (uint256 hi, uint256 lo) {
        unchecked {
            uint256 mm = mulmod(a, b, type(uint256).max);
            lo = a * b;
            hi = mm - lo - (mm < lo ? 1 : 0);
        }
    }

    function _add(uint256 h1, uint256 l1, uint256 h2, uint256 l2) internal pure returns (uint256 hi, uint256 lo) {
        unchecked {
            lo = l1 + l2;
            hi = h1 + h2 + (lo < l1 ? 1 : 0);
        }
    }

    function _le(uint256 h1, uint256 l1, uint256 h2, uint256 l2) internal pure returns (bool) {
        return h1 < h2 || (h1 == h2 && l1 <= l2);
    }

    /// @dev r^2 <= x < (r+1)^2
    function _assertFloorSqrt(uint256 r, uint256 xh, uint256 xl) internal pure {
        (uint256 rh, uint256 rl) = _mul(r, r);
        assertTrue(_le(rh, rl, xh, xl), "r^2 <= x");
        (uint256 nh, uint256 nl) = _mul(r + 1, r + 1);
        assertTrue(!_le(nh, nl, xh, xl), "x < (r+1)^2");
    }

    function testFuzz_hypot_exact(uint192 a, uint256 b) public view {
        uint256 r = h.hypot(a, b);
        if (r == type(uint256).max) return;
        (uint256 ah, uint256 al) = _mul(a, a);
        (uint256 bh, uint256 bl) = _mul(b, b);
        (uint256 xh, uint256 xl) = _add(ah, al, bh, bl);
        _assertFloorSqrt(r, xh, xl);
    }

    /// @dev b bounded below 2^192 so the hypot result is not saturated.
    function testFuzz_hypot_exact_bounded(uint192 a, uint192 b) public view {
        _checkHypot(a, b);
    }

    function _checkHypot(uint256 a, uint256 b) internal view {
        uint256 r = h.hypot(a, b);
        assertTrue(r != type(uint256).max, "not saturated");
        (uint256 ah, uint256 al) = _mul(a, a);
        (uint256 bh, uint256 bl) = _mul(b, b);
        (uint256 xh, uint256 xl) = _add(ah, al, bh, bl);
        _assertFloorSqrt(r, xh, xl);
    }

    /// @dev b strictly below a: the non-zero branch is always exercised.
    function testFuzz_sqrtDiff_exact_belowA(uint192 a, uint256 b) public view {
        vm.assume(a > 0);
        _checkSqrtDiff(a, bound(b, 0, uint256(a) - 1));
    }

    /// @dev b within 2^64 below a (the slow case for a naive Newton start).
    function testFuzz_sqrtDiff_exact_nearA(uint192 a, uint64 d) public view {
        vm.assume(a > 0);
        _checkSqrtDiff(a, uint256(a) - bound(d, 1, a < type(uint64).max ? a : type(uint64).max));
    }

    function _checkSqrtDiff(uint256 a, uint256 b) internal view {
        uint256 r = h.sqrtDiff(a, b);
        (uint256 ah, uint256 al) = _mul(a, a);
        (uint256 bh, uint256 bl) = _mul(b, b);
        uint256 xl;
        uint256 xh;
        unchecked {
            xl = al - bl;
            xh = ah - bh - (al < bl ? 1 : 0);
        }
        _assertFloorSqrt(r, xh, xl);
    }

    /// @dev b ~ a used to take ~100 Newton iterations (52k gas at 2^96, 99k at 2^192).
    function test_sqrtDiff_nearEqual_isCheap() public view {
        uint256[3] memory as_ = [uint256(1 << 96), uint256(1 << 160), uint256(1 << 192)];
        for (uint256 i; i < 3; ++i) {
            uint256 a = as_[i];
            uint256 g = gasleft();
            uint256 r = h.sqrtDiff(a, a - 1);
            g -= gasleft();
            assertLt(g, 15_000, "sqrtDiff(a, a-1) gas");
            _checkSqrtDiff(a, a - 1);
            assertGt(r, 0);
        }
    }

    function testFuzz_sqrtDiff_exact(uint192 a, uint256 b) public view {
        uint256 r = h.sqrtDiff(a, b);
        if (r == type(uint256).max) return;
        if (b >= a) {
            assertEq(r, 0);
            return;
        }
        (uint256 ah, uint256 al) = _mul(a, a);
        (uint256 bh, uint256 bl) = _mul(b, b);
        // a^2 - b^2 (a^2 > b^2 here)
        uint256 xl;
        uint256 xh;
        unchecked {
            xl = al - bl;
            xh = ah - bh - (al < bl ? 1 : 0);
        }
        _assertFloorSqrt(r, xh, xl);
    }

    function test_sqrt_knownValues() public view {
        assertEq(h.hypot(3, 4), 5);
        assertEq(h.hypot(0, 0), 0);
        assertEq(h.sqrtDiff(5, 3), 4);
        assertEq(h.sqrtDiff(3, 5), 0);
        assertEq(h.hypot(1 << 254, 0), 1 << 254);
        assertEq(h.hypot(type(uint256).max, 1), type(uint256).max);
        assertEq(h.hypot(1 << 255, 0), type(uint256).max);
    }
}
