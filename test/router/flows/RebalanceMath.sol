// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.0;

import {TickMath} from "v3-core/libraries/TickMath.sol";
import {LiquidityAmounts} from "v3-periphery/libraries/LiquidityAmounts.sol";
import "v3-core/libraries/FullMath.sol";

/// @dev Sizes the swaps of test rebalances and exits as the backend would, so they convert or re-deposit everything.
library RebalanceMath {
    /// @dev What `liquidity` in [lo, hi] holds at `sqrtP` (owed fees not included): what a full decrease pays.
    function principal(uint160 sqrtP, int24 lo, int24 hi, uint128 liquidity) internal pure returns (uint256, uint256) {
        return LiquidityAmounts.getAmountsForLiquidity(
            sqrtP, TickMath.getSqrtRatioAtTick(lo), TickMath.getSqrtRatioAtTick(hi), liquidity
        );
    }

    /// @dev `a0` of token0 in token1 at `sqrtP`.
    function quote0(uint160 sqrtP, uint256 a0) internal pure returns (uint256) {
        return FullMath.mulDiv(FullMath.mulDiv(a0, sqrtP, 1 << 96), sqrtP, 1 << 96);
    }

    /// @dev `a1` of token1 in token0 at `sqrtP`.
    function quote1(uint160 sqrtP, uint256 a1) internal pure returns (uint256) {
        return FullMath.mulDiv(FullMath.mulDiv(a1, 1 << 96, sqrtP), 1 << 96, sqrtP);
    }

    /// @dev The swap at spot that brings (a0, a1) to the ratio [lo, hi] takes at `sqrtP`: its direction and input.
    function balancing(uint160 sqrtP, int24 lo, int24 hi, uint256 a0, uint256 a1)
        internal
        pure
        returns (bool zeroForOne, uint256 amountIn)
    {
        (uint256 u0, uint256 u1) = principal(sqrtP, lo, hi, 1e18);
        uint256 v0 = quote0(sqrtP, a0);
        uint256 w0 = quote0(sqrtP, u0);
        uint256 want0 = FullMath.mulDiv(v0 + a1, w0, w0 + u1); // value, in token1, of the token0 the range takes
        if (v0 > want0) return (true, FullMath.mulDiv(a0, v0 - want0, v0));
        return (false, want0 - v0);
    }
}
