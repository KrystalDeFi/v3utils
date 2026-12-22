// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.0;
pragma abicoder v2;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {TickMath} from "v3-core/libraries/TickMath.sol";
import {Condition, TickOffsetCondition, PriceOffsetCondition, TokenRatioCondition} from "../order/OrderV6.sol";

/// @notice On-chain mirror of the lp-auto-txn matcher's trigger conditions (triggerer/matcher.go):
/// getTickLimit, getPriceLimit (+ reversePrice), getRatioTickLimit, ratioMatch and rangeOrderMatch.
/// tick_offset and price_offset are exact; token_ratio is computed in integers: never stricter than Go and at
/// most 2 ticks more lenient (float rounding of Go's 1-g and int32 truncation).
/// None of the functions revert for a price in [MIN_SQRT_RATIO, MAX_SQRT_RATIO) or for any offsets.
library TriggerCheck {
    uint256 private constant MAX = type(uint256).max;
    uint256 private constant TWO_POW_192 = 1 << 192;
    /// @dev Ratio X64 values are clamped to +-2^96 before multiplying by the tick width, so the product cannot
    /// overflow. Clamping is decision-neutral: the resulting limit is already far outside the int24 tick range.
    /// @dev 2^-24 tick in X64 fixed point, added toward triggering on both sides (see ratioLimits).
    int256 private constant GUARD = 1 << 40;
    int256 private constant RATIO_CLAMP = 1 << 96;

    // ---------------------------------------------------------------- tick offset

    /// @return ok false when `ref` is outside [MIN_SQRT_RATIO, MAX_SQRT_RATIO) (Go: tick error, no match).
    /// A disabled side (offset 0) is type(int256).max (gte) / type(int256).min (lte).
    function tickLimits(uint256 ref, TickOffsetCondition memory c)
        internal
        pure
        returns (bool ok, int256 gteTick, int256 lteTick)
    {
        if (ref < TickMath.MIN_SQRT_RATIO || ref >= TickMath.MAX_SQRT_RATIO) return (false, 0, 0);
        int256 t = TickMath.getTickAtSqrtRatio(uint160(ref));
        gteTick = c.gteTickOffset == 0 ? type(int256).max : t + int256(uint256(c.gteTickOffset));
        lteTick = c.lteTickOffset == 0 ? type(int256).min : t - int256(uint256(c.lteTickOffset));
        ok = true;
    }

    // --------------------------------------------------------------- price offset

    /// @return ok false when `ref == 0 || ref >= 2^160`.
    /// @return upper trigger when the pool price is strictly above; MAX when the gte side is disabled
    /// @return lower trigger when the pool price is strictly below; 0 when the lte side is disabled
    function priceLimits(uint256 ref, PriceOffsetCondition memory c)
        internal
        pure
        returns (bool ok, uint256 upper, uint256 lower)
    {
        if (ref == 0 || ref >= (1 << 160)) return (false, 0, 0);
        // The condition's price is token0-based; for a token1 base work on the reciprocal price.
        uint256 p = c.baseToken == 1 ? TWO_POW_192 / ref : ref;
        upper = c.gteOffsetSqrtPriceX96 == 0 ? MAX : hypot(p, c.gteOffsetSqrtPriceX96);
        lower = c.lteOffsetSqrtPriceX96 == 0 ? 0 : sqrtDiff(p, c.lteOffsetSqrtPriceX96);
        if (c.baseToken == 1) (upper, lower) = (_reverse(lower), _reverse(upper));
        ok = true;
    }

    /// @dev Go reversePrice: 0 and MAX swap with each other, everything else is 2^192 / x.
    function _reverse(uint256 x) private pure returns (uint256) {
        if (x == 0 || x == MAX) return MAX - x;
        return TWO_POW_192 / x;
    }

    // ----------------------------------------------------------------- token ratio

    /// @return lower trigger when tick <= lower; type(int256).min when the gte side is disabled (ratio 0)
    /// @return upper trigger when tick >= upper; type(int256).max when the lte side is disabled (ratio 0)
    /// upper = floor(tickUpper - lte*w/2^64), lower = ceil(tickLower + (2^64 - gte)*w/2^64), w = tickUpper-tickLower.
    /// The 2^-24 tick guard absorbs Go's float rounding of (1 - g) plus int32 truncation, so the result is never
    /// stricter than Go and at most 2 ticks more lenient.
    function ratioLimits(TokenRatioCondition memory c, int24 tickLower, int24 tickUpper)
        internal
        pure
        returns (int256 lower, int256 upper)
    {
        lower = type(int256).min;
        upper = type(int256).max;
        int256 w = int256(tickUpper) - int256(tickLower);
        if (c.lteToken0RatioX64 != 0) {
            // floor(tu - x) = tu - ceil(x)
            upper = int256(tickUpper) - _ceilDiv64(_clamp(c.lteToken0RatioX64) * w + GUARD);
        }
        if (c.gteToken0RatioX64 != 0) {
            lower = int256(tickLower) + _ceilDiv64((int256(1 << 64) - _clamp(c.gteToken0RatioX64)) * w + GUARD);
        }
    }

    function _clamp(int256 x) private pure returns (int256) {
        return x > RATIO_CLAMP ? RATIO_CLAMP : (x < -RATIO_CLAMP ? -RATIO_CLAMP : x);
    }

    /// @dev ceil(n / 2^64) for signed n (arithmetic shift floors; add the remainder bit).
    function _ceilDiv64(int256 n) private pure returns (int256) {
        return (n >> 64) + (n & int256(uint256(type(uint64).max)) == 0 ? int256(0) : int256(1));
    }

    // ------------------------------------------------------------------ evaluation

    /// @notice True when any of the price / tick / ratio sub-conditions matches, whatever `_type` says (as Go).
    /// @param ref the already-resolved reference sqrtPriceX96 (0 or out of range = no reference)
    function conditionMet(Condition memory c, uint256 ref, uint160 sqrtPriceX96, int24 tickLower, int24 tickUpper)
        internal
        pure
        returns (bool)
    {
        int256 tick = TickMath.getTickAtSqrtRatio(sqrtPriceX96);

        (bool ok, uint256 upper, uint256 lower) = priceLimits(ref, c.priceOffsetCondition);
        if (ok && (sqrtPriceX96 > upper || sqrtPriceX96 < lower)) return true;

        int256 gteTick;
        int256 lteTick;
        (ok, gteTick, lteTick) = tickLimits(ref, c.tickOffsetCondition);
        if (ok && (tick > gteTick || tick < lteTick)) return true;

        (int256 lo, int256 up) = ratioLimits(c.tokenRatioCondition, tickLower, tickUpper);
        // Go: no match only while lower < tick < upper.
        return !(lo < tick && tick < up);
    }

    function rangeOrderMet(bool zeroToOne, int24 tickLower, int24 tickUpper, uint160 sqrtPriceX96)
        internal
        pure
        returns (bool)
    {
        int24 tick = TickMath.getTickAtSqrtRatio(sqrtPriceX96);
        return zeroToOne ? tick > tickUpper : tick < tickLower;
    }

    // ------------------------------------------------------------- square roots

    /// @notice floor(sqrt(a^2 + b^2)). Exact when the result is below 2^255, else type(uint256).max.
    /// Valid prices are < 2^160, so saturation never changes a comparison.
    function hypot(uint256 a, uint256 b) internal pure returns (uint256) {
        if (a >= (1 << 255) || b >= (1 << 255)) return MAX;
        if (a == 0 && b == 0) return 0;
        // a + b >= sqrt(a^2 + b^2): a valid Newton start from above.
        return _isqrt(a, a, b, b, a + b);
    }

    /// @notice floor(sqrt(max(a^2 - b^2, 0))). Exact for a < 2^255 (the result is <= a); saturates above that.
    function sqrtDiff(uint256 a, uint256 b) internal pure returns (uint256) {
        if (a >= (1 << 255)) return MAX;
        if (b >= a) return 0;
        // a^2 - b^2 = (a - b)(a + b). Start Newton at ceilSqrt(a - b) * ceilSqrt(a + b) >= sqrt((a - b)(a + b)):
        // far closer than `a` when b ~ a (Newton from `a` took ~100 iterations at b = a - 1). The product is
        // below 2^256: a - b < 2^255 and a + b < 2^256 give factors below 2^127.5 + 1 and 2^128.
        uint256 r0 = Math.sqrt(a - b, Math.Rounding.Up) * Math.sqrt(a + b, Math.Rounding.Up);
        return _isqrt(a - b, a + b, 0, 0, r0);
    }

    /// @dev floor(sqrt(p1*q1 + p2*q2)) with the 512-bit sum never materialised.
    /// Integer Newton: r' = floor((r + floor(x / r)) / 2), started at r0 >= floor(sqrt(x)); the sequence
    /// decreases monotonically until r' >= r, and r is then floor(sqrt(x)). x / r is computed per product with
    /// mulDiv (512-bit intermediate) and the two remainders are carried: floor(x/r) = d1 + d2 + floor((m1+m2)/r).
    /// Since r >= floor(sqrt(x)), x / r <= r < 2^256, so mulDiv never overflows. Requires r0 > 0.
    function _isqrt(uint256 p1, uint256 q1, uint256 p2, uint256 q2, uint256 r0) private pure returns (uint256 r) {
        r = r0;
        while (true) {
            uint256 d = Math.mulDiv(p1, q1, r) + Math.mulDiv(p2, q2, r);
            // remainders are each < r <= 2^256 - 1 but their sum may exceed 2^256, so add in two steps
            uint256 m1 = mulmod(p1, q1, r);
            uint256 m2 = mulmod(p2, q2, r);
            d += m1 >= r - m2 ? 1 : 0; // m1 + m2 >= r (and < 2r), without overflow
            // (r + d) / 2 without overflow
            uint256 next = (r >> 1) + (d >> 1) + (r & d & 1);
            if (next >= r) break;
            r = next;
        }
        if (r >= (1 << 255)) return MAX;
    }
}
