# V3UtilsRouter: act on an NFT sent to the router, without approval

Status: approved and implemented, 2026-12-22. Based on `feat/v3-router`.

## Why

V3Utils lets a user act on a position in one transaction by sending the NFT with instructions. The router only works
with an approval. It should offer the same for the positions where that is safe.

## What the user does

`nfpm.safeTransferFrom(user, router, tokenId, data)`, where `data` is exactly what they would pass to `execute`
(selector and params of a `CoreModify` flow). The NFT, any minted NFT and all proceeds go to `user`.

## Scope (decided)

- **Works for** wallet positions that are not farming.
- **Farming positions keep needing approval**, and revert `FarmingPosition()` when sent directly:
  - Aero staked: the gauge holds the NFT, so the user cannot send it at all.
  - Algebra Integral: the position is entered in the farming center.
  - Ramses: the position's pool has a gauge. Wallet positions there earn automatically, so the rule is per pool.
- **Not covered:** automation, mints and adding outside tokens (those need ERC20 approvals anyway).

## Approaches

- **Run the existing modules from `onERC721Received` (chosen).** Same params, fees, slippage checks and events as `execute`.
- Separate receiver contract in front of the router: keeps the router unchanged, but the receiver needs its own
  approval or trust path and becomes a second address to audit.
- V3Utils-style `Instructions` struct: a second encoding and a second copy of every flow; does not fit the size limit.

## Design

**Router, `onERC721Received`**, in order:
1. The sender must be a registered NFPM (as today).
2. If the NFT matches `expectedNft`, accept it (as today: a farm returning it mid-flow).
3. Otherwise `UnexpectedNft()` for empty `data`, or a `from` that is zero or the router.
4. Otherwise run the flow, `nonReentrant` and `whenNotPaused`: record `from` as the account and `(nfpm, tokenId)` as the
   only target, delegatecall the module for `data`'s selector, clear the record.
5. Require `ownerOf(tokenId) == from`, else revert `NftNotReturned()`. This also rejects flows that ignore the sent NFT.
6. Link a minted position into `from`'s rebalance chain and record its reference price, as `execute` does.

**Modules.** The account and target reuse the fields automation uses, so a flow naming another position already reverts.
A new appended `delivered` flag makes `CoreBase` skip the wallet lookup and the `transferFrom`, and makes `adjustRange`
report its parent as in a user call.

**Adapters.** A new `checkNotFarming(nfpm, tokenId)`: a no-op by default, overridden by Integral and Ramses. `_bring`
calls it for a delivered NFT in place of `beforeCustody`. Ramses with no configured voter cannot detect gauges, the same
limit its reward claim has today.

## Constraints

- The receiver is in the fixed router: this needs a new router address on every chain, plus new modules and adapters.
- The router has 1,019 bytes left. If it does not fit, stop and revisit rather than weaken a check.

## Tests

- Each `CoreModify` flow by direct transfer, on every adapter, gives the same result as `execute` with approval.
- Rejected: unregistered NFPM, empty data, another tokenId in `data`, `swapAndMint` data, paused, mid-flow re-entry.
- Farming positions revert on Integral (Avalanche fork) and Ramses (HyperEVM and Robinhood forks) and stay with the user.
- A manual rebalance by transfer keeps the recurring-order chain.
- The user-isolation invariant suite gains direct transfers, by the attacker and by victims.

## Left to the builder

Names, and exact placement of the shared code for size.
