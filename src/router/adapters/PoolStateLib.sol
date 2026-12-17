// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.0;

/// @notice Reads a v3-style pool's current price and tick. `slot0` layouts differ across Uniswap, Pancake (a
/// `uint32 feeProtocol`), Slipstream and Ramses, and Algebra's `globalState` differs again, but all of them start
/// with `(uint160 price, int24 tick)`, so only the first two words of the returned data are decoded.
library PoolStateLib {
    /// @param pool The pool.
    /// @param stateSelector `slot0()` or `globalState()`.
    function read(address pool, bytes4 stateSelector)
        internal
        view
        returns (uint160 sqrtPriceX96, int24 tick, int24 tickSpacing)
    {
        (bool ok, bytes memory ret) = pool.staticcall(abi.encodeWithSelector(stateSelector));
        require(ok && ret.length >= 64, "PoolStateLib: state");
        (sqrtPriceX96, tick) = abi.decode(ret, (uint160, int24));
        (bool ok2, bytes memory ts) = pool.staticcall(abi.encodeWithSignature("tickSpacing()"));
        require(ok2 && ts.length >= 32, "PoolStateLib: tickSpacing");
        tickSpacing = abi.decode(ts, (int24));
    }
}
