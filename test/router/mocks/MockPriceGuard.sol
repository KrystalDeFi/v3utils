// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.0;
pragma abicoder v2;

import {GuardRequest, FlowReports} from "../../../src/router/interfaces/IPriceGuard.sol";

/// @notice Price guard stand-in for router unit tests. The router calls it by `staticcall`, so it cannot record what
/// it receives; a test arms an expectation (`expectCheck`) and `check` reverts `Mismatch` when the call differs.
/// `snapshot` returns a value that embeds the request and order hashes, and `check` rejects a different pair with
/// `GuardMismatch`, as the real guard does. Either call can be told to revert with given data.
contract MockPriceGuard {
    error Mismatch(string field);
    error GuardMismatch();

    bytes public snapshotRevert;
    bytes public checkRevert;
    uint256 public valueIn = 1000;
    uint256 public valueOut = 990;
    bool public armed;
    uint256 public expMinted;
    bytes32 public expTokensHash;
    bytes32 public expAmountsHash;
    bytes32 public expFeeTokensHash;
    bytes32 public expFeeAmountsHash;
    bool public feesArmed;
    bytes32 public expPaidTokensHash;
    bytes32 public expPaidAmountsHash;
    bool public paidArmed;

    function setSnapshotRevert(bytes calldata data) external {
        snapshotRevert = data;
    }

    function setCheckRevert(bytes calldata data) external {
        checkRevert = data;
    }

    function setValues(uint256 valueIn_, uint256 valueOut_) external {
        valueIn = valueIn_;
        valueOut = valueOut_;
    }

    function expectCheck(uint256 minted, address[] calldata tokens, uint256[] calldata amounts) external {
        armed = true;
        expMinted = minted;
        expTokensHash = keccak256(abi.encode(tokens));
        expAmountsHash = keccak256(abi.encode(amounts));
    }

    /// @dev Also expects the fees the flow reported (only checked when armed through this).
    function expectFees(address[] calldata tokens, uint256[] calldata amounts) external {
        feesArmed = true;
        expFeeTokensHash = keccak256(abi.encode(tokens));
        expFeeAmountsHash = keccak256(abi.encode(amounts));
    }

    /// @dev Also expects what the flow reported paying the account (only checked when armed through this).
    function expectPaid(address[] calldata tokens, uint256[] calldata amounts) external {
        paidArmed = true;
        expPaidTokensHash = keccak256(abi.encode(tokens));
        expPaidAmountsHash = keccak256(abi.encode(amounts));
    }

    function snapshot(GuardRequest calldata r, bytes calldata order) external view returns (bytes memory) {
        _bubble(snapshotRevert);
        return abi.encode(keccak256(abi.encode(r)), keccak256(order));
    }

    function check(
        GuardRequest calldata r,
        bytes calldata order,
        bytes calldata pre,
        uint256 mintedTokenId,
        FlowReports calldata rep
    ) external view returns (uint256, uint256) {
        _bubble(checkRevert);
        if (keccak256(pre) != keccak256(abi.encode(keccak256(abi.encode(r)), keccak256(order)))) {
            revert GuardMismatch();
        }
        if (armed) {
            if (mintedTokenId != expMinted) revert Mismatch("minted");
            if (keccak256(abi.encode(rep.earnedTokens)) != expTokensHash) revert Mismatch("tokens");
            if (keccak256(abi.encode(rep.earnedAmounts)) != expAmountsHash) revert Mismatch("amounts");
        }
        if (feesArmed) {
            if (keccak256(abi.encode(rep.feeTokens)) != expFeeTokensHash) revert Mismatch("feeTokens");
            if (keccak256(abi.encode(rep.feeAmounts)) != expFeeAmountsHash) revert Mismatch("feeAmounts");
        }
        if (paidArmed) {
            if (keccak256(abi.encode(rep.paidTokens)) != expPaidTokensHash) revert Mismatch("paidTokens");
            if (keccak256(abi.encode(rep.paidAmounts)) != expPaidAmountsHash) revert Mismatch("paidAmounts");
        }
        return (valueIn, valueOut);
    }

    function _bubble(bytes memory data) private pure {
        if (data.length == 0) return;
        assembly {
            revert(add(data, 32), mload(data))
        }
    }
}
