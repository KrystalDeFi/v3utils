// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.0;

/// @notice Constants shared by the router, the adapters and the price guard.
library PriceConstants {
    /// @dev Seconds of pool history every automated run is priced at (the TWAP window).
    uint32 internal constant TWAP_WINDOW = 60;
    /// @dev 12 h, lp-auto-txn's `maxTimeBuffer`.
    uint32 internal constant MAX_TIME_BUFFER = 43200;
}
