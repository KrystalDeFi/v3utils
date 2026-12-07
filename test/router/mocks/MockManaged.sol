// SPDX-License-Identifier: MIT
pragma solidity 0.8.15;

import {AccessManaged} from "../../../src/router/access/AccessManaged.sol";

contract MockManaged is AccessManaged {
    uint256 public counter;

    function initAuthority(address a) external {
        _setAuthority(a);
    }

    function restrictedPing() external restricted {
        counter++;
    }

    function restrictedPingWithArg(uint256) external restricted {
        counter++;
    }
}
