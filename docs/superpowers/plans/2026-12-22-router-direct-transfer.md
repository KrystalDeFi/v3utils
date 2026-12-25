# Router direct transfer: implementation plan

**Goal:** `nfpm.safeTransferFrom(user, router, tokenId, data)` runs `data` as `execute` would, for positions that are not farming.
**Spec:** `docs/superpowers/specs/2026-12-22-router-direct-transfer-design.md`
**Constraints:** solc 0.8.15; router under 24,576 B with `FOUNDRY_PROFILE=v3router`; `RouterStorage` is append-only.

**Review focus:** `data` naming another position; a flow that never returns the NFT; re-entry mid-flow; stale per-call
state after success; a farm returning an NFT mid-flow still being accepted.

- [ ] **1. Router, storage, CoreBase, CoreModify.** `RouterStorage.delivered` (bool, offset 16); errors `NftNotReturned()`,
  `FarmingPosition()`; `IAdapter.checkNotFarming(address nfpm, uint256 tokenId)`, no-op in `AdapterBase`.
  Tests: `test/router/flows/DirectTransfer.t.sol` (Arbitrum, Uniswap v3): all four flows equal `execute`; lineage;
  every rejection. `Router.t.sol::test_onERC721Received_onlyExpected` stays green.
- [ ] **2. Integral and Ramses adapters** override `checkNotFarming`. Tests in the three existing farming fork suites:
  direct transfer reverts `FarmingPosition()`, owner keeps the NFT; an unfarmed Integral position works.
- [ ] **3. Invariant suite** gains `attackTransfer` and the victim-side mid-flow call; asserts slot 16 is cleared.
- [ ] **4. Full suite, sizes, docs.**
