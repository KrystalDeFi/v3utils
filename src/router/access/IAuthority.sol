// SPDX-License-Identifier: MIT
// Ported from OpenZeppelin Contracts v5.3.0 as vendored in v4utils at 441b1c1c (the lib/openzeppelin-contracts commit, between v5.3.0 and v5.4.0) (unchanged except pragma)
// OpenZeppelin Contracts (last updated v5.0.0) (access/manager/IAuthority.sol)

pragma solidity ^0.8.0;

/**
 * @dev Standard interface for permissioning originally defined in Dappsys.
 */
interface IAuthority {
    /**
     * @dev Returns true if the caller can invoke on a target the function identified by a function selector.
     */
    function canCall(address caller, address target, bytes4 selector) external view returns (bool allowed);
}
