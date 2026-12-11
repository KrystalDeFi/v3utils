# Router Price Enforcement Implementation Plan

> **Historical: the plan as written, not the code as built.** It is not updated after implementation; later
> review fixes changed parts of it. For what was built and how to deploy it, use the spec's as-built section
> (`docs/superpowers/specs/2026-11-30-router-price-enforcement-design.md`), the deploy script and `sample.env`.
> Superseded here: `PriceGuard` has no `maxSlippageX64` (it is `PriceGuard(200)`; the signed slippage is
> enforced uncapped since 2026-12-09); observation targets are 75 on BSC, Arbitrum and HyperEVM
> (`OBSERVATION_TARGET` 1..100 elsewhere); growth adds at most 20 slots per call.

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** An automated run can only lose the user up to their signed slippage, valued at 60 s pool TWAPs; pools grow
their own oracle history through our contracts; a recurring rebalance runs at most once per signed `timeBuffer`.

**Architecture:** Adapters gain an oracle surface (`ensureObservations` writes; `poolTicks` / `positionView` are plain
views). A new stateless `PriceGuard` (staticcalled, registered like `OrderValidator`, frozen by `lock()`) takes the
pre-run snapshot, applies the spot gate and the slippage cap, and after the flow runs the whole-action value check.
The router resolves and warms the priced pools ("bump and stop"), enforces time-buffer spacing, and passes the
guard what flows reported (fees collected, rewards claimed) through new `RouterStorage` fields.

**Tech Stack:** Solidity 0.8.15, Foundry, `v3-core` `TickMath`/`FullMath`, `v3-periphery` `OracleLibrary`
(`getQuoteAtTick`) and `LiquidityAmounts`.

**Spec:** `docs/superpowers/specs/2026-11-30-router-price-enforcement-design.md` (on top of
`2026-11-25-router-order-validation-design.md`).

**Precondition:** `docs/superpowers/plans/2026-11-25-router-order-validation.md` Tasks 1–6 are done (its Task 1 already
carries the v6 changes this spec needs: `uint64` slippages and `timeBuffer`, `PriceRef[] priceRefs`). Its Task 7
(deploy, PR) runs merged with this plan's Task 7.

## Global Constraints

- solc 0.8.15, optimizer 200 runs, no via-IR, london target (no transient storage). Every contract ≤ 24,576 B; if the
  router does not fit: **stop and raise it** (spec §6.7).
- `TWAP_WINDOW = 60` s, a constant in `src/router/price/PriceConstants.sol` shared by router, adapters and guard
  (spec says "validator immutable"; a constant is the as-built deviation, record it in §11).
- `MAX_TIME_BUFFER = 43200` (12 h, lp-auto-txn's `maxTimeBuffer`), same file.
- `PriceGuard` immutables, deploy values: `maxDeviationTicks = 200`, `maxSlippageX64 = 922337203685477580` (5%).
- Observation target per chain (Uni-like adapter immutable, `ceil(1.25 × 60 / blockTime)`): Ethereum 1 → 8,
  Optimism 10 → 40, BSC 56 → 100, Polygon 137 → 40, Base 8453 → 40, Arbitrum 42161 → 300; others from env
  `OBSERVATION_TARGET` (script reverts if unset). Growth cap `4 × target`.
- `RouterStorage` is append-only: after 11-25's `mintedTokenId` append `address[] earnedTokens; uint256[] earnedAmounts;`.
- Router-own storage additions: `priceGuard` (address), `lastRunAt` (`mapping(bytes32 => uint64)`).
- `PriceGuard` is called by `staticcall` only and holds no state. The only new writes outside the router are
  adapters' `increaseObservationCardinalityNext` calls.
- Fork tests: `FOUNDRY_EVM_VERSION=cancun` for Base/Aero; never `makeAddr("user")` on Base (7702).
- Commit messages end with `Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>`.

## Review Focus

1. **ENSHRINED-native chain:** `weth` is a view of native, so the account's value must count it once → Task 3
   `test_enshrined_nativeCountedOnce`.
2. **Position fully out of range at the fair price** (all token0 or all token1): PV must use the clamped amounts, not
   revert → Task 2 `test_amountsAt_outOfRange`.
3. **Farm reward that is also a pool token** (staked AERO/USDC): emissions are reported once as earnings and arrive
   once in the account → Task 6 `test_auto_exit_staked_rewardIsPoolToken_passes`.
4. **A warming run** must leave the order fully unused (one-shot, supersede, lineage, `lastRunAt`) → Task 5
   `test_auto_warming_writesNothing`.
5. **Exit to native when `weth` is token0** must be valued (native priced as `weth`) → Task 3
   `test_check_exitToNative_valued`.

---

### Task 1: Adapter oracle surface

**Files:**
- Create: `src/router/price/PriceConstants.sol`, `src/router/price/UniOracleLib.sol`
- Modify: `src/router/interfaces/IAdapter.sol`, `src/router/IRouterErrors.sol`,
  `src/router/adapters/{AdapterBase,UniV3Adapter,AerodromeAdapter,RamsesV3Adapter,AlgebraV1Adapter,AlgebraIntegralAdapter}.sol`
- Create: `test/router/price/MockOraclePool.sol`, `test/router/price/UniOracleLib.t.sol`
- Modify: `test/router/adapters/AdapterConformance.sol` and the five adapter suites (constructor args)

**Interfaces:**
- Produces: `library PriceConstants { uint32 internal constant TWAP_WINDOW = 60; uint32 internal constant MAX_TIME_BUFFER = 43200; }`
- Produces (IRouterErrors): `error TwapUnavailable(address pool);`
- Produces (IAdapter):
  - `function ensureObservations(address nfpm, PoolKey calldata key) external payable returns (address pool, bool ready);`
    — `onlyDelegateCall`; resolves the pool like `pool(nfpm, key)`; a zero pool reverts `TwapUnavailable(address(0))`.
  - `function poolTicks(address pool) external view returns (int24 spot, int24 twap);` — **no delegatecall guard**;
    `twap` is the 60 s arithmetic-mean tick rounded toward −∞; reverts `TwapUnavailable(pool)` when history is short.
  - `function positionView(address nfpm, uint256 tokenId) external view returns (Position memory);` — no guard;
    `_position` as a view.
- Produces: `library UniOracleLib` for Uni v3, Pancake v3, Slipstream, Ramses pools:
  `function ensure(address pool, uint16 target) internal returns (bool ready)`;
  `function ticks(address pool) internal view returns (int24 spot, int24 twap)`.
  Reads by raw `staticcall`, decoding only the words it needs: `slot0()` words 1–4 (`tick`, `observationIndex`,
  `observationCardinality`, `observationCardinalityNext`; layouts differ after word 4), `observe(uint32[])`,
  `observations(uint256)` words 0 and 3 (`blockTimestamp`, `initialized`; verify Ramses on fork, Step 4).
- Uni-like adapters get `constructor(uint16 observationTarget_)` and `observationTarget() view returns (uint16)`.

`ensure` (spec §6.2): if `cardinalityNext < target` → `increaseObservationCardinalityNext(target)`; else if
`observe([60, 0])` fails and the slot at `(index + 1) % cardinality` is initialized and younger than 60 s → grow to
`min(2 × cardinalityNext, 4 × target)`; return whether `observe([60, 0])` succeeds now.
Algebra V1: `ensureObservations` returns `(pool, true)`, `poolTicks` from `getTimepoints([60, 0])` and
`globalState()` word 1. Algebra Integral: twap from `plugin()`'s `getTimepoints([60, 0])` (first return array);
`ready` = that call succeeds; no plugin → `poolTicks` reverts `TwapUnavailable`, `ensureObservations` returns false.

- [ ] **Step 1: Failing unit tests** (`UniOracleLib.t.sol` on `MockOraclePool`, which implements `slot0`, `observe`,
  `observations`, `increaseObservationCardinalityNext` with a settable ring):
  `test_ensure_belowTarget_bumpsToTarget` (cardNext 1 → 40, returns false), `test_ensure_warming_noWrite`
  (cardNext 40, ring not full, observe fails → no bump, false), `test_ensure_fullAndShort_doubles` (cardNext 40, ring
  full, oldest 30 s old → 80), `test_ensure_growthCapped` (cardNext 150, target 40 → 160), `test_ensure_ready_noWrite`,
  `test_ticks_negativeMeanRoundsDown` (cumulatives giving −7.5 ⇒ −8; −120/60 ⇒ −2), `test_ticks_shortHistory_reverts`.
- [ ] **Step 2: Failing fork tests** in `AdapterConformance`: `test_conformance_poolTicks` (spot equals the pool's
  current tick; `|spot − twap|` < 2000 on the fixture pool), `test_conformance_positionView_matchesPosition`;
  Uni and Aero suites only: `test_conformance_freshPool_warmsThenReady` — create and initialize a new pool via the
  factory (cardinality 1), `ensureObservations` → `(pool, false)` and `observationCardinalityNext == target`; do one
  swap, `vm.warp(+61)`, one swap → `poolTicks` succeeds.
- [ ] **Step 3: Run** `forge test --match-path 'test/router/price/*.t.sol'` and
  `FOUNDRY_EVM_VERSION=cancun forge test --match-path 'test/router/adapters/*.t.sol'` → FAIL.
- [ ] **Step 4: Implement**; on the Ramses fork confirm the `observations` word positions (adjust the decode if not
  `(uint32, int56, uint160, bool, …)`) and note it in a code comment.
- [ ] **Step 5: Run** both commands → PASS.
- [ ] **Step 6: Commit** — `feat(router): adapter oracle surface (ensureObservations, poolTicks, positionView)`

---

### Task 2: `PriceMath`

**Files:**
- Create: `src/router/price/PriceMath.sol`, `test/router/price/PriceMath.t.sol`

**Interfaces:**
- Produces (IRouterErrors): `error AmountTooLarge();`
- Produces: `library PriceMath`:
  - `function quote(int24 tick, uint256 amount, address base, address quote_) internal pure returns (uint256)` —
    `OracleLibrary.getQuoteAtTick`; `amount > type(uint128).max` reverts `AmountTooLarge`; `base == quote_` returns
    `amount`.
  - `function amountsAt(int24 fairTick, int24 tickLower, int24 tickUpper, uint128 liquidity) internal pure returns (uint256 amount0, uint256 amount1)`
    — `LiquidityAmounts.getAmountsForLiquidity` at `TickMath.getSqrtRatioAtTick(fairTick)`.

- [ ] **Step 1: Failing tests**: `test_quote_tick0_isOneToOne`, `test_quote_inverse_roundTripWithin1bp`
  (quote at tick t then −t), `test_quote_tooLarge_reverts`, `test_amountsAt_inRange_matchesPool` (vs
  `SqrtPriceMath` amounts for the same L), `test_amountsAt_outOfRange` (fair tick below lower → only token0; above
  upper → only token1; no revert), `testFuzz_amountsAt_noRevert(int24 fairTick, int24 lo, int24 hi, uint128 L)` (ticks
  bounded to `[MIN_TICK, MAX_TICK]`, `lo < hi`).
- [ ] **Step 2: Run** `forge test --match-path test/router/price/PriceMath.t.sol` → FAIL. **Step 3: Implement.**
  **Step 4: Run** → PASS.
- [ ] **Step 5: Commit** — `feat(router): PriceMath (TWAP quotes and fair-price position amounts)`

---

### Task 3: `PriceGuard`

**Files:**
- Create: `src/router/interfaces/IPriceGuard.sol`, `src/router/price/PriceGuard.sol`
- Create: `test/router/price/PriceGuard.t.sol`, `test/router/price/MockPriceAdapter.sol` (settable `poolTicks` per
  pool and `positionView` per id)

**Interfaces:**
- Consumes: `OrderV6` (11-25 Task 1), `PriceMath` (Task 2), `IAdapter.poolTicks/positionView` (Task 1).
- Produces (`IPriceGuard.sol`):

```solidity
struct GuardRequest {
    address account; address feeTaker; address weth; uint8 nativeMode; uint256 nativeScale;
    address nfpm; uint256 tokenId; address adapter; address positionPool;
    address[] refAdapters; address[] refPools;   // aligned with order.priceRefs, resolved by the router
}
interface IPriceGuard {
    error PriceDeviation(address pool);
    error SlippageTooHigh();
    error ValueLoss(uint256 valueIn, uint256 valueOut);
    function maxDeviationTicks() external view returns (int24);
    function maxSlippageX64() external view returns (uint64);
    function snapshot(GuardRequest calldata r, bytes calldata order) external view returns (bytes memory pre);
    function check(GuardRequest calldata r, bytes calldata order, bytes calldata pre, uint256 mintedTokenId,
        address[] calldata earnedTokens, uint256[] calldata earnedAmounts)
        external view returns (uint256 valueIn, uint256 valueOut);
}
```

- Produces: `contract PriceGuard is IPriceGuard { constructor(int24 maxDeviationTicks_, uint64 maxSlippageX64_); }`

Rules (spec §6.1, §6.4; values in position token1):
- **Tolerance** by `orderType`: REBALANCE `rebalanceAction.swap + liquidity`; RANGE_ORDER `action.swap + withdraw`;
  AUTO_COMPOUND `action.pool + swap`; AUTO_EXIT and AUTO_HARVEST `action.swap + liquidity` (uint256 sum).
  `> maxSlippageX64` → `SlippageTooHigh` (in `snapshot`).
- **Priced pools:** position pool (token0/token1) and each `refPools[i]` (token `priceRefs[i].token`, pair
  `priceRefs[i].pairToken`). `snapshot` reads `poolTicks` for each and reverts `PriceDeviation(pool)` when
  `|spot − twap| > maxDeviationTicks`. The pre-run twap ticks are the prices for the whole run (stored in `pre`).
- **Value set:** token0, token1, each ref token, and native (`address(0)`) when `weth` is among them. On
  `nativeMode == NATIVE_ENSHRINED` the `weth` balance is not read (native counts once, as `amount / nativeScale` of
  `weth`). Native is priced as `weth`.
- **`v(token, amount)`:** token1 → `amount`; token0 → `quote(posTwap, amount, token0, token1)`; ref token →
  `quote(refTwap, amount, token, pair)`, then via the position pool if `pair == token0`.
- **`pre`** holds: twap ticks, value-set tokens, balances of `account` and `feeTaker` for each, `tokenId`'s ticks and
  liquidity `L0` (from `positionView`), the tolerance.
- **`check`:** reads post balances and `positionView(tokenId)` (`L1`) and, if `mintedTokenId != 0`, the minted
  position. With PVs at `amountsAt(posTwap, …)`:
  `valueIn = PV(max(L0 − L1, 0)) + Σ v(earned ∈ value set) + Σ v(balance decreases)`;
  `valueOut = PV(max(L1 − L0, 0)) + PV(minted) + Σ v(account and feeTaker balance increases)`.
  `valueIn == 0` → returns `(0, valueOut)`. Else require `valueOut × 2^64 >= valueIn × (2^64 − tolerance)` else
  `ValueLoss(valueIn, valueOut)`. Earned tokens outside the value set are ignored.

- [ ] **Step 1: Failing tests** (`PriceGuard.t.sol`, `MockPriceAdapter` + `MockERC20`, pure unit; tolerance 1%):
  `test_snapshot_slippageAboveCap_reverts` (each order type; `== cap` passes),
  `test_snapshot_spotDeviation_reverts` (|spot − twap| = 201 reverts, 200 passes, both signs, ref pool too),
  `test_check_exit_fairPasses` (L0 → 0, account receives the fair amounts minus 0.5%), `test_check_exit_minOut1_reverts`
  (account receives 1 wei of tokenOut), `test_check_rebalance_mintAtPushedPrice_reverts` (minted L worth 3% less at
  twap), `test_check_feesToFeeTaker_notLoss` (2% to feeTaker, rest to account → passes), `test_check_compound_earnings`
  (earned 100 token0 → valueIn = v(100); ΔL worth 99.5 passes, 98 reverts), `test_check_refToken_valuedThroughPair`
  (exit to a ref token paired with token0), `test_check_outOfSetDust_notCounted` (a non-set token sent to account does
  not raise valueOut), `test_check_exitToNative_valued` (weth is token0; account gets native),
  `test_enshrined_nativeCountedOnce` (nativeMode ENSHRINED: a native receipt is not counted again via `weth`),
  `test_check_valueInZero_passes`.
- [ ] **Step 2: Run** `forge test --match-path test/router/price/PriceGuard.t.sol` → FAIL.
- [ ] **Step 3: Implement.** Check `forge build --sizes | grep PriceGuard` < 24,576.
- [ ] **Step 4: Run** → PASS.
- [ ] **Step 5: Commit** — `feat(router): PriceGuard (spot gate, slippage cap, whole-action value check)`

---

### Task 4: `OrderValidator` price-ref rules

**Files:**
- Modify: `src/router/RouterTypes.sol` (`PositionView`), `src/router/validator/OrderValidator.sol`,
  `src/router/interfaces/IOrderValidator.sol`, `src/router/V3UtilsRouter.sol` (fills the new field),
  `test/router/validator/OrderValidator.t.sol`

**Interfaces:**
- Produces: `PositionView` gains `address reward` (last field): the farm's reward token when the position is
  staked, else `address(0)`. The router fills it (`_rewardOf`-style delegatecall to `IFarm.rewardToken`).
- Produces (errors on `IOrderValidator`): `MissingPriceRef(address token)`, `BadPriceRef()`,
  `UnpricedRewardSwap()`.

Rules (spec §6.4–6.5), "priced" = token0, token1, any `priceRefs[i].token`, and native when `weth` is priced:
- Every `priceRefs[i].pairToken ∈ {token0, token1}` and `token ∉ {token0, token1}`, else `BadPriceRef`.
- AUTO_EXIT (not `withdrawOnly`) and AUTO_HARVEST (not `keepAsPaid`): `tokenOutAddress` must be priced, else
  `MissingPriceRef(tokenOutAddress)`.
- Any action: when `reward != 0` and not priced, a swap with `tokenIn == reward` → `UnpricedRewardSwap`.
- The validator needs `weth`: add it to `validate`'s arguments or to `PositionView` — builder's call; record it.

- [ ] **Step 1: Failing tests**: `test_exit_outOfPairWithoutRef_reverts`, `test_exit_outOfPairWithRef_passes`,
  `test_exit_toNativeWhenWethInPair_passes`, `test_harvest_outOfPairWithoutRef_reverts`,
  `test_priceRef_pairNotInPosition_reverts`, `test_priceRef_tokenIsPoolToken_reverts`,
  `test_compound_swapsUnpricedReward_reverts`, `test_harvest_unpricedRewardKeptAsPaid_passes`,
  `test_compound_rewardWithRef_swapPasses`.
- [ ] **Step 2: Run** `forge test --match-path test/router/validator/OrderValidator.t.sol` → FAIL.
  **Step 3: Implement.** **Step 4: Run** → PASS (and the 11-25 tests still pass).
- [ ] **Step 5: Commit** — `feat(router): OrderValidator requires price refs and keeps unpriced rewards unswapped`

---

### Task 5: Router wiring — warm, space, snapshot, report, check

**Files:**
- Create: `src/router/base/FlowReport.sol`
- Modify: `src/router/RouterStorage.sol`, `src/router/base/OrderAuth.sol` (or the router; where 11-25 put its
  storage), `src/router/V3UtilsRouter.sol`, `src/router/IRouterErrors.sol`, `src/router/modules/CoreModify.sol`
  (`_collectFees`), `src/router/farms/AeroGaugeFarm.sol` (`unstake`, `claim`)
- Create: `test/router/mocks/MockPriceGuard.sol` (records the last `check` args; can be told to revert)
- Modify: `test/router/Router.t.sol`, `test/router/Automation.t.sol`, `test/router/farms/AeroGaugeFarm.t.sol`,
  `test/router/mocks/MockModule.sol` (stubs `ensureObservations` → `(address(0xBEEF), ready)` with settable `ready`)

**Interfaces:**
- Produces: `library FlowReport { function earned(address token, uint256 amount) internal; }` — appends to
  `RouterStorage.earnedTokens/earnedAmounts` only when `automationAccount != address(0) && amount != 0`.
- Produces (router API): `setPriceGuard(address)` (ADMIN, `_checkTarget`, refused after lock),
  `priceGuard() view returns (address)`, event `PriceGuardSet(address)`;
  `lastRunAt(address account, address nfpm, uint256 root) view returns (uint64)`;
  events `TwapWarming(address indexed account, bytes32 indexed digest, address pool)`,
  `ValueChecked(address indexed account, bytes32 indexed digest, uint256 valueIn, uint256 valueOut)`.
- Produces (errors): `NoPriceGuard()`, `TooSoon()`.

`executeAutomation`, after 11-25's validator call (spec §6.3):
1. For the position pool (`pos.key`) and each `priceRefs[i]` (adapter `s.adapter[ref.nfpm]`, else
   `UnsupportedNfpm`; key = sorted `(token, pairToken)`, `fee`, `tickSpacing`, deployer 0), delegatecall
   `ensureObservations`. If any is not ready: emit `TwapWarming` per such pool and **return `""`** — before any order
   state write.
2. Recurring rebalance only (`orderType == REBALANCE && recurring`): `k = keccak256(abi.encode(account, nfpm, root(tokenId)))`;
   `gap = min(rebalanceCondition.timeBuffer, MAX_TIME_BUFFER)`; `lastRunAt[k] != 0 && block.timestamp < lastRunAt[k] + gap` → `TooSoon`.
3. `priceGuard == 0` → `NoPriceGuard`; `pre = snapshot(req, order)` (staticcall via the interface).
4. Flow as today. Then `check(req, order, pre, mintedTokenId, earnedTokens, earnedAmounts)`; `delete` both arrays.
5. Recurring rebalance: `lastRunAt[k] = uint64(block.timestamp)`. Then 11-25's writes; emit `ValueChecked`.

Reporting: `CoreModify._collectFees` reports the gross `_collect` amounts of token0/token1. `AeroGaugeFarm.unstake`
reports the reward token's balance increase of `account` **plus** of the router across `withdrawFrom`;
`AeroGaugeFarm.claim` reports `amount`. Nothing else reports (no double count with `_bringCharged`).

- [ ] **Step 1: Failing unit tests** (`Router.t.sol`, MockModule + MockPriceGuard):
  `test_auto_warming_returnsWithoutFlow` (flow not called, `TwapWarming` emitted, call succeeds),
  `test_auto_warming_writesNothing` (one-shot unused, `lastRunAt` 0, supersede/lineage unchanged; next call with
  `ready = true` runs), `test_auto_noPriceGuard_reverts`, `test_auto_guardRevertBubbles` (snapshot and check),
  `test_auto_spacing_tooSoonReverts` (timeBuffer 600: run, warp 599 → `TooSoon`, warp 600 → passes),
  `test_auto_spacing_clampedAt12h`, `test_auto_spacing_zeroBuffer_unspaced`,
  `test_auto_spacing_sharedByMintedChild` (run on R mints R1; immediate run on R1 → `TooSoon`),
  `test_auto_spacing_onlyRecurringRebalance` (compound back-to-back passes), `test_auto_earningsPassedAndCleared`
  (MockModule fallback reports two earnings; MockPriceGuard recorded them; arrays empty after),
  `test_execute_reportsNothing` (user `execute` leaves arrays empty), `test_setPriceGuard_lockedAndCodeChecks`,
  `test_auto_emitsValueChecked`, `test_auto_priceRefUnsupportedNfpm_reverts`.
- [ ] **Step 2: Failing farm test** (`AeroGaugeFarm.t.sol`, Base fork, cancun):
  `test_unstake_reportsEmissionsPaidToAccount` (no `approveForClaim`: the account's AERO rises by X and X is
  reported) and `test_unstake_reportsEmissionsPaidToRouter` (with `approveForClaim`).
- [ ] **Step 3: Run** `forge test --match-path 'test/router/{Router,CoreBase}.t.sol'` and
  `FOUNDRY_EVM_VERSION=cancun forge test --match-path test/router/farms/AeroGaugeFarm.t.sol` → FAIL.
- [ ] **Step 4: Implement.** Register `MockPriceGuard` in unit setUps and the real
  `PriceGuard(200, 922337203685477580)` in fork setUps (`Automation.t.sol`, `Staked.t.sol`).
- [ ] **Step 5: Run** all router suites `FOUNDRY_EVM_VERSION=cancun forge test --match-path 'test/router/**'` → PASS.
- [ ] **Step 6: Size check** — `forge build --sizes | grep V3UtilsRouter` ≤ 24,576. Over → stop and raise it.
- [ ] **Step 7: Commit** — `feat(router): price-checked automation (bump and stop, time-buffer spacing, value check)`

---

### Task 6: User-path history bumps and end-to-end fork tests

**Files:**
- Modify: `src/router/modules/CoreMint.sol` (`swapAndMint`, `swapAndIncrease`), `src/router/modules/CoreModify.sol`
  (`_target`: when `automationAccount == 0`)
- Create: `test/router/price/PriceEnforcement.t.sol` (Arbitrum Uni v3 + Base Aero forks)
- Modify: `test/router/flows/CoreMint.t.sol`

**Interfaces:**
- Consumes: Tasks 1–5. User paths delegatecall `ensureObservations(nfpm, key)` and ignore `ready`.

- [ ] **Step 1: Failing tests:**
  - `CoreMint.t.sol::test_mint_bumpsFreshPool` (fresh cardinality-1 pool → `observationCardinalityNext == target`
    after `swapAndMint`), `test_increase_bumpsPool`, `test_manualAdjust_bumpsPool` (via `execute`).
  - `PriceEnforcement.t.sol` (real `OrderValidator`, real `PriceGuard`, `MockSwapRouter`):
    `test_forgedExit_minOut1_reverts` (exit swap pays 1 wei → `ValueLoss`),
    `test_exit_honest_passes` (swap pays the TWAP amount minus 0.3%),
    `test_rebalance_sandwich_reverts` (push the pool 3% with a real swap, rebalance at the pushed tick → reverts
    `PriceDeviation` or `ValueLoss`), `test_freshPool_warmsThenRuns` (position on a new pool: first run emits
    `TwapWarming`, nothing else changes; after two swaps and `warp(61)` the run passes),
    `test_auto_exit_staked_rewardIsPoolToken_passes` (Base, AERO pool token, emissions to the account),
    `test_auto_exit_staked_emissionsCannotHideTheft` (emissions to the account + a swap paying 3% short → `ValueLoss`),
    `test_recurringRebalance_spacedByTimeBuffer` (timeBuffer 600 end to end).
- [ ] **Step 2: Run** `FOUNDRY_EVM_VERSION=cancun forge test --match-path 'test/router/{price/PriceEnforcement,flows/CoreMint}.t.sol'` → FAIL.
- [ ] **Step 3: Implement** the user-path bumps. **Step 4: Run** → PASS; then the whole router suite → PASS.
- [ ] **Step 5: Gas** — `FOUNDRY_EVM_VERSION=cancun forge test --match-path test/router/price/PriceEnforcement.t.sol --gas-report`;
  keep the `executeAutomation` numbers (honest exit, rebalance) for §11.
- [ ] **Step 6: Commit** — `feat(router): user actions grow pool history; price enforcement fork tests`

---

### Task 7: Deploy, guards, as-built, PR (merged with 11-25 Task 7)

**Files:**
- Modify: `script/V3UtilsRouter.s.sol` (Uni-like adapters get `_observationTarget()`; deploy
  `PriceGuard(200, 922337203685477580)` and `setPriceGuard`; `Deployment.priceGuard`), `test/router/Deploy.t.sol`,
  `test/router/Selectors.t.sol` (router selectors gain `setPriceGuard`, `priceGuard`, `lastRunAt`; adapters gain
  `ensureObservations`, `poolTicks`, `positionView`; `test_sizes` gains `PriceGuard`),
  `docs/superpowers/specs/2026-11-30-router-price-enforcement-design.md` §11

- [ ] **Step 1: Failing guards** — `test_deploy_base_registersEverything` asserts `router.priceGuard() != 0`,
  `maxDeviationTicks() == 200`, `maxSlippageX64() == 922337203685477580`, and the Uni-like adapters'
  `observationTarget() == 40` on Base; `test_observationTarget_unknownChainNeedsEnv`. Run → FAIL.
- [ ] **Step 2: Implement** the script. **Step 3: Run** → PASS.
- [ ] **Step 4: Full suite** — `FOUNDRY_EVM_VERSION=cancun forge test` → PASS; paste the summary line into §11.
- [ ] **Step 5: As built** — fill spec §11: `TWAP_WINDOW` as a constant (deviation), where `weth` reaches the
  validator, Ramses `observations` layout, contract sizes, gas from Task 6, observation targets deployed, anything
  else that deviated.
- [ ] **Step 6: Commit** — `feat(router): deploy PriceGuard; as-built notes`
- [ ] **Step 7: PR** — push; the draft PR from 11-25 Task 7 (or create it as there) gets the spec link and the
  follow-ups for lp-auto-txn/FE from spec §8: sign v6 with slippage ≤ 5% and `PriceRef`s; treat `TwapWarming` as
  "not run, retry after 60 s"; retry a value-check revert every block; never fire a recurring rebalance before the
  last run + `min(timeBuffer, 12 h)`; gas estimates include the one-time bump.
