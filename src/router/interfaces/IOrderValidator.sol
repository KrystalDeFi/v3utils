// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.0;
pragma abicoder v2;

import {PositionView} from "../RouterTypes.sol";

/// @notice Stateless check that an automated action's params stay inside the user's signed v6 order.
/// The router `staticcall`s it from `executeAutomation`; it reverts with one of the errors below on a violation and
/// otherwise returns its selector. The router reads any other answer as no validator, including the empty answer of an
/// address with no code or of a catch-all fallback.
interface IOrderValidator {
    error ActionNotAllowed();
    error WrongTarget();
    error EmptyPosition();
    error FeeAboveSigned();
    error CompoundFeesMismatch();
    error WrongSwapToken();
    error WrongDestToken();
    error NotFullExit();
    error SwapsNotAllowed();
    error RangeMismatch();
    error ConditionNotMet();
    error NoReferencePrice();

    /// @param action `AutoAction` as uint8
    /// @param actionData the flow's params struct, ABI-encoded (`AdjustRangeParams`, `DecreaseAndSwapParams`, ...)
    /// @param order `abi.encode(OrderV6)`
    /// @return magic `IOrderValidator.validate.selector`
    function validate(uint8 action, bytes calldata actionData, bytes calldata order, PositionView calldata v)
        external
        view
        returns (bytes4 magic);
}
