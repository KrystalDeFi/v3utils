# V3UtilsRouter: trigger-condition check at execution

Status: draft 2026-12-02, awaiting approval. Branch `feat/v3-router-enforcement` (draft PR #66). Builds on
`2026-11-25-router-order-validation-design.md` ("11-25") and `2026-11-30-router-price-enforcement-design.md`
("11-30", PR #66, branch `feat/v3-router-enforcement`; not carried into this branch), and **reverses 11-25 §3's "no trigger condition is checked on-chain"** and the first anti-goal of 11-25 §4
(see §4 below for what replaces it). Nothing is deployed yet and lp-auto-txn has no v6 integration yet, so the order
typehash, router storage and backend contract can all still change.

> **2026-12-16:** the 11-30 price layer is removed (11-25 §11). This spec's checks are unchanged, but the
> `AutomationPrice` library is gone: the router builds the position view, calls the validator and records the
> reference itself (`_validate`, `_recordReference`). The spot-vs-TWAP gate and value check this spec leans on below
> no longer exist, so a pushed spot is bounded by nothing on-chain: it can make a trigger pass early, and it can
> skew a recorded reference.

Scope (*my call*): this plan builds the contract side (§6) and the Go-generated parity vectors (§9). The backend items
in §8 are requirements recorded for the lp-auto-txn v6 integration, which does not exist yet; they are not built here.

## 1. Intent

The off-chain triggerer (lp-auto-txn `service/triggerer/matcher.go`) decides that an order's condition is met, and
the executor broadcasts later (up to ~2 min per attempt, more when the triggerer lags). If the price has moved back
by the time the transaction runs, the rebalance or exit is no longer what the user asked for: they pay a swap,
slippage, gas fee and performance fee for nothing.

The user wants that run to **revert** (2026-12-02): the condition must hold at the price the transaction actually
executes at. A revert costs the operator one failed transaction (estimated 60–120k gas, mostly caught earlier by
the executor's simulation); it costs the user nothing.

## 2. Goals

- At execution, the validator checks that the order's trigger condition holds at the pool's current price, for
  rebalance, auto-exit and range-order runs. Otherwise the run reverts `ConditionNotMet()`.
- The check compares against **the same reference price the triggerer uses**. For recurring rebalances that
  reference is recorded on-chain at every automated rebalance (§6.2), and the backend switches to the recorded value.
- **The check never rejects a run the triggerer would accept at the same price** (§6.4). It may accept a few runs
  the triggerer would not (at most 2 ticks on `token_ratio`), never the reverse.

## 3. Non-goals

- **`timeBuffer` stays off-chain** (user, 2026-12-02). The pool oracle keeps cumulative ticks, not min/max, so "held
  out of band for N seconds" cannot be proven on-chain; and a 12 h observation ring is unaffordable on mainnet.
  On-chain, `timeBuffer` keeps its 11-30 §6.6 meaning only: spacing between recurring rebalances.
- **Tying the triggered side to the action side.** The triggerer picks the gte or lte action from which side
  triggered; the validator keeps accepting either (11-25). Possible follow-up; not here.
- Compound and harvest conditions (fee- or time-based): not price conditions, unchanged.
- Wick triggers: the contract only sees spot. A `price_offset` trigger fired by a block's high/low that has closed
  back inside the band reverts, by design (§8 changes the triggerer so it stops firing them).

## 4. Anti-goals

- **A check that disagrees with the triggerer.** If the contract and the triggerer compare against different
  references or round differently, every trigger near the boundary reverts on every retry, and a recurring
  rebalance can stay out of range forever. That is worse than one unneeded rebalance. This replaces 11-25 §4's
  "a check that reverts legitimate automation in normal market movement": reverting when the price has moved back
  *is* now the intended behaviour; reverting when the triggerer's own condition still holds is the failure.
- Any router bytecode growth beyond what freed bytes pay for (router is 24,554 B, 22 B under the limit).
- Any new trust: the reference is written only by the router's own automation path, from the pool's own state.

## 5. Approaches (decided: B)

The hard part is the reference price for `tick_offset` and `price_offset`. The order signs one
(`condition.sqrtPriceX96`), but after each recurring rebalance lp-auto-txn replaces the child order's reference with
the pool price it reads when it picks up the new position (`executor/position_mapping_monitor.go`, the
`order.Config.RebalanceConfig.Condition.SqrtPriceX96 = pool.SqrtPriceX96` loop). That value is never signed. From the
second recurring run on, the signed reference is stale.

- **A. Derive the reference from the position being closed** (its range minus the signed action's offsets).
  Rejected (user, 2026-12-02): the backend's reference is the pool price read *after* the rebalance's own swap and
  after the monitor's delay, not the price the range was built around. On a thin pool or a lagging monitor the two
  differ by more than any tolerance, so valid rebalances would revert on every retry (anti-goal §4).
- **B. Record the reference on-chain at each automated rebalance, and make the backend use the recorded value.**
  Exact: both sides compare against one number. Costs one storage slot per rebalance (~22k gas) and needs router
  bytes freed. **Chosen** (user, 2026-12-02).
- **C. Check only what the signed order covers** (root runs, `token_ratio`, range orders, auto-exit) and skip
  `tick_offset` / `price_offset` on recurring runs after the first. Smallest change, but leaves recurring
  rebalances, likely the bulk, unprotected. Not chosen.

## 6. Design

### 6.1 What is checked, per order type

All checks use the pool's current `sqrtPriceX96` (`PositionView.sqrtPriceX96`) and
`tick = TickMath.getTickAtSqrtRatio(sqrtPriceX96)`, which is what the triggerer computes from a candle close
(`helper.GetTickAtSqrtRatio(close)`). Not `slot0.tick`: the two differ when the price sits exactly on a tick boundary
after a downward swap.

| Order | Condition | Reference |
|---|---|---|
| Rebalance (`AUTO_ADJUST`) | `rebalanceCondition` | §6.3 |
| Auto-exit | `autoExitConfig.condition` | always the signed `condition.sqrtPriceX96` (the backend never rewrites an exit's reference) |
| Range order | `zeroToOne ? tick > tickUpper : tick < tickLower` (current position's range) | none |

For a `Condition`, the run passes if **any** of its three sub-conditions matches, as in the Go `conditionMatch`
(which checks price, tick and ratio sub-conditions regardless of `type`). A sub-condition with both offsets / ratios
zero never matches (Go: a zero offset disables that side). `CONDITION_NONE` with all zeros therefore never passes,
matching the triggerer, which never fires it.

Sub-condition semantics, copied from `matcher.go` (strictness matters, §6.4):

- **`tick_offset`** (`getTickLimit`): `refTick = getTickAtSqrtRatio(ref)`. Matches if
  `gteTickOffset != 0 && tick > refTick + gteTickOffset`, or `lteTickOffset != 0 && tick < refTick - lteTickOffset`.
- **`price_offset`** (`getPriceLimit`): with `P = ref` (or `2^192 / ref` when `baseToken == 1`),
  `upper = isqrt(P² + gteOffset²)` (or `MaxUint256` when `gteOffset == 0`) and
  `lower = isqrt(max(P² − lteOffset², 0))` (or `0` when `lteOffset == 0`), both floor square roots. When
  `baseToken == 1` both are mapped back with Go's `reversePrice` and swap roles: `reversePrice(x) = 2^192 / x`,
  except `0` and `MaxUint256`, which map to `MaxUint256 − x` (so "no limit" stays "no limit"). Matches if
  `sqrtPriceX96 > upperLimit` or `sqrtPriceX96 < lowerLimit`. Go compares the candle's `High` / `Low`; the contract
  has only spot (§3). Offsets large enough to overflow the squares saturate (upper → no limit reachable, lower → 0),
  which is exactly what Go's unbounded math yields for any valid price.
- **`token_ratio`** (`getRatioTickLimit` + `ratioMatch`): on the **current** position's `[tickLower, tickUpper)`,
  `width = tickUpper − tickLower`, `upperLimit = tickUpper − lteToken0Ratio·width` (if `lteToken0RatioX64 != 0`),
  `lowerLimit = tickLower + (1 − gteToken0Ratio)·width` (if `gteToken0RatioX64 != 0`). Matches if
  `tick >= upperLimit` or `tick <= lowerLimit`. Go uses float64 and truncates toward zero; the contract uses the X64
  values and rounds **toward triggering** (`upperLimit` down, `lowerLimit` up), so it accepts everything Go accepts.
  It is never stricter than Go and at most 2 ticks more lenient on each side: a 2^-24-tick guard toward triggering
  absorbs Go's float64 and int32 truncation (see §11), and exact-integer limits come out 1 tick lenient.

A signed reference that is not a valid price (negative `int160`, or outside `MIN_SQRT_RATIO..MAX_SQRT_RATIO`) makes
the `tick_offset` sub-condition not match, as Go's tick error does. For `price_offset` a reference of zero or a
negative one never matches on-chain (valid means `0 < ref < 2^160`), whereas Go evaluates a zero reference (upper =
`gteOffset`) and `|ref|` for a negative one: **the contract is stricter here.** Accepted (controller ruling,
2026-12-02): such orders are invalid, and the backend and frontend must reject them (§8 item 5). If no sub-condition
matches, the run reverts `ConditionNotMet`.

**Spot, not TWAP** (*my call*, stated in the 2026-12-02 discussion): the question is whether the price has moved back
*now*. A TWAP would delay crash stop-losses by up to 60 s. Manipulation: pushing spot out of band to make a run pass
is still bounded by the 11-30 value check and its spot-vs-TWAP gate; pushing it into band only makes the run revert
(griefing: one wasted operator transaction, paid for by the attacker's round-trip swap).

**Recorded reference not TWAP-checked** (controller ruling, 2026-12-02: documented and accepted). The reference
recorded by §6.2 is the post-flow spot and is not compared with the TWAP. A front-run inside the pre-flow spot gate
(up to `maxDeviationTicks`), or the flow's own swap impact (bounded only by the signed slippage in value), can skew
it. A user whose tick or price offset is smaller than that skew can then see the next run fire early once its
`timeBuffer` has passed. Funds stay within the signed caps, and the chain cannot get stuck, because the backend reads
the same event. Alternative not taken: record a TWAP-clamped spot (about 20k gas more per run).

### 6.2 Recording the reference

- **When:** every successful automated `AUTO_ADJUST`, recurring **or one-shot** (any run whose flow minted, i.e.
  `mintedTokenId != 0`). An automated `adjustRange` always mints (`CoreModify.adjustRange` sets `mintedTokenId`
  unconditionally under automation), and the router links every such mint into the lineage (`_linkMinted` checks
  the action, not `recurring`).
  *Revised 2026-12-08 (PR #66 review R6).* This first recorded recurring runs only, on the claim that no order could
  later run on a one-shot's child with an ancestor's signature. That claim was wrong. Supersede only counts orders
  that **ran**, so a newer recurring order signed on the same ancestor is not superseded when an older one-shot runs
  first. It is in the child's lineage, and with no record it reverted `NoReferencePrice` on every run, forever. The
  user had to re-sign. Recording every automated mint closes that, at the recording cost (Measurements) on one-shot
  rebalances too.
  *Revised 2026-12-09:* a user's own `adjustRange` through `execute` records too, because the router now links it
  into the caller's chain (order-validation spec §6.3, "Write, manual"); without a record the chain's recurring order
  would revert `NoReferencePrice` on the manual mint. Same spot read, after the user's flow. Unlike an automated run,
  no spot-vs-TWAP gate precedes it, so a sandwich of the user's own tx can skew the reference; the consequence is the
  same as §6.1's (an early or late trigger, funds within the signed caps).
- **What:** the pool's spot `sqrtPriceX96` at the end of the flow (after the swaps and the mint), read through the
  adapter's `poolState` for the minted position's pool.
- **Where:** a new append-only `RouterStorage` field, `mapping(bytes32 => uint160) refSqrtPriceX96`, keyed by
  `keccak256(abi.encode(nfpm, mintedTokenId))` (tokenIds are unique per NFPM, so no account is needed; this also lets
  the validator side read it without the account).
- **Who writes it:** `AutomationPrice.check`, which already runs after the flow and before `_finish` clears
  `mintedTokenId`. Zero router bytes for the write. RouterStorage's doc comment gains this field under "written by
  the automation library only"; adapters, modules and farms already share the layout and are already fully trusted.
- **Event:** the library emits `ReferencePriceRecorded(address indexed nfpm, uint256 indexed tokenId, uint160
  sqrtPriceX96)` from the router's address. This is what the backend reads (§8).
- *Builder's call:* deleting the closed position's entry in the same run for the gas refund.

### 6.3 Which reference a rebalance uses

- `o.tokenId == tokenId` (the order was signed on the position being rebalanced): the signed
  `rebalanceCondition.sqrtPriceX96` (valid only when positive, §6.1).
- Otherwise (signed on an ancestor in the lineage, i.e. a recurring run from the second on): the recorded
  `refSqrtPriceX96[keccak(nfpm, tokenId)]`. Zero → revert `NoReferencePrice()`. That cannot happen: a target that is
  not the order's own tokenId must be a lineage descendant (`_checkLineage`, else `NotInLineage`), lineage links only
  positions minted by an automated `AUTO_ADJUST` or by a user's own `adjustRange` through `execute` (since
  2026-12-09), and both record their mint (§6.2). The router has no earlier deployments. A manual record is the
  post-flow spot with no spot-vs-TWAP gate before it, so nothing may treat the reference as TWAP-checked.
  *Corrected 2026-12-08 (R6).* The earlier text said a descendant reachable by an ancestor's order "was minted by a
  recurring run". A one-shot automated rebalance also mints a linked descendant: with an older one-shot A and a newer
  recurring B both signed on P, A running first mints C, and B passes lineage (`(P, 0)` ≤ `(P, 1)`) and supersede
  (`(0, t_B)` > `(0, t_A)`) on C. Before the §6.2 revision, C had no record and B reverted `NoReferencePrice` on it
  forever. Now B triggers on movement away from C's recorded post-rebalance spot, as a recurring child does.

**Tie hole (closed 2026-12-08).** Supersede is strict on `(seq, signatureTime)` (11-25), so a one-shot and a recurring
rebalance signed on the same ancestor in the same second both stay live. This was one instance of the R6 case above
(which needs no tie at all: any older one-shot running first). With every automated mint recorded (§6.2), the
recurring order runs on the one-shot's child off its record, so the old §8 item 6 backend rule is no longer needed.

*2026-12-11:* the converse case, a newer one-shot running before an older recurring order, used to supersede the
recurring one on the child; supersede now keeps a separate slot for recurring rebalances (11-25 spec §6.4), so it runs
there too.

Why this matches the backend: a recurring child order is created for the minted position with the reference set at
that point; after §8 that value is exactly the recorded one. An order the user re-signs on a child is signed on the
target itself, so it uses its own signed reference, as the backend does.

### 6.4 Parity rule

The contract must accept every run the triggerer would accept **at the same price and reference**:

- `tick_offset`, `price_offset`, range order: exact (integer math, same strictness, same floor square roots). The
  `price_offset` square roots need 512-bit intermediates: `ref²` overflows 256 bits once `ref ≥ 2^128`. The check
  must not revert for any valid `sqrtPriceX96` (`MIN_SQRT_RATIO` .. `MAX_SQRT_RATIO`).
- `token_ratio`: never stricter than Go, at most 2 ticks more lenient (§6.1, §11).
- Tests pin this with vectors generated from the Go functions (§9).

### 6.5 Where it runs, and size

- Order in `executeAutomation` is unchanged: `_authorize`, then `_validate` (the condition check is part of it), then
  `_prepare` (warming). A run whose condition fails reverts before warming, so no observation bump is wasted on it.
- The check lives in `OrderValidator` (11.4 KB, staticcalled, swappable until `lock()`): no router bytes.
- The validator needs the recorded reference, which `PositionView` does not carry. Adding a field in the router's
  `_validate` costs more than the 22 B left. *Recommended, and done as recommended (§11):* move `_validate`'s body (the adapter `position` /
  `poolState` delegatecalls, the farm reward lookup, the validator staticcall) into `AutomationPrice` (7.9 KB), which
  also fills a new `PositionView.refSqrtPriceX96` from `RouterStorage`. That frees router bytes for this and later
  work. *Builder's call* if another split frees enough.
- After the move, the adapter delegatecalls and the validator staticcall run inside the library's delegatecall
  frame: still the router's context (`address(this)`, storage, `msg.sender` seen by the validator = router).
- Validator NatSpec ("Trigger conditions ... are not checked") is updated.

### 6.6 Errors

- `ConditionNotMet()`: the condition does not hold at the current price.
- `NoReferencePrice()`: a lineage descendant with no recorded reference.

## 7. Constraints

- Router ≤ 24,576 B after the change; record the new size in this spec's as-built section.
- `RouterStorage` stays append-only.
- No new admin knobs, no new external dependency.
- `timeBuffer` spacing (11-30 §6.6), the value check and warming are unchanged.

## 8. Backend requirements (lp-auto-txn v6 integration, not built yet)

These are required, not optional: without them the contract and the triggerer compare against different references
(anti-goal §4).

Router orders are told apart by `SignatureVersion` (the v6 integration adds the version; `matcher.go` has no
version branch today, so items 1–2 add one).

1. **Recurring child reference from the chain.** For router (v6) orders, `position_mapping_monitor` sets the child
   order's `RebalanceConfig.Condition.SqrtPriceX96` from the `ReferencePriceRecorded` event whose `(nfpm, tokenId)`
   is the child position, not from `poolManager.GetPools`. Match on `(nfpm, tokenId)`, not on "the event of the same
   transaction": a batch of manual rebalances emits several in one transaction.
2. **`price_offset` on close.** For v6 orders, the triggerer evaluates `price_offset` on the candle close instead of
   High/Low, so it stops firing on wicks the contract will reject.
3. **`ConditionNotMet` means "not triggered".** Whether in simulation or on-chain: do not mark the order executed or
   failed, do not count it toward retry limits or alerts, and do not retry the same run; wait for the next trigger
   (the band state restarts its `timeBuffer` once a close is back in band). Unlike 11-30 §8's `PriceDeviation`,
   which retries next block. The order must return to the state in which the triggerer evaluates it again
   (whatever "executing" or cooldown marker the executor set is cleared), so a price that leaves the band again
   re-fires normally.
4. Child-order creation for v6 recurring `AUTO_ADJUST` runs must not depend on reading the price later; if the event
   is missing (it cannot be, for a successful `AUTO_ADJUST`), fail loudly rather than fall back to
   `poolManager`. A one-shot run also emits `ReferencePriceRecorded` (since 2026-12-08, §6.2) but creates no
   recurring child: the event alone does not mean the run was recurring.
5. **Reject orders whose signed `rebalanceCondition.sqrtPriceX96` is zero or negative** (§6.1): on-chain a `price_offset`
   never matches on such a reference, while the Go matcher would evaluate it.
6. ~~**One rebalance signature per lineage per second.**~~ No longer required (2026-12-08): the §6.3 tie hole is
   closed on-chain by recording every automated mint (§6.2). Deactivating a position's older rebalance orders when a
   new one is saved is still good hygiene.
7. **Reference rule for v6 rebalance rows.** A v6 rebalance row's reference is the signed one when the signed order's
   `tokenId` equals the row's position, else the recorded one (the `ReferencePriceRecorded` event), as the contract
   does (§6.3).

## 9. Testing

- **Parity vectors:** a Go test in lp-auto-txn (or a small generator next to `matcher.go`) emits JSON vectors from
  `getTickLimit`, `getPriceLimit` (both `baseToken`s, zero offsets, extreme prices) and `getRatioTickLimit`, each with
  the expected match at prices on, just inside and just outside every boundary. A forge test reads them
  (`vm.readFile` + `parseJson`) and asserts: exact agreement for tick/price/range, and for ratio "contract matches
  whenever Go matches, and differs only within 2 ticks". Vectors include `baseToken == 1` with zero offsets (the
  `reversePrice` sentinels) and offsets ≥ 2^128. Exclude Go's `ratioMatch` nil-position path (it checks `pos == nil`
  instead of `position == nil`, a latent Go bug, noted for the backend; not a parity target).
- **Unit:** each sub-condition and side; zero offsets disable a side; `CONDITION_NONE` never passes; any-of-three;
  `price_offset` at `MIN_SQRT_RATIO` / `MAX_SQRT_RATIO` (no overflow); signed vs recorded reference selection;
  `NoReferencePrice`; the condition fails → revert before any warming write.
- **Recording:** an automated rebalance writes the slot and emits the event with the post-flow spot; a second
  recurring run on the child uses it; a user `execute` rebalance or adjust records nothing.
- **Fork:** a recurring rebalance on Uni v3 (Arbitrum) and Aero (Base): trigger, run, move the price back inside
  the child's band, the next run reverts `ConditionNotMet`; move it out, it runs.
- Size: `forge build --sizes` shows the router under the limit.

## 10. Left to the builder

- How to free router bytes (§6.5 recommends moving `_validate` into `AutomationPrice`).
- The 512-bit square root implementation, given the exactness rule in §6.4.
- Whether to clear the closed position's reference slot.
- Exact event and error names.

## 11. As built

Plan: `docs/superpowers/plans/2026-12-02-router-trigger-check.md`; commits from `14ec615` on `feat/v3-router-enforcement`.

### What was built, and where

- `src/router/validator/TriggerCheck.sol`: pure library. `tickLimits`, `priceLimits` (Go's `reversePrice` sentinels),
  `ratioLimits`, `conditionMet`, `rangeOrderMet`, plus an exact floor `hypot` / `sqrtDiff` on a 512-bit radicand that
  is never materialised (integer Newton from above; saturates instead of reverting).
- `OrderValidator`: `_rebalance` checks target, then condition, then the rest; `_autoExit` always uses the signed
  reference; `_rangeOrder` uses `rangeOrderMet` after the target check. `_rebalanceRef` picks signed
  (`o.tokenId == tokenId`, positive only) or recorded (else; `NoReferencePrice` if 0 and any tick/price offset is
  non-zero). Condition is checked before fees. `IOrderValidator` gains `ConditionNotMet()` and `NoReferencePrice()`.
- `PositionView.refSqrtPriceX96` (appended last); `RouterStorage.refSqrtPriceX96`, `mapping(bytes32 => uint160)`
  after `feeAmounts`, keyed `keccak256(abi.encode(nfpm, mintedTokenId))`.
- `AutomationPrice.validate(validator, nfpm, tokenId, staked, action, actionData, order)`: the old router `_validate`
  body moved here (the validator is passed in; no router-own storage is touched), filling `refSqrtPriceX96`. The
  router keeps a one-line private `_validate` wrapper (inlining gave "stack too deep"). `AutomationPrice.check` ends
  with `_recordReference`: for any run with `mintedTokenId != 0` it reads the minted position's pool
  spot (adapter `position` then `poolState`), stores it, and emits `ReferencePriceRecorded(address indexed nfpm,
  uint256 indexed tokenId, uint160 sqrtPriceX96)` (also declared on the router for the ABI). As built on 12-02 it
  recorded recurring runs only (`check(..., bool recurring)`). Since 2026-12-08 (R6) one-shot rebalances record too,
  and `check` takes no `recurring` argument. The closed position's entry is not cleared (§10 builder's call).
- Tests: `test/router/validator/TriggerCheck.t.sol` (parity against `test/router/fixtures/trigger-parity.json`:
  256 tick, 588 price, 144 ratio vectors; fuzz of the 512-bit roots), `OrderValidator.t.sol`, `Automation.t.sol`
  (record per run, one-shot records too, an older one-shot then a newer recurring order on its child
  (`test_olderOneShotThenRecurring_runsOnDescendant`), moved-back reverts `ConditionNotMet`), `OrderV6Builder`
  (`_alwaysTriggered` default). The vector generator is `TestWriteRouterParityVectors` in krystal-core-services,
  branch `feat/router-trigger-parity-vectors` (commit `f84c3ed18`, worktree
  `~/workspace/krystal/.claude/worktrees/krystal-core-services-trigger-vectors`, not pushed); it calls the Go
  `getTickLimit` / `getPriceLimit` / `getRatioTickLimit` directly and is skipped unless `ROUTER_PARITY_OUT` is set.

### Measurements

- Runtime sizes (`forge build --sizes`): `V3UtilsRouter` 23,036 B (was 24,554; 1,540 B under the 24,576 limit),
  `AutomationPrice` 10,255 B, `OrderValidator` 13,611 B.
- `FOUNDRY_EVM_VERSION=cancun forge test` (see "Running the fork suites"): 39 suites, 521 tests, 521 passed, 0 failed.
- Gas, per automated recurring `executeAutomation`: **+55.3k** versus the pre-plan tree (d340c42), measured as the trace
  gas of the router's `executeAutomation` call in `test_auto_adjust_unstaked` (`FOUNDRY_EVM_VERSION=cancun forge test
  --match-path test/router/Automation.t.sol --match-test test_auto_adjust_unstaked -vvvv`): 1,776,344 at d340c42
  against 1,831,660 at the final tree. (The test's own gas, which nets refunds, is 3,088,087 against 3,132,609, +44.5k.)
  Breakdown: recording about 43.6k (minted `position` read 8.9k, `poolState` 6.2k, cold SSTORE 22.1k, LOG about 1.8k,
  about 4.6k of delegatecall hops), the validate path +11.3k (`TriggerCheck` about 6.3k, library hop about 5k). The
  final-review wave removed a 12.3k `OrderV6` re-decode from `check` (at the time the router passed `run.recurring` in; since R6 `check` takes no `recurring` and every automated
  mint records; the
  delta was +67.3k before), and `sqrtDiff` now starts Newton at `ceilSqrt(a - b) * ceilSqrt(a + b)` (b near a took up
  to about 100 iterations, 52k to 99k gas; now under 15k, see `test_sqrtDiff_nearEqual_isCheap`).

### Rulings

- **Ratio guard.** Go uses float64 `1 - g` and int32 truncation, so the exact ceil/floor X64 limits can be 1 tick
  stricter than Go (Go-verified: g = 0.44, X64 8116567392432202752, tickLower -141600, tickUpper 4000: Go lower
  -60063, exact -60064). `ratioLimits` therefore adds 2^-24 tick (2^40 in X64 units) toward triggering on both limits.
  Result: never stricter than Go, at most 2 ticks more lenient; exact-integer limits (e.g. 300) come out 1 tick
  lenient (299). Both Go-verified cases are regression tests (`test_ratio_goFloatRegression`).
- **Reference domain.** A reference is valid for `price_offset` when `0 < ref < 2^160`; for `tick_offset` it must
  additionally lie in `[MIN_SQRT_RATIO, MAX_SQRT_RATIO)`. This matches Go, whose `GetTickAtSqrtRatio` errors at 0 and
  at `MAX_SQRT_RATIO` (the fixture has `ok=false` for both). An invalid reference makes that sub-condition not match.
- **Accepted divergence.** Go wraps tick offsets of 2^31 or more through int32; the contract does not mirror that. The
  contract is stricter only for absurd offsets.
- Condition checks run before warming (§6.5) and before fees; `WrongTarget` still comes first.

### Running the fork suites

The Base/OP staked fork suites (`AutomationStakedTest`, `AerodromeAdapterTest`, `RamsesV3AdapterTest`,
`AeroGaugeFarmTest`, `StakedTest`, `StakedOpTest`, `PriceEnforcementAeroTest`) need the Cancun EVM. `forge` resolves
`evm_version = london` for solc 0.8.15 (`foundry.toml` is deliberately unchanged: the deploy and verify profiles
depend on it), so under the default they fail in `setUp` with `EvmError: NotActivated`. Run the full suite as
`FOUNDRY_EVM_VERSION=cancun forge test`: 39 suites, 521 tests, all passing, including the staked recording assertions
in `test_recurringRebalanceChain_staked`. `test_recurring_movedBack_revertsConditionNotMet` runs on the Arbitrum Uni v3
suite only: porting it to the Aero suite needs a Slipstream pool swap helper and recalibrated push sizes and TWAP
warm-up, which is more than a small change to the shared harness.

### Follow-ups

Since 2026-12-08 one-shot automated rebalances pay the recording cost above as well (about 43.6k). Drop the
redundant `position(minted)` read in recording (about 9k per run); a chain-keyed record and clearing stale
per-position entries; Go-generated decision vectors beyond the current parity fixture; and the backend items in §8,
all before v6 recurring rebalances are enabled in production.

### Formatting

`forge fmt --check` is clean on every file this plan touched. It still reports `src/router/price/PriceGuard.sol`
and `test/integration/SurchargeToken.t.sol`, which predate this plan and were left alone.
