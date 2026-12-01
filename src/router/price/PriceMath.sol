// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.0;

import {TickMath} from "v3-core/libraries/TickMath.sol";
import {OracleLibrary} from "v3-periphery/libraries/OracleLibrary.sol";
import {LiquidityAmounts} from "v3-periphery/libraries/LiquidityAmounts.sol";
import {IRouterErrors} from "../IRouterErrors.sol";

/// @notice Pure price math for the price guard: TWAP quotes and a position's token amounts at a fair tick.
library PriceMath {
    /// @notice `amount` of `base` valued in `quote_` at `tick` (the pool's token1/token0 price tick).
    /// @dev Reverts `AmountTooLarge` above `type(uint128).max`; the same token quotes to itself.
    function quote(int24 tick, uint256 amount, address base, address quote_) internal pure returns (uint256) {
        if (base == quote_) return amount;
        if (amount > type(uint128).max) revert IRouterErrors.AmountTooLarge();
        return OracleLibrary.getQuoteAtTick(tick, uint128(amount), base, quote_);
    }

    /// @notice The token amounts `liquidity` over [`tickLower`, `tickUpper`) holds at the price of `fairTick`.
    /// @dev Out of range at the fair price the amounts clamp to a single token; nothing reverts for valid ticks.
    function amountsAt(int24 fairTick, int24 tickLower, int24 tickUpper, uint128 liquidity)
        internal
        pure
        returns (uint256 amount0, uint256 amount1)
    {
        return LiquidityAmounts.getAmountsForLiquidity(
            TickMath.getSqrtRatioAtTick(fairTick),
            TickMath.getSqrtRatioAtTick(tickLower),
            TickMath.getSqrtRatioAtTick(tickUpper),
            liquidity
        );
    }
}
