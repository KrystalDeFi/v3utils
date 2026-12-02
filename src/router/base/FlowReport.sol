// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.0;

import {RouterStorage} from "../RouterStorage.sol";

/// @notice How a flow tells the router what the position earned during an automated run (trading fees collected,
/// farm emissions paid), so the price guard counts them as value in. Only `executeAutomation` records; a user
/// `execute` leaves nothing behind.
library FlowReport {
    /// @dev Appends `(token, amount)` to the router's earnings list while an automated run is in flight, when
    /// `amount` is not zero. Reports gross amounts, before any fee; nothing else reports (no double count).
    function earned(address token, uint256 amount) internal {
        RouterStorage.Layout storage s = RouterStorage.layout();
        if (s.automationAccount == address(0) || amount == 0) return;
        s.earnedTokens.push(token);
        s.earnedAmounts.push(amount);
    }

    /// @dev Appends `(token, amount)` to the router's fee list while an automated run is in flight, when `amount` is
    /// not zero. Called where a fee is actually sent to the fee taker; the price guard credits the fee taker only up
    /// to what is reported here, so anything else that reaches it counts as a loss.
    function fee(address token, uint256 amount) internal {
        RouterStorage.Layout storage s = RouterStorage.layout();
        if (s.automationAccount == address(0) || amount == 0) return;
        s.feeTokens.push(token);
        s.feeAmounts.push(amount);
    }
}
