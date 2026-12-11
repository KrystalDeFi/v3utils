// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.0;

import {PoolKey, Position} from "../RouterTypes.sol";

/// @notice Protocol adapter, one per NFPM. Modules DELEGATECALL it (so it runs as the router, on the router's
/// tokens) and pass the NFPM in; an adapter keeps no storage of its own.
/// @dev `mint` and `increase` approve the NFPM for exactly `amount0`/`amount1` and reset the allowance to 0 after.
/// Every function is `payable`: a DELEGATECALL keeps the payable flow's `msg.value`, so a non-payable function's
/// callvalue check would revert every flow that carries native. An adapter never spends `msg.value`.
interface IAdapter {
    /// @notice The position `tokenId` of `nfpm`, decoded into the protocol-neutral `Position`.
    function position(address nfpm, uint256 tokenId) external payable returns (Position memory);

    /// @notice The pool `key` resolves to on `nfpm`'s factory.
    function pool(address nfpm, PoolKey calldata key) external payable returns (address);

    /// @notice The current `(sqrtPriceX96, tick, tickSpacing)` of the pool `key` resolves to.
    function poolState(address nfpm, PoolKey calldata key)
        external
        payable
        returns (uint160 sqrtPriceX96, int24 tick, int24 tickSpacing);

    function mint(
        address nfpm,
        PoolKey calldata key,
        int24 tickLower,
        int24 tickUpper,
        uint256 amount0,
        uint256 amount1,
        address recipient,
        uint256 deadline
    ) external payable returns (uint256 tokenId, uint128 liquidity, uint256 used0, uint256 used1);

    function increase(address nfpm, uint256 tokenId, uint256 amount0, uint256 amount1, uint256 deadline)
        external
        payable
        returns (uint128 liquidity, uint256 used0, uint256 used1);

    /// @notice Removes `liquidity`; the amounts become owed to the position, and `collect` takes them.
    function decrease(
        address nfpm,
        uint256 tokenId,
        uint128 liquidity,
        uint256 amount0Min,
        uint256 amount1Min,
        uint256 deadline
    ) external payable returns (uint256 amount0, uint256 amount1);

    /// @notice Settles what the protocol would pay the NFT's owner on the next liquidity change, while `tokenId` is
    /// still in the account's wallet: called just before the router takes it, so that payment is not the router's.
    function beforeCustody(address nfpm, uint256 tokenId) external payable;

    /// @notice Collects everything owed to the position (principal and fees) to the router.
    function collect(address nfpm, uint256 tokenId) external payable returns (uint256 amount0, uint256 amount1);

    /// @notice Makes the pool `key` resolves to keep enough oracle history for a 60 s TWAP; call by DELEGATECALL.
    /// `ready` is whether the TWAP is served now. Reverts `TwapUnavailable(address(0))` when the pool does not exist.
    function ensureObservations(address nfpm, PoolKey calldata key) external payable returns (address pool, bool ready);

    /// @notice The pool's current tick and its 60 s arithmetic-mean tick (rounded toward -infinity). A plain view, no
    /// delegatecall: a stateless guard calls it directly. Reverts `TwapUnavailable(pool)` when history is short.
    function poolTicks(address pool) external view returns (int24 spot, int24 twap);

    /// @notice `position` as a plain view, for a stateless guard.
    function positionView(address nfpm, uint256 tokenId) external view returns (Position memory);
}
