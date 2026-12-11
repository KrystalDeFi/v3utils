// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.0;

/// @dev A v3-style pool with just the oracle surface and a settable ring, for `UniOracleLib` unit tests.
contract MockOraclePool {
    int24 public tick;
    uint16 public index;
    uint16 public card;
    uint16 public next;
    bool public observeReverts;
    int56 public cum0;
    int56 public cum1;
    uint256 public bumps;
    mapping(uint256 => uint32) public ringTs;
    mapping(uint256 => bool) public ringInit;

    function setState(int24 tick_, uint16 index_, uint16 card_, uint16 next_) external {
        tick = tick_;
        index = index_;
        card = card_;
        next = next_;
    }

    function setObserve(bool reverts, int56 c0, int56 c1) external {
        observeReverts = reverts;
        cum0 = c0;
        cum1 = c1;
    }

    function setSlot(uint256 i, uint32 ts, bool init) external {
        ringTs[i] = ts;
        ringInit[i] = init;
    }

    function slot0() external view returns (uint160, int24, uint16, uint16, uint16, uint8, bool) {
        return (1 << 96, tick, index, card, next, 0, true);
    }

    function observations(uint256 i) external view returns (uint32, int56, uint160, bool) {
        return (ringTs[i], 0, 0, ringInit[i]);
    }

    function observe(uint32[] calldata) external view returns (int56[] memory t, uint160[] memory s) {
        require(!observeReverts, "OLD");
        t = new int56[](2);
        s = new uint160[](2);
        t[0] = cum0;
        t[1] = cum1;
    }

    function increaseObservationCardinalityNext(uint16 n) external {
        if (n > next) next = n;
        bumps++;
    }
}
