// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.0;
pragma abicoder v2;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {TickMath} from "v3-core/libraries/TickMath.sol";
import {OrderV6Enums, TickOffsetAction, PriceOffsetAction, TokenRatioAction} from "../order/OrderV6.sol";

/// @notice Checks that a rebalance's new range [lo, hi) has the shape the user signed, given the current price.
/// The off-chain backend (lp-auto-txn executor/util.go) derives the range from its trigger candle and rounds it
/// outward to the tick spacing, so the check allows that slack instead of requiring an exact match: the width as
/// signed, and the placement as `_placed` says. A signed shape may put the whole range above or below the price
/// (one-sided); that is the user's choice and is accepted.
library RangeCheck {
    int256 private constant MIN_TICK = -887272;
    int256 private constant MAX_TICK = 887272;
    /// @dev How far the price may have moved since the backend computed a PRICE action's range: 5%, as the sqrt-price
    /// factors sqrt(1.05) and sqrt(0.95) in parts per million (rounded outward). Twice the router's 200-tick spot gate,
    /// for the backend's lag from trigger to execution (2026-12-11, lp-auto-txn parity).
    uint256 private constant SQRT_UP_PPM = 1024696;
    uint256 private constant SQRT_DOWN_PPM = 974679;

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
    ) internal pure returns (bool) {
        if (spacing <= 0) return false;
        int256 s = spacing;
        if (lo % spacing != 0 || hi % spacing != 0 || lo >= hi) return false;

        int256 minU = (MIN_TICK / s) * s;
        int256 maxU = (MAX_TICK / s) * s;
        int256 loE;
        int256 hiE;

        if (actionType == OrderV6Enums.ACTION_TICK) {
            if (!_tickOk(t, tick, s, lo, hi)) return false;
            loE = int256(tick) - int256(uint256(t.tickLowerOffset));
            hiE = int256(tick) + int256(uint256(t.tickUpperOffset));
        } else if (actionType == OrderV6Enums.ACTION_RATIO) {
            (loE, hiE) = _expectedRatioRange(r, tick);
            if (!_ratioOk(r, tick, s, lo, hi, loE, hiE)) return false;
        } else if (actionType == OrderV6Enums.ACTION_PRICE) {
            // The expected range already carries its own clamp to [minU, maxU]; a range that merely touches a
            // bound is not exempt from the width rule.
            (loE, hiE) = _expectedPriceRange(p, sqrtPriceX96, s, minU, maxU);
            if (!_priceWidthOk(p, sqrtPriceX96, s, minU, maxU, int256(hi) - int256(lo), hiE - loE)) return false;
        } else {
            return false;
        }
        return _placed(tick, s, minU, maxU, lo, hi, loE, hiE);
    }

    /// @dev The new range must overlap the expected one [loE, hiE) (rounded outward and clamped as the backend
    /// does), and when the expected range holds the current tick, the new one must hold it too (user decision
    /// 2026-11-25: it may sit anywhere around the tick). An expected range wholly above or below the price
    /// (one-sided) may so be off by up to its width either way, the slack for the backend's candle price.
    function _placed(int24 tick, int256 s, int256 minU, int256 maxU, int24 lo, int24 hi, int256 loE, int256 hiE)
        private
        pure
        returns (bool)
    {
        loE = _floor(loE, s);
        hiE = _ceil(hiE, s);
        if (hiE == loE) hiE += s;
        if (loE < minU) loE = minU;
        if (hiE > maxU) hiE = maxU;
        if (lo >= hiE || hi <= loE) return false;
        return tick < loE || tick >= hiE || (lo <= tick && tick < hi);
    }

    /// @dev The backend's RATIO range: `lo = tick - (1 - ratio) * width`, `hi = lo + width`. The ratio is clamped to
    /// +-2^64 (any larger puts the range past the tick bounds anyway), so the product cannot overflow.
    function _expectedRatioRange(TokenRatioAction memory r, int24 tick) private pure returns (int256 loE, int256 hiE) {
        int256 w = int256(uint256(r.tickWidth));
        int256 ratio = r.token0RatioX64;
        if (ratio > int256(1 << 128)) ratio = int256(1 << 128);
        else if (ratio < -int256(1 << 128)) ratio = -int256(1 << 128);
        loE = int256(tick) - w + ((ratio * w) >> 64);
        hiE = loE + w;
    }

    /// Expected range [tick - lowerOffset, tick + upperOffset), rounded outward.
    function _tickOk(TickOffsetAction memory t, int24 tick, int256 s, int24 lo, int24 hi) private pure returns (bool) {
        int256 minU = (MIN_TICK / s) * s;
        int256 maxU = (MAX_TICK / s) * s;
        uint256 allowed = _flags(
            _floor(int256(tick) - int256(uint256(t.tickLowerOffset)), s) <= minU,
            _ceil(int256(tick) + int256(uint256(t.tickUpperOffset)), s) >= maxU
        );
        return _widthOk(
            _base(uint256(t.tickLowerOffset) + uint256(t.tickUpperOffset), s),
            s,
            int256(hi) - int256(lo),
            _flags(lo == minU, hi == maxU),
            allowed
        );
    }

    /// A clamped range may touch a bound that the range could reach: base + s from the tick, or a spacing past the
    /// expected range [loE, hiE).
    function _ratioOk(TokenRatioAction memory r, int24 tick, int256 s, int24 lo, int24 hi, int256 loE, int256 hiE)
        private
        pure
        returns (bool)
    {
        int256 minU = (MIN_TICK / s) * s;
        int256 maxU = (MAX_TICK / s) * s;
        int256 base = _base(r.tickWidth, s);
        uint256 allowed = _flags(
            int256(tick) - base - s <= minU || _floor(loE, s) - s <= minU,
            int256(tick) + base + s >= maxU || _ceil(hiE, s) + s >= maxU
        );
        return _widthOk(base, s, int256(hi) - int256(lo), _flags(lo == minU, hi == maxU), allowed);
    }

    function _flags(bool low, bool high) private pure returns (uint256) {
        return (low ? 1 : 0) | (high ? 2 : 0);
    }

    /// base = max(ceil(w / s) * s, s).
    function _base(uint256 w, int256 s) private pure returns (int256 base) {
        uint256 us = uint256(s);
        base = int256(((w + us - 1) / us) * us);
        if (base < s) base = s;
    }

    /// Outward rounding of an unaligned anchor adds at most one spacing, so width is base or base + s. A narrower
    /// (clamped) range is accepted only if it touches a bound, and only bounds the EXPECTED range also reaches
    /// (`allowed`); `touches` and `allowed` are low/high bit flags.
    function _widthOk(int256 base, int256 s, int256 width, uint256 touches, uint256 allowed)
        private
        pure
        returns (bool)
    {
        if (width == base || width == base + s) return true;
        if (touches == 0 || touches & ~allowed != 0) return false;
        return width < base;
    }

    /// @dev A PRICE action's offsets are absolute price amounts, so its width in ticks changes with the price, and the
    /// backend sized the range at its trigger block's price, not this one. The width may be anything between the
    /// widths expected at the current price moved 5% down and up (the width is monotonic in the price),
    /// plus one spacing per side for rounding. With no drift this is the expected width within 2 spacings.
    function _priceWidthOk(
        PriceOffsetAction memory a,
        uint160 sqrtPriceX96,
        int256 s,
        int256 minU,
        int256 maxU,
        int256 width,
        int256 expected
    ) private pure returns (bool) {
        int256 wMin = expected;
        int256 wMax = expected;
        if (sqrtPriceX96 != 0) {
            int256 up = _widthAt(a, uint256(sqrtPriceX96) * SQRT_UP_PPM / 1e6, s, minU, maxU);
            int256 down = _widthAt(a, uint256(sqrtPriceX96) * SQRT_DOWN_PPM / 1e6, s, minU, maxU);
            if (up < wMin) wMin = up;
            if (down < wMin) wMin = down;
            if (up > wMax) wMax = up;
            if (down > wMax) wMax = down;
        }
        return width >= wMin - 2 * s && width <= wMax + 2 * s;
    }

    function _widthAt(PriceOffsetAction memory a, uint256 sqrtPrice, int256 s, int256 minU, int256 maxU)
        private
        pure
        returns (int256)
    {
        (int256 l, int256 h) = _expectedPriceRange(a, sqrtPrice, s, minU, maxU);
        return h - l;
    }

    /// @dev The backend range for a PRICE action: sqrt(p^2 - lo^2) and sqrt(p^2 + hi^2) in token-0-per-base terms,
    /// converted to ticks, reversed for baseToken 1, rounded outward to spacing and clamped to [minU, maxU].
    function _expectedPriceRange(PriceOffsetAction memory a, uint256 sqrtPriceX96, int256 s, int256 minU, int256 maxU)
        private
        pure
        returns (int256 loE, int256 hiE)
    {
        if (sqrtPriceX96 == 0) return (minU, maxU);
        uint256 p = a.baseToken == 1 ? (uint256(1) << 192) / sqrtPriceX96 : sqrtPriceX96;
        uint256 lowOff = a.lowerOffsetSqrtPriceX96;
        uint256 upOff = a.upperOffsetSqrtPriceX96;

        // Shift by k so (p + max offset) < 2^127 and the squares fit in uint256.
        uint256 top = p + (lowOff > upOff ? lowOff : upOff);
        uint256 k;
        while ((top >> k) >= (uint256(1) << 127)) k++;
        p >>= k;
        lowOff >>= k;
        upOff >>= k;

        int256 tLo = MIN_TICK;
        if (p > lowOff) tLo = _tickOf(Math.sqrt(p * p - lowOff * lowOff) << k);
        int256 tHi = _tickOf(Math.sqrt(p * p + upOff * upOff) << k);

        if (a.baseToken == 1) (tLo, tHi) = (-tHi, -tLo);

        loE = _floor(tLo, s);
        hiE = _ceil(tHi, s);
        if (loE < MIN_TICK) loE = minU;
        if (hiE > MAX_TICK) hiE = maxU;
        if (hiE == loE) hiE += s;
    }

    function _tickOf(uint256 sqrtRatio) private pure returns (int256) {
        if (sqrtRatio < TickMath.MIN_SQRT_RATIO) sqrtRatio = TickMath.MIN_SQRT_RATIO;
        if (sqrtRatio >= TickMath.MAX_SQRT_RATIO) sqrtRatio = TickMath.MAX_SQRT_RATIO - 1;
        return TickMath.getTickAtSqrtRatio(uint160(sqrtRatio));
    }

    function _floor(int256 x, int256 s) private pure returns (int256) {
        int256 r = (x / s) * s;
        return r > x ? r - s : r;
    }

    function _ceil(int256 x, int256 s) private pure returns (int256) {
        int256 r = (x / s) * s;
        return r < x ? r + s : r;
    }
}
