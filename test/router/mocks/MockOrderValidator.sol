// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.0;
pragma abicoder v2;

import {PositionView} from "../../../src/router/RouterTypes.sol";

/// @notice Order validator stand-in for router unit tests. The router calls `validate` by `staticcall`, so the mock
/// cannot record what it receives; instead a test arms an expectation (`expect`) and the mock reverts `Mismatch` when
/// the call differs, or `Rejected(code)` when told to reject. With nothing armed it accepts everything.
contract MockOrderValidator {
    error Rejected(uint256 code);
    error Mismatch(string field);

    bool public reject;
    uint256 public rejectCode;
    bool public armed;
    uint8 public expAction;
    bytes32 public expActionDataHash;
    bytes32 public expOrderHash;
    bytes32 public expViewHash;

    function setReject(bool reject_, uint256 code) external {
        reject = reject_;
        rejectCode = code;
    }

    function expect(uint8 action, bytes calldata actionData, bytes calldata order, PositionView calldata v) external {
        armed = true;
        expAction = action;
        expActionDataHash = keccak256(actionData);
        expOrderHash = keccak256(order);
        expViewHash = keccak256(abi.encode(v));
    }

    function validate(uint8 action, bytes calldata actionData, bytes calldata order, PositionView calldata v)
        external
        view
        returns (bytes4)
    {
        if (reject) revert Rejected(rejectCode);
        if (!armed) return this.validate.selector;
        if (action != expAction) revert Mismatch("action");
        if (keccak256(actionData) != expActionDataHash) revert Mismatch("actionData");
        if (keccak256(order) != expOrderHash) revert Mismatch("order");
        if (keccak256(abi.encode(v)) != expViewHash) revert Mismatch("view");
        return this.validate.selector;
    }
}
