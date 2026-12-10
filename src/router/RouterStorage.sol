// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.0;

/// @notice Router state shared with the modules, adapters and farms it delegatecalls, in one ERC-7201 slot.
/// @dev Append-only: never reorder, retype or remove a field. Router-own state (roles, pause, reentrancy, cancelled and
/// used orders, minNonce, the order validator, position lineage and supersede state) lives in the router's regular storage and is never written by delegatecalled code.
library RouterStorage {
    /// @dev `nativeMode` values.
    uint8 internal constant NATIVE_WRAPPED = 0;
    uint8 internal constant NATIVE_ENSHRINED = 1;

    /// @dev keccak256(abi.encode(uint256(keccak256("krystal.v3utils.router.storage")) - 1)) & ~bytes32(uint256(0xff))
    bytes32 internal constant SLOT = 0x19744948ee10c565edd62fbd8291524ef5cd0cbad04a228710f08bf914160e00;

    /// @custom:storage-location erc7201:krystal.v3utils.router.storage
    struct Layout {
        // ---- config
        address swapRouter;
        address feeTaker;
        /// @dev The token that represents native value on this chain.
        address weth;
        /// @dev NATIVE_WRAPPED (0) or NATIVE_ENSHRINED (1).
        uint8 nativeMode;
        /// @dev Units of native per smallest unit of `weth`: 1 when WRAPPED, 10 ** (18 - decimals) when ENSHRINED.
        uint256 nativeScale;
        /// @dev Keyed by `uint8(FeeType)`.
        mapping(uint8 => uint64) maxFeeX64;
        // ---- registries
        mapping(bytes4 => address) module;
        mapping(address => address) adapter;
        mapping(address => address) farm;
        bool locked;
        // ---- per-call flow state (always cleared before the call returns)
        /// @dev The order's account while `executeAutomation` runs; zero otherwise.
        address automationAccount;
        /// @dev keccak256(abi.encode(nfpm, tokenId)) of the automated position while `executeAutomation` runs.
        bytes32 automationTarget;
        /// @dev keccak256(abi.encode(nfpm, from, tokenId)) of the one NFT the router may receive by safeTransferFrom.
        bytes32 expectedNft;
        // ---- registries (appended)
        /// @dev `executeAutomation`'s action -> flow selector, keyed by `uint8(AutoAction)`; zero means unmapped.
        mapping(uint8 => bytes4) autoSelector;
        // ---- per-call flow state (appended)
        /// @dev The tokenId an `adjustRange` flow minted (under `executeAutomation` or `execute`); the router reads it,
        /// then clears it.
        uint256 mintedTokenId;
        /// @dev What the flow earned under `executeAutomation` (trading fees collected, farm emissions paid), reported
        /// through `FlowReport`; the router passes both to the price guard, then deletes them.
        address[] earnedTokens;
        uint256[] earnedAmounts;
        /// @dev The fees the flow actually sent to the fee taker under `executeAutomation`, reported through
        /// `FlowReport.fee`; the price guard credits the fee taker's balance gain only up to these. Deleted after.
        address[] feeTokens;
        uint256[] feeAmounts;
        /// @dev The pool's sqrtPriceX96 right after the rebalance that minted a position, by
        /// `keccak256(abi.encode(nfpm, mintedTokenId))`; 0 = no record. Written by `AutomationPrice`: after an
        /// automated rebalance (recurring or one-shot, behind the spot-vs-TWAP gate), and after a user's own
        /// `execute(adjustRange)` that the router links into the caller's chain, which nothing checks against the TWAP.
        mapping(bytes32 => uint160) refSqrtPriceX96;
        /// @dev What the flow paid the account under `executeAutomation` (router transfers to it, and farm payouts made
        /// straight to it), reported through `FlowReport.paid`; the price guard credits the account's balance gain
        /// only up to these. Deleted after.
        address[] paidTokens;
        uint256[] paidAmounts;
        // ---- per-call flow state (appended)
        /// @dev The position a user's own `adjustRange` (under `execute`) replaced: `mintedTokenId` came from
        /// `(mintedFromNfpm, mintedFromTokenId)`. The router links the minted position into the caller's chain of it,
        /// then clears all three. Not written under `executeAutomation`, where the router knows the target itself.
        address mintedFromNfpm;
        uint256 mintedFromTokenId;
    }

    function layout() internal pure returns (Layout storage l) {
        bytes32 slot = SLOT;
        assembly {
            l.slot := slot
        }
    }
}
