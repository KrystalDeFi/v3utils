// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.0;

import {Position} from "../../../src/router/RouterTypes.sol";

/// @dev Settable `poolTicks` per pool and `positionView` per token id, for `PriceGuard` unit tests.
contract MockPriceAdapter {
    struct Ticks {
        int24 spot;
        int24 twap;
    }

    mapping(address => Ticks) public ticks;
    mapping(uint256 => Position) internal positions;
    mapping(uint256 => bool) public burned;

    function setTicks(address pool, int24 spot, int24 twap) external {
        ticks[pool] = Ticks(spot, twap);
    }

    function setPosition(uint256 id, Position memory p) external {
        positions[id] = p;
        burned[id] = false;
    }

    function setBurned(uint256 id) external {
        burned[id] = true;
    }

    function poolTicks(address pool) external view returns (int24, int24) {
        Ticks memory t = ticks[pool];
        return (t.spot, t.twap);
    }

    function positionView(address, uint256 id) external view returns (Position memory) {
        require(!burned[id], "burned");
        return positions[id];
    }
}
