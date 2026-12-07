// SPDX-License-Identifier: MIT
// Ported from OpenZeppelin Contracts v5.3.0 as vendored in v4utils at 441b1c1c (the lib/openzeppelin-contracts commit, between v5.3.0 and v5.4.0) (access/manager/AccessManaged.sol): logic unchanged, storage moved to
// ERC-7201 and the constructor dropped so a proxy/router can set the authority through an initializer.

pragma solidity ^0.8.0;

import {AuthorityUtils} from "./AuthorityUtils.sol";
import {IAccessManager} from "./IAccessManager.sol";
import {IAccessManaged} from "./IAccessManaged.sol";

/// @dev Provides the {restricted} modifier, permissioned by an "authority" (an AccessManager). Has no constructor:
/// the inheriting contract must call `_setAuthority` once. Never use `restricted` on `internal` functions or on
/// `receive()`/`fallback()` (see OZ docs).
abstract contract AccessManaged is IAccessManaged {
    /// @custom:storage-location erc7201:krystal.v3utils.router.access
    struct AccessManagedStorage {
        address authority;
        bool consumingSchedule;
    }

    /// @dev keccak256(abi.encode(uint256(keccak256("krystal.v3utils.router.access")) - 1)) & ~bytes32(uint256(0xff))
    bytes32 internal constant ACCESS_MANAGED_STORAGE_LOCATION =
        0x42e7f8c85b08f07e095f88cdd802fc59b015c39c608d8f7c46d5a2c04c1c8600;

    function _accessManagedStorage() private pure returns (AccessManagedStorage storage $) {
        bytes32 slot = ACCESS_MANAGED_STORAGE_LOCATION;
        assembly {
            $.slot := slot
        }
    }

    modifier restricted() {
        _checkCanCall(msg.sender, msg.data);
        _;
    }

    /// @inheritdoc IAccessManaged
    function authority() public view virtual returns (address) {
        return _accessManagedStorage().authority;
    }

    /// @inheritdoc IAccessManaged
    function setAuthority(address newAuthority) public virtual {
        address caller = msg.sender;
        if (caller != authority()) {
            revert AccessManagedUnauthorized(caller);
        }
        if (newAuthority.code.length == 0) {
            revert AccessManagedInvalidAuthority(newAuthority);
        }
        _setAuthority(newAuthority);
    }

    /// @inheritdoc IAccessManaged
    function isConsumingScheduledOp() public view returns (bytes4) {
        return _accessManagedStorage().consumingSchedule ? this.isConsumingScheduledOp.selector : bytes4(0);
    }

    /// @dev Internal, unrestricted: bypasses the current authority.
    function _setAuthority(address newAuthority) internal virtual {
        _accessManagedStorage().authority = newAuthority;
        emit AuthorityUpdated(newAuthority);
    }

    /// @dev Reverts if the caller may not call the selector in `data`. Panics if calldata is under 4 bytes.
    function _checkCanCall(address caller, bytes calldata data) internal virtual {
        AccessManagedStorage storage $ = _accessManagedStorage();
        (bool immediate, uint32 delay) = AuthorityUtils.canCallWithDelay(
            authority(),
            caller,
            address(this),
            bytes4(data[0:4])
        );
        if (!immediate) {
            if (delay > 0) {
                $.consumingSchedule = true;
                IAccessManager(authority()).consumeScheduledOp(caller, data);
                $.consumingSchedule = false;
            } else {
                revert AccessManagedUnauthorized(caller);
            }
        }
    }
}
