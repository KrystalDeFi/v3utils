// SPDX-License-Identifier: MIT
pragma solidity ^0.8.0;

/// @notice Role ids and deterministic-deployment constants for the router's AccessManager.
library RouterAccess {
    uint64 internal constant ADMIN_ROLE = 0;
    uint64 internal constant V3_ROUTER_OPERATOR = 1;
    uint64 internal constant WITHDRAWER = 2;

    string internal constant V3_ROUTER_OPERATOR_LABEL = "V3_ROUTER_OPERATOR";
    string internal constant WITHDRAWER_LABEL = "WITHDRAWER";

    bytes32 internal constant MANAGER_SALT = keccak256("krystal.access-manager.v1");
    address internal constant CREATE2_FACTORY = 0x4e59b44847b379578588920cA78FbF26c0B4956C;
    address internal constant SAFE = 0x9A99252A76f7B40Cbf2002a8dB2977C85fA306DF;
    address internal constant EXPECTED_MANAGER = 0x5df2EeEE155dFC5A81600e1B9f4C7583f2409257;

    /// @notice CREATE2 address of the AccessManager built from `creationCode` + abi.encode(admin).
    function managerAddress(bytes memory creationCode, address admin) internal pure returns (address) {
        bytes32 h = keccak256(abi.encodePacked(creationCode, abi.encode(admin)));
        return address(uint160(uint256(keccak256(abi.encodePacked(bytes1(0xff), CREATE2_FACTORY, MANAGER_SALT, h)))));
    }
}
