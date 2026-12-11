// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.0;

/// @notice What the router hands the guard for one automated run. The router resolves every pool and adapter (from
/// the registered NFPMs' factories); the guard never derives one from caller-chosen addresses.
struct GuardRequest {
    address account;
    address feeTaker;
    address weth;
    uint8 nativeMode;
    uint256 nativeScale;
    address nfpm;
    uint256 tokenId;
    address adapter;
    address positionPool;
    /// @dev Aligned with `order.priceRefs`.
    address[] refAdapters;
    address[] refPools;
}

/// @notice What the flow reported during one automated run (`FlowReport`), passed to `check`.
struct FlowReports {
    /// @dev What the position earned (trading fees collected, farm emissions paid), gross of fees: value in.
    address[] earnedTokens;
    uint256[] earnedAmounts;
    /// @dev Fees sent to the fee taker: its balance gain counts as value out only up to these.
    address[] feeTokens;
    uint256[] feeAmounts;
    /// @dev What the flow paid the account: its balance gain counts as value out only up to these.
    address[] paidTokens;
    uint256[] paidAmounts;
}

/// @notice Stateless price guard, called by STATICCALL only: `snapshot` before a flow, `check` after it.
interface IPriceGuard {
    error PriceDeviation(address pool);
    error ValueLoss(uint256 valueIn, uint256 valueOut);
    /// @dev The order or request differs from the one the snapshot saw, or does not match its own position.
    error GuardMismatch();
    /// @dev A price ref that does not pair its token with the position's token0 or token1.
    error InvalidPriceRef();
    /// @dev An exit, range order or harvest to one token paid the account more value in its other tokens than the
    /// signed slippage allows: the swaps did not convert what they had to.
    error NotConverted(uint256 valueIn, uint256 unconverted);
    /// @dev A rebalance put less value into the new position than the signed slippage allows: the rest went to the
    /// wallet instead of being re-deposited.
    error ShortRedeposit(uint256 base, uint256 redeposited);

    function maxDeviationTicks() external view returns (int24);

    /// @notice Spot gate and the pre-run state; the result is passed back to `check`.
    function snapshot(GuardRequest calldata r, bytes calldata order) external view returns (bytes memory pre);

    /// @notice Whole-action value check at the pre-run TWAP prices; returns the values (in position token1). The
    /// account's and the fee taker's balance gains count as value out only up to what the flow reported paying each
    /// (`rep.paid*`, `rep.fee*`), so a gain from anything else (a payout triggered mid-run) is not credited.
    function check(
        GuardRequest calldata r,
        bytes calldata order,
        bytes calldata pre,
        uint256 mintedTokenId,
        FlowReports calldata rep
    ) external view returns (uint256 valueIn, uint256 valueOut);
}
