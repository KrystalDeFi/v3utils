# Router trigger-condition check at execution — Implementation Plan

> **Historical: the plan as written, not the code as built.** It is not updated after implementation; later
> review fixes changed parts of it. For what was built and how to deploy it, use the spec's as-built section
> (`docs/superpowers/specs/2026-12-02-router-trigger-check-design.md`), the deploy script and `sample.env`.

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** `executeAutomation` reverts `ConditionNotMet` when a rebalance / auto-exit / range-order condition does not hold at the pool's current price, using the triggerer's own reference price (recorded on-chain for recurring runs).

**Architecture:** A pure `TriggerCheck` library mirrors lp-auto-txn's `matcher.go` math and is called by the staticcalled `OrderValidator`. The router's `_validate` body moves into the `AutomationPrice` library (freeing router bytes), which also fills a new `PositionView.refSqrtPriceX96` from a new `RouterStorage` mapping. `AutomationPrice.check` records the post-flow spot price for recurring rebalances and emits `ReferencePriceRecorded`. Parity is pinned by JSON vectors generated from the Go functions.

**Tech Stack:** Solidity 0.8.15 (foundry, `foundry.toml` default profile), forge-std JSON cheatcodes, Go 1.24 (lp-auto-txn, for vectors only).

**Spec:** `docs/superpowers/specs/2026-12-02-router-trigger-check-design.md` (read it first; section refs below are to it). Earlier: `2026-11-25-router-order-validation-design.md`, `2026-11-30-router-price-enforcement-design.md`.

**Worktrees:**
- v3utils: `~/workspace/krystal/.claude/worktrees/v3utils-router-enforcement` (branch `feat/v3-router-enforcement`, PR #66). All paths below are relative to it unless prefixed.
- krystal-core-services (Task 1 only): create with
  `git -C ~/projects/krystal-core-services fetch origin master && git -C ~/projects/krystal-core-services worktree add ~/workspace/krystal/.claude/worktrees/krystal-core-services-trigger-vectors -b feat/router-trigger-parity-vectors origin/master`

## Global Constraints

- `V3UtilsRouter` runtime ≤ 24,576 B (`test/router/Selectors.t.sol` asserts it; it is 24,554 B before this plan).
- `RouterStorage.Layout` is append-only: new fields go after `feeAmounts`.
- The contract must accept every run Go accepts at the same price and reference; `tick_offset`, `price_offset`, range order exact; `token_ratio` lenient by ≤ 1 tick, never stricter (§6.4).
- Comparisons: tick `>` / `<` (strict); price `>` / `<` (strict); ratio `>=` / `<=`; range order `tick > tickUpper` (zeroToOne) / `tick < tickLower`.
- Current tick = `TickMath.getTickAtSqrtRatio(v.sqrtPriceX96)`, never `v.tick`.
- `TriggerCheck` never reverts for any `sqrtPriceX96` in `[MIN_SQRT_RATIO, MAX_SQRT_RATIO)` and any offsets; invalid references yield "no match" (below).
- Reference domain (plan decision, documented in the as-built): a reference `ref` is used only when `0 < ref < 2^160`. Negative or zero signed `int160` → `tick_offset` and `price_offset` do not match. For `tick_offset` additionally `MIN_SQRT_RATIO ≤ ref < MAX_SQRT_RATIO` (Go: tick error → no match).
- Record only recurring rebalances (`o.orderType == ORDER_REBALANCE && o.config.rebalanceConfig.recurring`), only under `executeAutomation`, key `keccak256(abi.encode(nfpm, mintedTokenId))`.
- Errors (in `IOrderValidator`): `ConditionNotMet()`, `NoReferencePrice()`. Event (declared in `AutomationPrice` and, for the ABI only, in `V3UtilsRouter`): `ReferencePriceRecorded(address indexed nfpm, uint256 indexed tokenId, uint160 sqrtPriceX96)`.
- Commit messages end with `Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>`. Do not push.

## Review Focus

1. **Price exactly on a tick boundary** (`sqrtPriceX96 == getSqrtRatioAtTick(t)`): current tick is `t`, as Go's `GetTickAtSqrtRatio`; a band edge at `refTick + gte == t` does not match (strict). → Task 2 `test_tickOffset_boundaryStrict`.
2. **Signed reference that is not a price** (`0`, negative `int160`, `≥ MAX_SQRT_RATIO`): no revert, tick/price sub-conditions just don't match, ratio still evaluated. → Task 2 `test_invalidRef_noMatchNoRevert`.
3. **Ratio-only recurring order on a descendant with no record**: must run, not revert `NoReferencePrice` (the reference is only needed for tick/price). → Task 3 `test_rebalance_descendant_ratioOnly_noRecordNeeded`.
4. **Staked (farm) recurring chain**: the reference is recorded for the minted position although the router does not hold it as owner. → Task 4 assertion added to `test_recurringRebalanceChain_staked`.
5. **Auto-exit signed on the root, run on a lineage descendant**: uses the signed reference, ignores any recorded one. → Task 3 `test_exit_descendant_usesSignedRef`.

---

### Task 1: Go parity vectors

**Files (krystal-core-services worktree):**
- Create: `lp-auto-txn/service/triggerer/router_parity_vectors_test.go`
- Output (v3utils): `test/router/fixtures/trigger-parity.json`

**Interfaces:**
- Produces: the fixture, shape exactly:
  ```json
  {
    "counts": {"tick": 0, "price": 0, "ratio": 0},
    "tick":  [{"ref": "<dec>", "gte": 0, "lte": 0, "ok": true, "gteTick": 0, "lteTick": 0}],
    "price": [{"ref": "<dec>", "base": 0, "gte": "<dec>", "lte": "<dec>", "upper": "<dec>", "lower": "<dec>"}],
    "ratio": [{"tl": 0, "tu": 0, "lteX64": "<dec>", "gteX64": "<dec>", "lower": 0, "upper": 0}]
  }
  ```
  `tick` = `getTickLimit(ref, {gte, lte})` (`ok` false on error; then limits 0). `price` = `getPriceLimit(ref, {base, gte, lte})` as `(upper, lower)`. `ratio` = `getRatioTickLimit({LteToken0Ratio: lteX64/2^64, GteToken0Ratio: gteX64/2^64}, {TickLower: tl, TickUpper: tu})` as `(lower, upper)`. Go's disabled sentinels (`MaxInt32`/`MinInt32`, `MaxUint256`/`0`) are written as-is.

- [ ] **Step 1: Write `TestWriteRouterParityVectors`** — `t.Skip` unless env `ROUTER_PARITY_OUT` is set; writes the JSON to that path. Inputs (cartesian products):
  - tick: `ref ∈ {getSqrtRatioAtTick(t), getSqrtRatioAtTick(t)+1 : t ∈ {-887272, -100000, -1, 0, 1, 100000, 887271}} ∪ {0, MAX_SQRT_RATIO}`, `gte, lte ∈ {0, 1, 60, 10000}`.
  - price: `ref ∈ {1, MIN_SQRT_RATIO, 2^96, 3·2^96, 2^128, 2^159−1}`, `base ∈ {0, 1}`, `gte, lte ∈ {0, 1, 2^90, 2^96, 2^127, 2^160, 2^200}`.
  - ratio: `(tl, tu) ∈ {(-600, 600), (100, 160), (-60, 0), (-887220, 887220)}`, `lteX64, gteX64 ∈ {0, 2^62, 2^63, 3·2^62, 2^64, ⌊2^64/3⌋}`.
  Use the package's own `getTickLimit`, `getPriceLimit`, `getRatioTickLimit` and `helper.GetSqrtRatioAtTick` (or the package's equivalent); no re-implementation.
- [ ] **Step 2: Generate**
  Run: `cd ~/workspace/krystal/.claude/worktrees/krystal-core-services-trigger-vectors && ROUTER_PARITY_OUT=$HOME/workspace/krystal/.claude/worktrees/v3utils-router-enforcement/test/router/fixtures/trigger-parity.json go test ./lp-auto-txn/service/triggerer/ -run TestWriteRouterParityVectors -count=1`
  Expected: `ok`; the file exists; `jq '.counts' test/router/fixtures/trigger-parity.json` shows tick 256, price 588, ratio 144.
- [ ] **Step 3: Verify the skip** — `go test ./lp-auto-txn/service/triggerer/ -run TestWriteRouterParityVectors -count=1 -v` without the env shows `SKIP`.
- [ ] **Step 4: Commit both sides**
  ```bash
  git -C ~/workspace/krystal/.claude/worktrees/krystal-core-services-trigger-vectors add lp-auto-txn/service/triggerer/router_parity_vectors_test.go
  git -C ~/workspace/krystal/.claude/worktrees/krystal-core-services-trigger-vectors commit -m "test(lp-auto-txn): generate V3UtilsRouter trigger parity vectors"
  git add test/router/fixtures/trigger-parity.json && git commit -m "test(router): trigger parity vectors from lp-auto-txn matcher"
  ```

### Task 2: `TriggerCheck` library

**Files:**
- Create: `src/router/validator/TriggerCheck.sol`
- Test: `test/router/validator/TriggerCheck.t.sol` (with a `TriggerCheckHarness` exposing each function)

**Interfaces:**
- Consumes: `Condition`, `TickOffsetCondition`, `PriceOffsetCondition`, `TokenRatioCondition` from `src/router/order/OrderV6.sol`; `TickMath` from `v3-core/libraries/TickMath.sol`; the Task 1 fixture.
- Produces (all `internal pure`):
  - `tickLimits(uint256 ref, TickOffsetCondition memory c) returns (bool ok, int256 gteTick, int256 lteTick)` — disabled side = `type(int256).max` / `type(int256).min`; `ok == false` when `ref` is outside `[MIN_SQRT_RATIO, MAX_SQRT_RATIO)`.
  - `priceLimits(uint256 ref, PriceOffsetCondition memory c) returns (bool ok, uint256 upper, uint256 lower)` — Go's `getPriceLimit` incl. `reversePrice` sentinels; `ok == false` when `ref == 0 || ref >= 2^160`.
  - `ratioLimits(TokenRatioCondition memory c, int24 tickLower, int24 tickUpper) returns (int256 lower, int256 upper)` — disabled = `type(int256).min` / `type(int256).max`; `upper = floor(tickUpper − lteX64·w/2^64)`, `lower = ceil(tickLower + (2^64 − gteX64)·w/2^64)`, signed math.
  - `conditionMet(Condition memory c, uint256 ref, uint160 sqrtPriceX96, int24 tickLower, int24 tickUpper) returns (bool)` — any of price / tick / ratio matches (§6.1); `ref` is the already-resolved reference.
  - `rangeOrderMet(bool zeroToOne, int24 tickLower, int24 tickUpper, uint160 sqrtPriceX96) returns (bool)`.
  - `hypot(uint256 a, uint256 b) returns (uint256)` = `⌊√(a²+b²)⌋`; `sqrtDiff(uint256 a, uint256 b) returns (uint256)` = `⌊√max(a²−b², 0)⌋`. Exact for `a < 2^193`, any `b`; when the true result is `≥ 2^255`, return `type(uint256).max` (saturation; decision-equivalent because every valid price is `< 2^160`). Implementation (512-bit square root) is the builder's choice.

- [ ] **Step 1: Write the failing tests**
  - `test_parity_tick` — for every fixture row: `ok` equal; if ok, each side equal, with Go `2147483647` / `-2147483648` ↔ `type(int256).max` / `.min`.
  - `test_parity_price` — for every row with `ref` in `(0, 2^160)`: `upper` equal **or** both `> MAX_SQRT_RATIO`; `lower` equal **or** both `< MIN_SQRT_RATIO`.
  - `test_parity_ratio` — for every row: Go-disabled ↔ disabled; else `upper ∈ [goUpper − 1, goUpper]`, `lower ∈ [goLower, goLower + 1]`.
  - `test_tickOffset_boundaryStrict` — ref = `getSqrtRatioAtTick(0)`, gte 60: `conditionMet` false at `sqrtPriceX96 = getSqrtRatioAtTick(60)`, true at `getSqrtRatioAtTick(61)`; lte 60: false at tick −60, true at −61.
  - `test_priceOffset_strict` — base 0, ref `2^96`, gte `2^90`: false at `hypot(2^96, 2^90)`, true at `+1`.
  - `test_ratio_inclusive` — `(-600, 600)`, lte = `2^62` (0.25), gte = `3·2^62` (0.75): limits `upper = 300`, `lower = −300`; false at ticks −299..299, true at −300 and 300 (inclusive).
  - `test_alwaysTriggered` — lte = gte = `2^64` matches at every tick in `[tl−1000, tu+1000]` (the builder default of Task 3 relies on this).
  - `test_zeroCondition_neverMatches` — an all-zero `Condition` is false at several prices.
  - `test_invalidRef_noMatchNoRevert` — refs `0`, `MAX_SQRT_RATIO`, `2^160 − 1` with non-zero tick and price offsets: no revert; tick sub-condition false; ratio sub-condition still decides.
  - `test_rangeOrder` — zeroToOne: false at tick == tickUpper, true at tickUpper+1; !zeroToOne: false at tickLower, true at tickLower−1.
  - `testFuzz_hypot_exact(uint192 a, uint256 b)` and `testFuzz_sqrtDiff_exact(uint192 a, uint256 b)` — result `r` (unless saturated) satisfies `r² ≤ x < (r+1)²` checked with a 512-bit compare in the test; no revert.
  Read the fixture with `vm.readFile("test/router/fixtures/trigger-parity.json")`, counts from `.counts.*`, fields with `vm.parseJsonString` + `vm.parseUint` / `vm.parseInt` for decimal strings and `vm.parseJsonInt` / `vm.parseJsonBool` otherwise.
- [ ] **Step 2: Run to see them fail** — `forge test --match-path test/router/validator/TriggerCheck.t.sol` → compile error (`TriggerCheck` missing).
- [ ] **Step 3: Implement `TriggerCheck`** per the Interfaces block and §6.1. Price: `P = base == 1 ? 2^192 / ref : ref`; `upper = gte == 0 ? MAX : hypot(P, gte)`; `lower = lte == 0 ? 0 : sqrtDiff(P, lte)`; for base 1 return `(rev(lower), rev(upper))` with `rev(x) = (x == 0 || x == MAX) ? MAX − x : 2^192 / x`.
- [ ] **Step 4: Run** — same command → all pass.
- [ ] **Step 5: Commit** — `git add src/router/validator/TriggerCheck.sol test/router/validator/TriggerCheck.t.sol && git commit -m "feat(router): TriggerCheck mirrors the lp-auto-txn matcher conditions"`

### Task 3: Validator checks the condition

**Files:**
- Modify: `src/router/RouterTypes.sol` (`PositionView`: append `uint160 refSqrtPriceX96;` as the last field)
- Modify: `src/router/interfaces/IOrderValidator.sol` (errors)
- Modify: `src/router/validator/OrderValidator.sol` (`_rebalance`, `_autoExit`, `_rangeOrder`; contract NatSpec)
- Modify: `test/router/order/OrderV6Builder.sol`, `test/router/validator/OrderValidator.t.sol`

**Interfaces:**
- Consumes: Task 2 `conditionMet`, `rangeOrderMet`.
- Produces: `PositionView.refSqrtPriceX96` (0 = no record) — Task 4 fills it. Builder helper `_alwaysTriggered(Condition memory c)` sets `_type = CONDITION_RATIO`, `lteToken0RatioX64 = gteToken0RatioX64 = 2^64`; `_rebalanceOrder` and `_exitOrder` apply it by default.

Reference resolution in `_rebalance`: `o.tokenId == v.tokenId` → signed `uint256(int256(cond.sqrtPriceX96))` if positive, else 0; otherwise `v.refSqrtPriceX96`, and if that is 0 while the tick or price sub-condition is active (any non-zero offset) → `NoReferencePrice()`. `_autoExit` always uses the signed reference. Then `if (!conditionMet(...)) revert ConditionNotMet();` using the **current** position's `tickLower`/`tickUpper`. Range order: `if (!rangeOrderMet(...)) revert ConditionNotMet();`. Order of checks: target first (so `WrongTarget` still wins), condition before fee/swap checks.

- [ ] **Step 1: Write the failing tests** in `OrderValidator.t.sol`:
  - `test_rebalance_conditionNotMet_reverts` — tick_offset ref = `getSqrtRatioAtTick(0)`, gte 60, lte 60, pv at tick 0 → `ConditionNotMet`.
  - `test_rebalance_signedRef_tickOffset_passes` — same order, pv `sqrtPriceX96 = getSqrtRatioAtTick(61)` (and `tick`, range adjusted so `RangeCheck` still passes) → passes.
  - `test_rebalance_descendant_usesRecordedRef` — `o.tokenId = ID − 1`, signed ref at tick 0, `pv.refSqrtPriceX96 = getSqrtRatioAtTick(1000)`, price at tick 1030, gte 60 → `ConditionNotMet` (recorded wins); price at tick 1061 → passes.
  - `test_rebalance_descendant_noRecord_reverts` — same, `refSqrtPriceX96 = 0` → `NoReferencePrice`.
  - `test_rebalance_descendant_ratioOnly_noRecordNeeded` — ratio-only condition that matches, `refSqrtPriceX96 = 0` → passes.
  - `test_exit_conditionNotMet_reverts` and `test_exit_descendant_usesSignedRef` — exit order on `ID − 1` with signed tick_offset ref that matches at the pv price, `pv.refSqrtPriceX96` set to a value that would not match → passes.
  - `test_rangeOrder_notCrossed_reverts` — zeroToOne, pv tick 0 in `[-600, 600)` → `ConditionNotMet`.
  - Migrate the existing range-order tests: set `pv.sqrtPriceX96 = getSqrtRatioAtTick(601)` (zeroToOne) or `(-601)` and `pv.tick` to match, so they keep testing what they tested.
- [ ] **Step 2: Run to see them fail** — `forge test --match-path test/router/validator/OrderValidator.t.sol` → the new tests fail (no `ConditionNotMet` / field missing).
- [ ] **Step 3: Implement** the field, the errors, the builder default and the validator logic above. Replace the contract NatSpec line "Trigger conditions, slippages, ... are not checked" with: price trigger conditions are checked at the current price (spec 2026-12-02); `timeBuffer`, slippages, `minLiquidity` and schedules are not.
- [ ] **Step 4: Run** — `forge test --match-path 'test/router/validator/*'` → all pass. Then `forge test --match-path test/router/order/OrderHashV6.t.sol` → pass (the fixture hash does not use the builder).
- [ ] **Step 5: Commit** — `git commit -am "feat(router): validator reverts ConditionNotMet when the trigger no longer holds"` (add new files explicitly if any).

### Task 4: Record the reference; feed it to the validator

**Files:**
- Modify: `src/router/RouterStorage.sol` (append `mapping(bytes32 => uint160) refSqrtPriceX96;` after `feeAmounts`, doc: written only by `AutomationPrice` under `executeAutomation`)
- Modify: `src/router/price/AutomationPrice.sol` (new `validate`, recording in `check`, event)
- Modify: `src/router/V3UtilsRouter.sol` (`_validate` body → one library call; event declaration for the ABI)
- Test: `test/router/Automation.t.sol`, `test/router/Selectors.t.sol` (size only, should already cover)

**Interfaces:**
- Consumes: Task 3 `PositionView.refSqrtPriceX96`, `IOrderValidator.validate`.
- Produces:
  - `AutomationPrice.validate(address validator, address nfpm, uint256 tokenId, bool staked, uint8 action, bytes calldata actionData, bytes calldata order) external` — exactly today's `_validate` body (incl. `NoOrderValidator` when `validator == address(0)`), plus `v.refSqrtPriceX96 = s.refSqrtPriceX96[keccak256(abi.encode(nfpm, tokenId))]`. Router: `_validate` becomes `AutomationPrice.validate(_orderValidator, nfpm, tokenId, staked, action, actionData, order);` (or inline at the call site, whichever is smaller).
  - In `AutomationPrice.check`, after the guard call and before returning: if `s.mintedTokenId != 0` and the decoded order is a recurring rebalance, read the minted position's pool spot via `IAdapter.position(nfpm, minted)` → `IAdapter.poolState(nfpm, key)` (delegatecall, like `_positionKey`), store it under `keccak256(abi.encode(r.nfpm, minted))`, emit `ReferencePriceRecorded(r.nfpm, minted, sqrtPriceX96)`.

- [ ] **Step 1: Write the failing fork tests** in `Automation.t.sol` (shared suite, so both Arbitrum and Base run them):
  - In `test_recurringRebalanceChain_endToEnd`: after each automated run, the recorded event's `sqrtPriceX96` equals the pool's spot read right after the call (adapter `poolState` or the pool's `slot0`), and its `tokenId` is the minted one.
  - `test_oneShotRebalance_recordsNothing` — a non-recurring order: no `ReferencePriceRecorded` log.
  - `test_recurring_movedBack_revertsConditionNotMet` — recurring order with `_type = CONDITION_TICK`, signed ref = `getSqrtRatioAtTick(currentTick − 1000)` rounded to a valid price, gte 500, lte 0: run 1 on R passes; run 2 on R1 (recorded ref ≈ current price) reverts `IOrderValidator.ConditionNotMet`; push the pool price up > 500 ticks with a swap through the pool, `vm.warp` past the 60 s TWAP window (so the 11-30 spot gate passes), and run 2 passes.
  - In `test_recurringRebalanceChain_staked`: the minted positions get records too.
- [ ] **Step 2: Run to see them fail** — `forge test --match-path test/router/Automation.t.sol` → new assertions fail (no event / no revert).
- [ ] **Step 3: Implement** storage, library `validate`, recording, router call and event declaration.
- [ ] **Step 4: Run** — `forge test --match-path test/router/Automation.t.sol` → pass; `forge test --match-path test/router/Selectors.t.sol` → pass; `forge build --sizes | grep -E "V3UtilsRouter|AutomationPrice|OrderValidator"` → router < 24,576.
- [ ] **Step 5: Commit** — `git commit -am "feat(router): record recurring rebalance reference price and pass it to the validator"`

### Task 5: Full suite and as-built

**Files:**
- Modify: `docs/superpowers/specs/2026-12-02-router-trigger-check-design.md` (new `## 11. As built`)
- Modify: `docs/superpowers/specs/2026-11-25-router-order-validation-design.md` §3 and `2026-11-30-router-price-enforcement-design.md` §6.6 — one line each pointing to the 12-02 spec where they say no trigger is checked on-chain.

- [ ] **Step 1: Run everything** — `forge test` → all pass (record the count; it was 487 before). `forge fmt --check` → clean.
- [ ] **Step 2: Write the as-built section** — sizes (router, `AutomationPrice`, `OrderValidator`), test count, the reference-domain rule from Global Constraints, the error/event names, the gas of one recording (from a `-vvvv` trace or `gasleft()` diff in the fork test), and the krystal-core-services branch holding the vector generator.
- [ ] **Step 3: Commit** — `git add docs/superpowers/specs && git commit -m "docs(router): trigger check as built"`
