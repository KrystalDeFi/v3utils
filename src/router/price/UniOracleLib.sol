// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.0;

import {IRouterErrors} from "../IRouterErrors.sol";
import {PriceConstants} from "./PriceConstants.sol";

/// @notice Oracle reads and growth for Uniswap-v3-style pools (Uni v3, Pancake v3, Slipstream, Ramses). Everything is
/// read by raw `staticcall`, decoding only the words needed, because the `slot0` layout differs after word 4 across
/// forks (Uni `uint8 feeProtocol`, Pancake `uint32`, Slipstream none).
/// @dev `observations(uint256)` is `(uint32 blockTimestamp, int56, uint160, bool initialized)` on Uni, Slipstream and
/// Ramses alike (confirmed on the Ramses HyperEVM fork); only words 0 and 3 are used.
library UniOracleLib {
    bytes4 private constant SLOT0 = 0x3850c7bd; // slot0()
    bytes4 private constant OBSERVE = 0x883bdbfd; // observe(uint32[])
    bytes4 private constant OBSERVATIONS = 0x252c09d7; // observations(uint256)
    bytes4 private constant INCREASE = 0x32148f67; // increaseObservationCardinalityNext(uint16)
    /// @dev Most slots one call adds to the ring (each is a cold SSTORE, about 22k gas: about 450k in all), so the
    /// best-effort bump of a user action fits any block limit (HyperEVM small blocks: 2M) and never runs the action
    /// out of gas; later calls continue the growth.
    uint16 internal constant MAX_GROWTH_PER_CALL = 20;

    /// @notice Makes the pool keep enough history for a TWAP and reports whether one is available now.
    /// @dev Spec 6.2. Below `target` the pool's cardinality is raised to it. At or above it, when the window is not
    /// served and the ring is full (cardinality has caught up with next) with an initialized oldest slot younger than
    /// the window, the ring is too short for the pool's traffic: grow to `min(2 x next, 4 x target)`. A ring still
    /// filling, or a pool with no recent trades, is left alone. Either growth adds at most `MAX_GROWTH_PER_CALL`.
    function ensure(address pool, uint16 target) internal returns (bool ready) {
        (, uint16 index, uint16 card, uint16 next) = _slot0(pool);
        if (next < target) {
            _grow(pool, next, target);
        } else {
            (bool served,) = twapOf(pool, OBSERVE);
            if (!served && card >= next && next > 0) {
                (uint32 ts, bool init) = _observation(pool, (uint256(index) + 1) % card);
                if (init && block.timestamp - ts < PriceConstants.TWAP_WINDOW) {
                    uint256 grown = uint256(next) * 2;
                    uint256 cap = uint256(target) * 4;
                    if (grown > cap) grown = cap;
                    if (grown > type(uint16).max) grown = type(uint16).max;
                    if (grown > next) _grow(pool, next, uint16(grown));
                }
            }
        }
        (ready,) = twapOf(pool, OBSERVE);
    }

    /// @notice The pool's current tick and its 60 s arithmetic-mean tick (rounded toward -infinity). Reverts
    /// `TwapUnavailable(pool)` when the pool cannot serve the window.
    function ticks(address pool) internal view returns (int24 spot, int24 twap) {
        (spot,,,) = _slot0(pool);
        bool ok;
        (ok, twap) = twapOf(pool, OBSERVE);
        if (!ok) revert IRouterErrors.TwapUnavailable(pool);
    }

    /// @notice Calls `selector([60, 0])` on `oracle` and returns the mean tick of the first returned array (the tick
    /// cumulatives). `ok` is false, never a revert, when the call fails or returns an unexpected layout.
    function twapOf(address oracle, bytes4 selector) internal view returns (bool ok, int24 twap) {
        uint32[] memory ago = new uint32[](2);
        ago[0] = PriceConstants.TWAP_WINDOW;
        (bool success, bytes memory ret) = oracle.staticcall(abi.encodeWithSelector(selector, ago));
        if (!success) return (false, 0);
        uint256 n = ret.length;
        if (n < 0x40) return (false, 0);
        uint256 off;
        assembly {
            off := mload(add(ret, 0x20))
        }
        if (off > n || n - off < 0x60) return (false, 0);
        uint256 len;
        int256 c0;
        int256 c1;
        assembly {
            let p := add(add(ret, 0x20), off)
            len := mload(p)
            c0 := mload(add(p, 0x20))
            c1 := mload(add(p, 0x40))
        }
        if (len != 2) return (false, 0);
        int256 d = c1 - c0;
        int256 q = d / int256(uint256(PriceConstants.TWAP_WINDOW));
        if (d < 0 && d % int256(uint256(PriceConstants.TWAP_WINDOW)) != 0) q--;
        if (q < type(int24).min || q > type(int24).max) return (false, 0);
        return (true, int24(q));
    }

    function _slot0(address pool) private view returns (int24 tick, uint16 index, uint16 card, uint16 next) {
        (bool ok, bytes memory ret) = pool.staticcall(abi.encodeWithSelector(SLOT0));
        if (!ok || ret.length < 0xa0) revert IRouterErrors.TwapUnavailable(pool);
        (, tick, index, card, next) = abi.decode(ret, (uint160, int24, uint16, uint16, uint16));
    }

    function _observation(address pool, uint256 i) private view returns (uint32 ts, bool init) {
        (bool ok, bytes memory ret) = pool.staticcall(abi.encodeWithSelector(OBSERVATIONS, i));
        if (!ok || ret.length < 0x80) return (0, false);
        (ts,,, init) = abi.decode(ret, (uint32, int56, uint160, bool));
    }

    function _grow(address pool, uint16 next, uint16 to) private {
        if (uint256(to) > uint256(next) + MAX_GROWTH_PER_CALL) to = next + MAX_GROWTH_PER_CALL;
        (bool ok,) = pool.call(abi.encodeWithSelector(INCREASE, to));
        if (!ok) revert IRouterErrors.TwapUnavailable(pool);
    }
}
