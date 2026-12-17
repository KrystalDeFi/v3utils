# V3UtilsRouter: price enforcement (TWAP-priced whole-action value check)

> **Superseded 2026-12-16: removed from the branch.** User decision: keep order verification on-chain and drop the
> price-impact / TWAP verification. Nothing in this spec is built any more: no `PriceGuard`, no `AutomationPrice`
> library, no `UniOracleLib`, no oracle-history growth (`ensureObservations`, `TwapWarming`, `OBSERVATION_TARGET`), no
> `priceRefs` in the signed order, no `FlowReport` lists, no `NotConverted` / `ShortRedeposit`, and no Integral
> custom-deployer allowlist. The only part that survived is §6.6's recurring-rebalance spacing (`TooSoon`,
> `lastRunAt`, `MAX_TIME_BUFFER` = 12 h), which now lives in the router. The as-built record is 11-25 §11. Kept as
> history.

Status: approved 2026-12-01, TWAP only (the 11-30 draft used a signed-price service with a TWAP
backstop; §5 records why it was dropped). Branch `feat/v3-router-enforcement` (stacked on PR #65). Revises
`2026-11-25-router-order-validation-design.md` ("the 11-25 spec"); section refs like "11-25 §6.5" point there. Nothing
from the 11-25 spec is implemented yet, so the order v6 typehash can still change.

## 1. Intent

The 11-25 spec binds an order to its position, action, output token and range shape, but trusts the operator on
prices (11-25 §3). That leaves the theft paths that matter:

1. **Swap route.** `amountOutMin = 1` plus aggregator calldata routed through the attacker's pool or executor (the
   2026-11-21 drain). `CoreBase._swaps` only checks the operator's own `amountOutMin`.
2. **LP sandwich.** Move the pool, rebalance (the new range only has to contain the attacker-chosen current tick;
   `adjustRange` withdraws with 0/0 minimums), move the pool back. Every swap passes; the new position was bought at
   the fake price.
3. **Repetition.** No trigger is checked on-chain, so a recurring order can be run back to back.

The user wants a compromised operator (key or pipeline) to be useless for theft. Fees that reach our `feeTaker` do not
count: they are recoverable and worthless to an attacker.

**The rule this spec enforces:** per automated run, the user keeps at least `(1 − signed slippage)` of the value that
the run touched, valued at the pools' 60 s TWAP; and a recurring rebalance runs at most once per signed `timeBuffer`. Losing up to the
signed slippage is accepted by design (user, 2026-11-30): without any attacker, MEV can take it anyway.

## 2. Goals

- A whole-action value check: value in vs value out at TWAP prices, so route theft, LP sandwiches and any future
  flow's mistakes are caught by one invariant that does not depend on how a flow works.
- **On-chain prices only** (user, 2026-12-01): every price is a 60 s TWAP of a real pool of a protocol registered on the router.
  No off-chain price, no signer, no key.
- **No service has to run for prices to work** (user, 2026-12-01): our contracts grow pool observation history
  themselves, on user actions and in automation (§6.2).
- Out-of-pair tokens (exit/harvest output, farm reward) are priced by a **reference pool the user signs** in the order
  (user pick, 2026-11-25 option A).
- When a price cannot be verified, the run does nothing: it reverts, or (history still filling) only grows the history
  and stops. It never runs a different action than the one signed (user, 2026-11-30: running without the swap would
  deliver something the user did not ask for).

## 3. Non-goals

- Trigger conditions on-chain: unchanged from 11-25 §3. Repetition is bounded by time-buffer spacing (§6.6) instead.
- **Thin pools held off-price for a minute.** An attacker who controls the operator *and* holds a pool's price X% off
  for the whole 60 s window (against arbitrage) takes about X% of that position per run, and the value check does not
  see it, because it measures at the same prices. Deep pools make this far costlier than the gain; thin pools
  may not. Accepted as-is, no liquidity floor (user, 2026-12-01).
- Protection from ADMIN before `lock()` (it can still swap modules), and from a compromised `feeTaker`.
- **Value routed into the router by the swap router's call.** The router credits a flow every inflow it sees, so
  value that reaches it mid-flow from `swapData` and is swept to the account counts as paid (§6.4). Hiding a short
  fill this way needs value the operator does not own: permissionless payouts pay the beneficiary directly (not
  credited); recipient-taking claims need the owner or an approved claimer as caller, which the swap router is not;
  value the operator sends in costs what it hides. Left over: a contract that lets any caller redirect a user's funds
  (exploitable without the router) or a swap router that pulls from an arbitrary `from` (admin-chosen, frozen by
  `lock()`). Accepted (user, 2026-12-08, PR #66 review of R1).
- Manual (`execute`) flows: the user is the caller and picks their own minimums. They only gain the history bump.

## 4. Anti-goals

- A check that falsely blocks normal automation. Evidence from the TWAP study and the crash replay (§10): blue chips
  blocked ~40 s in the 4 h of the 2025-10-10 crash (longest 12–22 s); thin pools up to ~100 s.
- Any off-chain dependency on the price path: a service or job that must be running for automation to work.
- Any price or value logic that can move funds: it runs by `staticcall`, like the 11-25 validator. The one exception
  is the observation bump (§6.2), which only calls the pool's permissionless `increaseObservationCardinalityNext`.

## 5. Approaches

**Price source:**
- **A. On-chain TWAP only (+ signed reference pools).** *User's pick, 2026-12-01.* No service, no key, no trust in our
  infra; the Revert Finance model. Cost: thin pools are only as safe as holding them off-price for 60 s is expensive
  (§3).
- B. Signed prices from a KMS-backed signer fed by pool-metrics, with the TWAP as a mandatory backstop (the 11-30
  draft). Dropped 2026-12-01: a new service, a GCP project, a key and its rotation, a guardian role and an extra
  `executeAutomation` argument, for a gain only on thin pools; and its outside cross-check (CoinGecko lags minutes)
  would have stopped signing, and so stopped stop-losses, during a crash.
- C. Co-signer that validates the whole transaction. Rejected 11-26: it reads the operator's request, the same input
  that was poisoned on 11-21.

**Observation history:**
- **Our contracts bump it** (user, 2026-12-01): on user actions through the router, and in automation by "bump and
  stop" (§6.3). Nothing off-chain has to run.
- A backend job that bumps on order save (the 11-30 draft). Dropped: a service that must keep running.
- Bump inside the automated run, then continue. Impossible: `observe(60)` still fails right after the bump, the run
  reverts, and the revert undoes the bump.

**What is checked** (user, 2026-11-30): **whole-action value**, not per-swap minimums. Per-swap checks miss the LP
leg (path 2 in §1).

## 6. Design

### 6.1 Prices

`W = 60 s`, `D = 200 ticks` (validator immutables).

- **Priced pools:** the position's pool, and one **reference pool** per signed `PriceRef` (§6.5). A reference pool is
  derived by the adapter of `PriceRef.nfpm` from that NFPM's factory, never taken as an address from calldata, so it
  is a real pool of that protocol. `PriceRef.nfpm` may be **any NFPM registered on the router**, not only the
  position's (*my call*, builder check: a token's deep pool is often on another DEX, and a deep reference pool is
  what makes the price hard to hold off); an unregistered NFPM reverts `UnsupportedNfpm`. That adapter's own TWAP
  read and history target apply. One hop: it pairs the token with the position's token0 or token1. *My call*;
  two-hop paths are a later extension.
- **TWAP tick:** new `IAdapter.twapTick(pool, W) returns (int24)`, a view callable directly (no delegatecall guard).
  Uni v3, Pancake v3, Slipstream and Ramses use `observe`; Algebra v1 its built-in timepoints; Algebra Integral its
  oracle plugin. Arithmetic-mean tick, rounded toward negative infinity (as Uniswap's `OracleLibrary`).
- **Spot gate:** before the flow, `|spotTick − twapTick| <= D` for every priced pool, else revert
  `PriceDeviation(pool)`. It caps what a compromised operator can take from TWAP lag in a fast market at ~D (the
  real price is near spot; the value check uses the TWAP), and it is the check the crash replay (§10) measured.
- **Numeraire:** the position's token1. `price(token)` is "token1 per unit of token" from the TWAP ticks:
  token0 via the position pool; a `PriceRef` token via its reference pool to `pairToken`, then to token1 via the
  position pool when `pairToken` is token0. Native (`address(0)`) is priced as `weth`. Use `OracleLibrary`
  `getQuoteAtTick`-style math (exact for amounts up to 2^128; larger amounts are *builder's call*, e.g. split or
  revert).
- **Fair position price:** `sqrtPriceX96 = getSqrtRatioAtTick(twapTick(positionPool))`.

### 6.2 Observation history (cardinality)

Per-chain target `T = ceil(1.25 × W / blockTime)` slots (adapter immutable), so a full ring covers `W` even when every
block has a swap: Base/Optimism ~40, BSC (0.75 s) ~100, Arbitrum ~300, Ethereum 8. Cost ~22.5k gas per new slot, paid
once per pool: ~0.9M gas on Base, ~6.75M on Arbitrum (cents on both), ~180k on Ethereum. Exact per-chain values:
*builder's call*, recorded in §11.

New `IAdapter.ensureObservations(pool) returns (bool ready)`, delegatecalled (it writes):

1. If `observationCardinalityNext < T`: call `increaseObservationCardinalityNext(T)`.
2. Else if `observe(W)` fails and the ring is **full and too short** (its oldest slot is initialized and younger than
   `W`, e.g. after a chain cut its block time): grow to `min(2 × cardinalityNext, 4 × T)`.
3. *Revised 2026-12-10 (PR #66 review, user decision):* either growth adds at most 20 slots per call (about 450k
   gas), and later calls continue. Growing the whole target at once (about 1.6M gas at T = 75) could run a user
   action out of gas, which the best-effort bump cannot swallow, and did not fit HyperEVM's 2M small blocks.
3. Return whether `observe(W)` succeeds now. Right after a bump it usually does not, for up to `W` seconds.

Algebra v1 (65k built-in timepoints) returns `true` without writing. Algebra Integral returns whether its oracle
plugin serves `W`; a pool without one can never be ready, so its automation reverts `TwapUnavailable(pool)`.

**Where it runs:**
- **User actions through the router** (CoreMint mint/zap/increase, and manual CoreModify flows): ensure the
  position's pool, ignore the result. The user pays the one-time bump in their own transaction.
- **Automation** (§6.3 step 7): ensure every priced pool. This covers positions minted outside our router and
  reference pools, which no user action touches.

### 6.3 `executeAutomation` (revised)

Signature unchanged from 11-25 §6.2. Steps 1–6 as 11-25 §6.2 (adapter, holder, decode, expiry/nonce,
signature/cancel/used, lineage, supersede, param validation). Then:

7. **History ("bump and stop").** `ensureObservations` on the position pool and every reference pool. If any is not
   ready: emit `TwapWarming(account, digest, pool)` for each and **return successfully without running the flow**.
   Nothing else is written: no supersede, one-shot, lineage or spacing state, so the order is untouched and the
   operator retries after `W`. The bump persists because the transaction succeeds.
8. **Pre-snapshot** (router, via adapters): position view (11-25 §6.6) + `liquidity` of `tokenId`; value-set balances
   of `account` and of `feeTaker` (§6.4); spot and TWAP ticks of every priced pool.
9. **Spot gate** (§6.1), in the staticcalled validator, from the snapshot.
10. Delegatecall the flow. Flows report **earnings** (fees collected and rewards claimed, as received by balance
    delta) and the minted id into per-call flow state (`RouterStorage`, appended; cleared by the router).
    **Emissions paid straight to the account count as earnings too:** without the account's `approveForClaim`, Aero's
    `withdrawFrom` (in `AeroGaugeFarm.unstake`) pays the stake's emissions to the account, not the router. The farm
    reads the account's reward balance around `withdrawFrom` and reports the delta. Otherwise those emissions would
    land in `valueOut` (account deltas) with nothing in `valueIn`, and a forged exit could steal up to the accrued
    emissions. *My call* (builder check); it needs no new approval from the user and no new farm view.
11. **Post-snapshot** and **value check** (staticcall, §6.4) using the pre-snapshot TWAP ticks, then the **time-buffer
    spacing** (§6.6), then 11-25 step 8 (supersede, one-shot, lineage writes), and
    `emit ValueChecked(account, digest, valueIn, valueOut)`.

`TwapWarming` is a success, so the backend must read the event, not the receipt status, to know the run did not
happen.

### 6.4 Value check

All values in token1 at TWAP prices (`v(token, amount) = amount × price(token)`, §6.1). Positions valued with
`LiquidityAmounts` at the fair `sqrtPriceX96` (§6.1), using each position's own ticks.

```
valueIn  = PV_fair(liquidity removed from tokenId)          // L0 − L1 at the fair price
         + v(earnings)                                       // fees collected + rewards claimed, reported by the flow
valueOut = PV_fair(liquidity added: tokenId and the minted id)
         + v(account balance deltas over the value set)      // incl. native; gains capped at what the flow paid it
         + v(feeTaker balance deltas over the value set)     // gains capped at the fees the flow reported
require valueOut >= valueIn × (1 − tolerance)
```

- **Wallet gains are attributed (revised 2026-12-08, PR #66 review R1).** A balance gain counts only up to what the
  flow reported paying that wallet in that token (`FlowReport.paid` for the account: the router's transfers to it and
  farm payouts made straight to it; `FlowReport.fee` for the fee taker). A payout someone else triggers mid-run (a
  vesting release to the account) is not value the run produced and is not credited; a decrease still counts in full.
  The residual trust in what the router itself receives mid-flow is a non-goal (§3).
- **Why fair-price PVs and not collected amounts:** a burn or mint at a manipulated spot price yields token amounts
  that are worth less at the fair price. Valuing the liquidity itself at the fair price is what catches path 2.
- **Value set:** token0, token1, every token with a signed `PriceRef`, and native when `weth` is one of those.
  Anything else is left out of both sides, which is stricter, never looser: out-of-set tokens sent to the account are
  not counted, so dust cannot inflate `valueOut`. *My call.*
- **Unpriced farm reward** (no `PriceRef`, e.g. xAERO off Base, which has no pool): left out of the value set and
  **pass-through only**. The validator reverts `UnpricedRewardSwap` if any swap has `tokenIn == reward`, so it reaches
  the account (or `feeTaker` as a capped fee) untouched. *My call*; this matches what `canCompound == false` farms
  already allow.
- **Per action:** exit: in = PV(L) + earnings, out = wallet + fees. Rebalance: in = PV(L_old) + earnings, out =
  PV(L_new) + wallet + fees. Compound: in = earnings, out = PV(ΔL) + wallet + fees. Harvest: in = earnings, out =
  wallet + fees. `valueIn == 0` skips the check.
- **Tolerance** (from signed v6 fields, which become `uint64` since they are now read): rebalance
  `swapSlippageX64 + liquiditySlippageX64`; range order `swapSlippageX64 + withdrawSlippageX64`; compound
  `poolSlippageX64 + swapSlippageX64`; exit and harvest `swapSlippageX64 + liquiditySlippageX64`. *My call*: the sum,
  because both are losses the user accepted, applied to the whole touched value.
- **No cap on the signed slippage** (revised 2026-12-09, user). The first build capped the sum at an immutable 5%
  (`maxSlippageX64`, `SlippageTooHigh`). Removed: the signed slippage is the loss the user accepted, so the guard
  enforces it as signed. A total of 100% or more accepts any loss (no check, no underflow). Trade-off, accepted:
  a mistaken or default-wrong high slippage is a budget a hostile operator can take on every run; keeping signed
  values sane is the frontend's job.
- **Fast markets:** a swap at the real price, valued at a lagging TWAP, shows as a loss or a gain of the lag. When the
  lag exceeds the tolerance on the swapped share, the run reverts until the market slows; the crash replay (§10)
  bounds how long.
- Per-swap `amountOutMin` and `minLiquidity` stay as they are (operator-chosen, no longer load-bearing).
- *Added 2026-12-10 (PR #66 review, user decision): the action's shape.* The value check alone passes a run that
  loses nothing but does not do what was signed. Two checks follow it, with the same tolerance:
  - **Conversion** (exit not `withdrawOnly`, range order, harvest not `keepAsPaid`): what the account was paid in
    value-set tokens other than the signed output token (`tokenOutAddress`; a range order's token1 when
    `zeroToOne`, else token0; native and `weth` are one token), counted as in the wallet deltas, may be at most the
    tolerance share of `valueIn`, else `NotConverted(valueIn, unconverted)`. A validator rule cannot do this: a swap
    step with empty `swapData` is a no-op that satisfies any "every other token is swapped" rule. Skipped when the
    fee taker is the account, whose fees in any token are then paid to it.
  - **Re-deposit** (rebalance): the minted position's PV must be at least `base × (1 − tolerance)`, else
    `ShortRedeposit(base, redeposited)`. `base` is the removed liquidity's PV, plus the collected pool fees when
    `compoundFees`, less the fees reported to the fee taker; farm rewards go to the wallet and are not in it. This
    restores what v5's `liquiditySlippage` bounded: without it an operator could mint dust and send the principal to
    the wallet, and the chain would follow the dust. The tolerance includes the swap slippage because a swap's loss
    also lowers what can be minted. A mid-flow push that shifts the mint's mix (§6.4 sandwich tests) is now refused
    by this bound even when its value loss is inside the tolerance.

### 6.5 Order v6 changes (on top of the 11-25 plan, Task 1)

- The slippage fields named in §6.4 become `uint64` (read fields become unsigned, the 11-25 rule).
- New top-level `PriceRef[] priceRefs` on `Order`:
  `PriceRef(address token, address nfpm, address pairToken, uint24 fee, int24 tickSpacing)` — enough for the
  adapter to derive the pool. `pairToken` must be the position's token0 or token1. *Builder's call* on exact fields
  per protocol (Algebra has no fee key; Slipstream keys by tickSpacing), documented in §11.
- Required: a `PriceRef` for an out-of-pair exit/harvest `tokenOutAddress` (not token0/token1/native-of-a-pair-token).
  Missing → `MissingPriceRef(token)`.
- Optional for the farm reward: with it, the reward can be swapped (compound, harvest-to-token); without it, the
  reward is pass-through only (§6.4). Consequence: compounding the rewards of a staked position needs a one-hop pool
  from the reward to token0 or token1. Pairs without one (e.g. a Base Slipstream pair with no AERO pool on either
  side) cannot auto-compound until two-hop refs exist.

### 6.6 Repetition: time-buffer spacing

No trigger is checked on-chain (11-25 §3), so without a bound a compromised operator could run a recurring rebalance
in every block, each run losing up to the tolerance on the whole position (at 1%, ~70 runs take half of it: under
3 minutes on Base). The bound is the spacing the user's signed `timeBuffer` already implies.

*Update 2026-12-02: the trigger is now checked on-chain at execution (`2026-12-02-router-trigger-check-design.md`); this spacing bound still applies on top of it.*

- **Rule:** for a **recurring rebalance**, require
  `block.timestamp >= lastRunAt[keccak(account, nfpm, lineageRoot)] + min(timeBuffer, 12 h)`, else revert
  `TooSoon()`; after a successful run, `lastRunAt = block.timestamp`. Keyed by lineage root, so the new tokenIds that
  rebalances mint share one clock. The first run of a lineage (`lastRunAt == 0`) passes.
- **Why it never blocks a real rebalance:** lp-auto-txn fires a rebalance only when the price stayed outside the
  *current* position's band for the whole `timeBuffer` (`heldOutOfBand`, `lp-auto-txn/service/triggerer/matcher.go`),
  and at the previous run the price was inside the new range, so the next real trigger is at least `timeBuffer` later.
  `12 h` is the backend's own clamp (`maxTimeBuffer`); the contract uses the same one. Edge: a candle that closes
  outside the new band in the rebalance's own block could let the backend fire a few seconds early, so the backend
  must not fire before `lastRunAt + min(timeBuffer, 12 h)` (§8). *My call*: no slack in the contract.
- **`timeBuffer == 0`:** no spacing; such an order is unguarded against repetition, as the user signed it. *My call*
  (a small floor such as 1 min was offered, not chosen).
- **Other types:** compound and harvest are not spaced: they touch only earnings, which the first run collects, so a
  repeat has ~nothing to take. Exit, range order and non-recurring rebalance are one-shot (11-25).
- `timeBuffer` becomes a read field: in v6 it turns `uint64` (11-25 rule for fields compared by order; v5 has
  `int64`), and moves from 11-25 §6.5's "not checked" list.
- Replaces the daily loss budget of the earlier drafts (user, 2026-12-01: too restrictive for real rebalancing).

**Worst cases, stated once:** operator only → per run ≤ signed tolerance (+ up to ~D of TWAP lag in a fast market);
recurring rebalance at most once per `min(timeBuffer, 12 h)` (e.g. 1% tolerance, 10 min buffer → ~6% per hour;
`timeBuffer = 0` → unbounded); compound/harvest ≤ tolerance on earnings; one-shots once each. Operator + a pool held
X% off for 60 s → about X% per run on that position (§3).

### 6.7 Storage and size

- Router-own: `lastRunAt` per lineage (one slot; may sit beside 11-25's lineage storage).
- `RouterStorage` (append-only): per-call `earnings` (token → amount, plus a token list) and 11-25's
  `mintedTokenId`; cleared by the router after the flow.
- Router ≤ 24,576 B; it is 18,393 B today and the 11-25 work comes first. The router keeps only what must write or
  delegatecall: the `ensureObservations` calls, the flow, the `lastRunAt` and order-state writes, and the events. **The
  pre/post snapshots may move into the staticcalled validator or a sibling `PriceGuard`** (*my call*, builder check):
  the router staticcalls it before the flow (it returns an encoded snapshot the router holds in memory) and after
  (snapshot in, verdict out). The adapter views it needs (`position`, pool state, `pool`, `twapTick`)
  become directly callable, as `twapTick` already is. Trust is unchanged: the guard is replaceable only by ADMIN
  until `lock()`, and ADMIN before lock is already out of scope (§3). Validator vs `PriceGuard`: *builder's call* by
  size.
- CoreMint and CoreModify each gain one `ensureObservations` delegatecall on their user paths.

## 7. Constraints

- solc 0.8.15, no via-IR, no transient storage (london target); every contract ≤ 24,576 B.
- Fork tests per the router spec; `FOUNDRY_EVM_VERSION=cancun` for Aero.
- Gas: two `observe` calls and one `slot0` per priced pool, a few balance reads, plus a one-time bump per pool.
  Measure on a Base fork and record in §11.

## 8. Backend and frontend requirements

No price service and no bump job. What lp-auto-txn and the frontend must do:

- **Sign:** v6 typed data; the guard does not cap slippage, so keep signed defaults sane; attach a `PriceRef` for an out-of-pair exit/harvest
  token (and for the farm reward when the pair has a one-hop pool for it).
- **`TwapWarming`:** a successful transaction that did nothing. Retry the same run after `W`; do not mark the order
  executed.
- **`PriceDeviation` or a value-check revert:** retry on the next block (2 s on Base), with no backoff, while the
  trigger still holds. During a fast market this is what decides how late a stop-loss lands.
- **Triggerer:** never fire a recurring rebalance before the last execution + `min(timeBuffer, 12 h)`, so the
  on-chain spacing (§6.6) never rejects a real run.
- **Gas estimates** for user mints/zaps include the one-time bump on a pool below `T`.

## 9. Testing

Unit: TWAP tick per adapter (negative-tick rounding, `observe` failure); spot gate edges ±D; `ensureObservations`
(below target → bump; warming → not ready, no write; full-and-short ring → doubles, capped; Algebra paths);
bump-and-stop writes nothing but the bump and the event; value check per action, including a forged swap with
`amountOutMin = 1` (reverts), a mint after a pool push (reverts), fees charged at max (passes), a token sent outside
the value set (not counted); spacing: a recurring rebalance before `lastRunAt + min(timeBuffer, 12 h)` reverts, at it passes, a buffer over 12 h is clamped, `timeBuffer = 0` is unspaced, compound/harvest/one-shots are unaffected, and a minted tokenId shares its lineage's clock; `PriceRef` derivation
rejects a non-factory pool.
Fork: Uni v3 (Arbitrum) and Aero (Base) end to end: a fresh cardinality-1 pool warms (stop), then runs after `W`;
honest runs pass; a sandwich reproduced on fork reverts.

## 10. Evidence

TWAP study, 2026-11-25 (20 pools, Base + Arbitrum, 7 days; Base 22 days): all 20 pools serve `observe` at
60/300/1800 s; W=60/D=200 false-blocks ≤0.2% of big-move time on blue chips (p95 wait 18 s), ~1.4% on new pairs
(p95 46 s); a cardinality-1 pool only passes `observe(60)` when idle; bump cost ~22.5k gas per slot. Calm week; BSC
history not measured. The study's raw tables were lost with the scratchpad (2026-12-01); this line is what remains.

Crash replay, 2025-10-10 20:00–24:00 UTC (the liquidation cascade), Base, from every Swap event's tick. "Blocked" =
`|spot − twap(60)| > 200` (the §6.1 spot gate; also the 11-30 draft's signed-price check with a fresh price):

| Pool | Move in window | Worst 60 s | Blocked of 4 h (fresh / 15 s old) | Longest wait | Price move during it |
|---|---|---|---|---|---|
| Uni v3 WETH/USDC 5 bp | −14% | 4.9% | 40 s / 12 s | 12 s | −1.0% |
| Aero WETH/USDC | −14% | 5.0% | 40 s / 12 s | 12 s | −0.1% |
| Uni v3 cbBTC/USDC 5 bp | −14% | 6.5% | 80 s / 6 s | 22 s | +0.7% |
| Aero WETH/cbBTC (ratio) | ±5% | 5.0% | 42 s / 10 s | 26 s | +1.4% |
| Aero AERO/WETH | −35% | 21% | 290 s / 180 s | 116 s | +0.1% |
| Uni v3 VIRTUAL/WETH 1% (thin) | −40% | 44% | 284 s / 106 s | 100 s | −29% |

A jump of J ticks blocks for `W × (1 − D/J)` seconds, so a wait never exceeds W after the last jump. Wider D or
shorter W barely helps thin pools (VIRTUAL: D=500 still waits 90 s; W=30 waits 46 s, −20%). For comparison, today's
AutoExit already waits the user's own `timeBuffer`, and triggerer lag reached ~8.5 min (bsc) and up to 30 min
(robinhood) in 2026-11.

Prior art: Revert Lend (on-chain config, spot trigger, 60 s/200-tick spot-vs-TWAP gate, min-out from spot ×
slippage; compound swaps with min 0; mint mins 0); vfat Sickle (slippage "ADVISORY, NOT ENFORCED ON-CHAIN").

## 11. As built

Branch `feat/v3-router-enforcement`. Test run at the end of the branch: 474 tests passed, 0 failed, 0 skipped (474 total tests), 38 suites (`FOUNDRY_EVM_VERSION=cancun forge test`); router suite 398 passed (`--match-path "test/router/**"`).

**Deployed (script).** `PriceGuard(200)` (200-tick spot-vs-TWAP gate; no slippage cap since 2026-12-09) and
`setPriceGuard`; `Deployment.priceGuard`. Uni-like adapters take the observation target: `UniV3Adapter` and
`AerodromeAdapter` as `constructor(uint16 observationTarget_)`, `RamsesV3Adapter` as `(observationTarget_, voter)`
(`RAMSES_VOTER`). `AlgebraIntegralAdapter` takes its trusted custom-pool deployers (`INTEGRAL_CUSTOM_DEPLOYERS`,
up to 4). The target comes from
`_observationTarget()`: chain 1 -> 8, 10 -> 40, 56 -> 75, 137 -> 40, 999 -> 75, 8453 -> 40, 42161 -> 75; any other chain reads
`OBSERVATION_TARGET` (the script reverts when unset, or when 0 or above 100; resolved before the broadcast starts).
A pool writes at most one observation per block timestamp (whole seconds), so 75 slots cover the 60 s window on any
chain; BSC's 100 and Arbitrum's 300 (and the old 2,000 bound: ~44.5M gas, over EIP-7825's 2^24 per-transaction cap)
were corrected 2026-12-08 after PR #66 review R9.
Growth cap is `4 x target`, at most 20 slots per call. Algebra V1 and Integral adapters take no target. The router links the external library
`AutomationPrice`; forge deploys and links it in the broadcast (verification needs
`--libraries src/router/price/AutomationPrice.sol:AutomationPrice:<addr>`; `Verify.s.sol` now emits it).

**Sizes** (runtime bytes, limit 24,576): V3UtilsRouter 24,554 (22 B margin; unchanged since the task that moved the
orchestration out), AutomationPrice 7,856, PriceGuard 13,507, OrderValidator 11,395 (after the final-review fixes), UniV3Adapter 9,312,
AerodromeAdapter 8,951, RamsesV3Adapter 8,850, AlgebraV1Adapter 7,775, AlgebraIntegralAdapter 8,062.

**Gas** (`executeAutomation`, fork gas report): AUTO_EXIT honest exit 916,444; AUTO_COMPOUND 1,021,791; AUTO_ADJUST
(rebalance) up to 1,303,253. One-time cardinality growth (`increaseObservationCardinalityNext`) comes on top for the
first user or automation touch of a pool.

**Storage.** Router-own: `_priceGuard` (slot 9, packed after `_initialized`) and `_lastRunAt` (slot 10,
`mapping(bytes32 => uint64)`, key = keccak(account, nfpm, root)). `RouterStorage` appends `address[] earnedTokens` and
`uint256[] earnedAmounts` after `mintedTokenId`, then `address[] feeTokens` and `uint256[] feeAmounts`; the router
passes them to the guard and deletes them each run.

**Final-review fixes (2026-12-02).**
- F1, RangeCheck: the clamp is derived from the EXPECTED range, not from the operator's. PRICE no longer exempts a
  range that touches MIN/MAX (the width rule `|width - expected| <= 2s` always applies; the expected range already
  carries its own clamp). TICK/RATIO accept a narrower clamped range only if it touches a bound the anchored expected
  range also reaches (RATIO: a bound within `base + s` of the tick), and never a bound it does not reach.
- F2, fee taker credit: `FlowReport.fee` (called from `CoreBase._payFees`, so every fee path) records the fees a flow
  actually sent; `IPriceGuard.check` takes `feeTokens`/`feeAmounts`; per value-set token the fee taker's gain counts
  up to the reported sum of that token, so a swap paid out to the fee taker is a loss even after `setFeeTaker`. When
  `feeTaker == account` it is counted once, as the account. Router size unchanged (the code is in the modules and the
  guard).
- F3: a fork test pushes the pool 6% from a swap step in mid-flow (after the spot gate) and the run reverts
  `ValueLoss`. A 1.5% push on a 2,000 USDC leg stays inside the signed 1% of the position, by design.
- Dust earnings: a compound or harvest on a tiny `valueIn` can revert when rounding exceeds the tolerance (the
  backend's USD threshold avoids it).

**Observations layout.** `observations(uint256)` returns `(uint32 blockTimestamp, int56, uint160, bool initialized)`
on Uni, Slipstream and Ramses alike (confirmed on the Ramses HyperEVM fork); only words 0 and 3 are read, by raw
`staticcall` (`UniOracleLib`). `slot0` is decoded only up to word 4 because the tail differs across forks.

**Deviations from this spec.**
- `TWAP_WINDOW = 60` is a constant in `src/router/price/PriceConstants.sol` (with `MAX_TIME_BUFFER = 43200`), shared by
  router, adapters and guard, not a validator immutable.
- `weth` reaches the validator as `PositionView.weth`, appended after `reward`.
- The price orchestration (priceRef decode, pool resolution, `ensureObservations` loop, `TwapWarming`, `GuardRequest`
  build, the two guard staticcalls, earned arrays) is the external library `AutomationPrice`, DELEGATECALL-linked, to
  keep the router under the size limit. It writes no router-own storage; `lastRunAt`, `priceGuard` and the calls into
  the library stay in the router. `TwapWarming` is declared in the router as well, for its ABI.
- `PriceGuard` does not check `order.tokenId == r.tokenId`: orders name the lineage root and run on minted
  descendants, and the router enforces lineage. The guard still binds the order hash and the request hash.
- Extra errors: `GuardMismatch` (snapshot does not match the order/request) and `InvalidPriceRef`. Native `PriceRef`s
  (`token == address(0)`) are rejected by both guard and validator (`BadPriceRef`), because native would be counted
  twice when `weth` is in the value set; native is priced as `weth` and counted once.
- The ring only grows when it is full (`card >= next`), which warming needs; growth is capped at `4 x target`.
- Algebra Integral pools with no oracle plugin revert `TwapUnavailable(pool)` from `ensureObservations` and never
  become ready (spec 6.2). Automation on such NFPMs stops (fail closed); manual router flows are unaffected. The
  Avalanche Integral fixture uses a farming/fee plugin without `getTimepoints`. **Accepted (user, 2026-12-02)** after
  measuring production: THENA V3 (BSC, `0x643b…`) pools, base and custom-deployer, all serve 60 s `getTimepoints`, so
  its automation works; Blackhole CL (Avalanche, `0x3fed…`) plugins have no oracle at all, so its automation fails
  closed, but the Avalanche triggerer showed 0 active orders on all 20 Blackhole pools it saw (all 40 Avalanche orders
  sit on Uniswap v3 pools; ~3 h log window). Follow-up: the frontend stops offering automation for Blackhole CL
  positions. If Blackhole later attaches an oracle plugin, automation works with no code change. Pricing such pools
  from another DEX's pool of the same pair is the path if Blackhole automation is wanted later. Note: a plugin
  factory's bytecode is not a reliable test (THENA's has no `getTimepoints` selector, yet its pools do); check pools.
- *Added 2026-12-10 (PR #66 review, user decision):* a custom pool's deployer picks its oracle plugin, and on some
  chains (Avalanche) anyone can create a custom pool for any pair with a plugin that serves a made-up TWAP. So
  `AlgebraIntegralAdapter.ensureObservations` reverts `UntrustedOracle(pool)` for a custom pool whose deployer is not
  on the adapter's allowlist (up to 4, set at construction from `INTEGRAL_CUSTOM_DEPLOYERS`); default pools are always
  trusted. Every priced pool goes through `ensureObservations` first, so this covers `poolTicks` too. **Deploy:** the
  BSC deploy must list THENA's custom deployers, or THENA custom-pool automation stops; Avalanche's observed
  Blackhole deployer is `0xDcFc…5d29` (its pools have no oracle anyway).
- A warming run (`TwapWarming`) leaves the order fully unused: one-shot, supersede, lineage and `lastRunAt` untouched.
- Round-trip quote test (`PriceMath`) uses one tick with base/quote swapped (the plan's version double-inverted).
- Time-buffer spacing is `min(timeBuffer, MAX_TIME_BUFFER)` after the last recurring run.

**Known limitations.**
- Same-depth lineage cousin if an account refills an emptied position (see the order-validation spec, section 10).
- No test pins the user-path swallow of a reverting `ensureObservations` (Integral without an oracle); `_bump`
  forwards unbounded gas; Integral `ready` is always true when it returns (vestigial); no test of the high-tick
  (`ratioX128`) quote branch; `PriceGuard` compares only
  token addresses (not the full `PoolKey`) for a minted position.
- Verification of the uni, aerodrome and ramses adapters needs `OBSERVATION_TARGET` set to the deployed value.

**Follow-ups for lp-auto-txn / FE (spec 8).** Sign v6 with sane slippage defaults (no on-chain cap) and `PriceRef`s; treat
`TwapWarming` as "not run, retry after 60 s"; retry a value-check revert every block; never fire a recurring rebalance
before the last run + `min(timeBuffer, 12 h)`; gas estimates include the one-time bump.
