// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.0;

import {IAccessManager} from "../src/router/access/IAccessManager.sol";

/// @notice The OZ `Multicall` entry point of the AccessManager, which the ported `IAccessManager` (kept identical to
/// OZ v5.3.0) does not declare. Used by the deploy script's Safe batch and its tests.
interface IAccessManagerMulticall is IAccessManager {
    function multicall(bytes[] calldata data) external returns (bytes[] memory results);
}
