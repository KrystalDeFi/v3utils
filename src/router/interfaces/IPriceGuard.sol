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

/// @notice Stateless price guard, called by STATICCALL only: `snapshot` before a flow, `check` after it.
interface IPriceGuard {
    error PriceDeviation(address pool);
    error SlippageTooHigh();
    error ValueLoss(uint256 valueIn, uint256 valueOut);
    /// @dev The order or request differs from the one the snapshot saw, or does not match its own position.
    error GuardMismatch();
    /// @dev A price ref that does not pair its token with the position's token0 or token1.
    error InvalidPriceRef();

    function maxDeviationTicks() external view returns (int24);

    function maxSlippageX64() external view returns (uint64);

    /// @notice Spot gate, slippage cap and the pre-run state; the result is passed back to `check`.
    function snapshot(GuardRequest calldata r, bytes calldata order) external view returns (bytes memory pre);

    /// @notice Whole-action value check at the pre-run TWAP prices; returns the values (in position token1). The fee
    /// taker's balance gain counts as value out only up to the fees the flow reported (`feeTokens`/`feeAmounts`).
    function check(
        GuardRequest calldata r,
        bytes calldata order,
        bytes calldata pre,
        uint256 mintedTokenId,
        address[] calldata earnedTokens,
        uint256[] calldata earnedAmounts,
        address[] calldata feeTokens,
        uint256[] calldata feeAmounts
    ) external view returns (uint256 valueIn, uint256 valueOut);
}
