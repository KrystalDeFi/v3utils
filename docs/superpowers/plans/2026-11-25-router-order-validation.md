# Router Order Validation Implementation Plan

> **Historical: the plan as written, not the code as built.** It is not updated after implementation; later
> review fixes changed parts of it. For what was built and how to deploy it, use the spec's as-built section
> (`docs/superpowers/specs/2026-11-25-router-order-validation-design.md`), the deploy script and `sample.env`.

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** `executeAutomation` only runs what the account signed: v6 orders (expiry, nonce, enums), an on-chain
position lineage, per-type supersede, one-shot orders, and a staticcalled `OrderValidator` that checks the action's
params against the signed config.

**Architecture:** The router keeps the fixed authorization checks and their state in a new abstract `OrderAuth` it
inherits; parameter checks live in a stateless `OrderValidator` (registered, frozen by `lock()`), fed a
`PositionView` the router builds through the NFPM's adapter (new `IAdapter.poolState`). `adjustRange` reports the
minted id through a new `RouterStorage.mintedTokenId` flow-state field, from which the router writes the lineage.

**Tech Stack:** Solidity 0.8.15, Foundry (forge 1.7.1 — `vm.eip712HashTypedData`), OpenZeppelin `Math.sqrt`,
`v3-core/libraries/TickMath.sol` (0.8 port in `lib/v3-core`).

**Spec:** `docs/superpowers/specs/2026-11-25-router-order-validation-design.md`, with the order-format changes of
`docs/superpowers/specs/2026-11-30-router-price-enforcement-design.md` §6.5–6.6 folded into Task 1 (uint64 slippages
and `timeBuffer`, `PriceRef[]`). The price enforcement itself is `2026-12-01-router-price-enforcement.md`, run after
this plan.

**Branch / PR:** `feat/v3-router-enforcement` (worktree `~/workspace/krystal/.claude/worktrees/v3utils-router-enforcement`),
stacked on `feat/v3-router` (PR #65). Separate draft PR with base `feat/v3-router`.

## Global Constraints

- solc 0.8.15, optimizer 200 runs (default profile). No via-IR.
- Every deployed contract ≤ 24,576 B runtime (`test/router/Selectors.t.sol::test_sizes`). If the router does not fit
  with v6 hashing: **stop and raise it** — do not move hashing or signature checks into the validator (spec §7).
- `RouterStorage` is append-only: add `mintedTokenId` after `autoSelector`; never reorder.
- Router-own storage (roles, pause, reentrancy, cancel/used/nonce/link/latest) is never written by delegatecalled code.
- Validator is called by `staticcall` only; it holds no state besides immutables.
- EIP-712 domain unchanged: name `V3UtilsRouter`, version `1`, `verifyingContract` = router.
- `maxPlatformFeeX64` deploy value: `18446744073709551` (0.1% of 2^64).
- Fork tests: `FOUNDRY_EVM_VERSION=cancun` for Base/Aero; `makeAddr("user")` is a 7702 account on Base — use other
  labels. RPC defaults are in `test/router/RouterTestBase.sol`.
- Commit messages end with `Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>`.

## Review Focus

1. **PRICE action at extreme prices** (sqrtPriceX96 near MIN/MAX_SQRT_RATIO, base-1 reversal of a tiny price): the
   width math must not overflow and must clamp like the backend → Task 3 `test_price_extremePrices_noOverflow`.
2. **Current tick exactly on a range bound** (`tick == lo` accepted, `tick == hi` refused) at spacing 1 and 200 →
   Task 3 `test_containsTick_boundaries`.
3. **Position transferred A→B→A mid-chain:** B's orders never reach it; back with A the chain revives (A's own
   orders) → Task 6 `test_lineage_transferBreaksAndRevives`.
4. **One-shot order whose flow reverts** stays unused and can be retried → Task 5 `test_oneShot_revertedRunNotMarked`.
5. **User `execute(adjustRange)`** leaves no `mintedTokenId` behind and writes no lineage → Task 6
   `test_userAdjustRange_writesNoLineage`.

---

### Task 1: Order v6 types, hashing, and test builders

**Files:**
- Create: `src/router/order/OrderV6.sol` (structs, enum constants, `library OrderHashV6`)
- Create: `test/router/order/OrderV6Builder.sol` (abstract test helper)
- Create: `test/router/order/OrderHashV6.t.sol`
- Create: `test/router/fixtures/order-v6.json`
- Modify: `foundry.toml` (default profile: `fs_permissions = [{ access = "read", path = "./test/router/fixtures" }]`)

**Interfaces:**
- Produces (file-level structs in `OrderV6.sol`; **field order is the EIP-712 encoding order**). Rule (user
  decision, 2026-11-25): **v5's names and types are kept** for every field the router and validator do not read, so the
  backend's `version/v6` helper is a v5 copy plus deliberate changes. Read fields that are compared by order or
  used in arithmetic become unsigned; equality-only reads (`chainId`) keep v5's type. Changes from v5 are marked `*`:

```
TickOffsetCondition(uint32 gteTickOffset,uint32 lteTickOffset)
PriceOffsetCondition(uint32 baseToken,uint256 gteOffsetSqrtPriceX96,uint256 lteOffsetSqrtPriceX96)
TokenRatioCondition(int256 lteToken0RatioX64,int256 gteToken0RatioX64)
Condition(uint8 type*,int160 sqrtPriceX96,uint64 timeBuffer*,TickOffsetCondition tickOffsetCondition,PriceOffsetCondition priceOffsetCondition,TokenRatioCondition tokenRatioCondition)
TickOffsetAction(uint32 tickLowerOffset,uint32 tickUpperOffset)
PriceOffsetAction(uint32 baseToken,uint160 lowerOffsetSqrtPriceX96*,uint160 upperOffsetSqrtPriceX96*)
TokenRatioAction(uint32 tickWidth,int256 token0RatioX64)
RebalanceAction(uint64 maxGasProportionX64*,uint64 swapSlippageX64*,uint64 liquiditySlippageX64*,uint8 gteType*,TickOffsetAction tickOffsetGteAction,PriceOffsetAction priceOffsetGteAction,TokenRatioAction tokenRatioGteAction,uint8 lteType*,TickOffsetAction tickOffsetLteAction,PriceOffsetAction priceOffsetLteAction,TokenRatioAction tokenRatioLteAction)
RebalanceConfig(Condition rebalanceCondition,RebalanceAction rebalanceAction,bool compoundFees*,bool recurring)
RangeOrderCondition(bool zeroToOne)                                  * gte/lteTickAbsolute dropped
RangeOrderAction(uint64 maxGasProportionX64*,uint64 swapSlippageX64*,uint64 withdrawSlippageX64*)
RangeOrderConfig(RangeOrderCondition condition,RangeOrderAction action)
FeeBasedCondition(int256 minFeeEarnedUsdX64)
TimeBasedCondition(int256 intervalInSecond)
AutoCompoundCondition(uint8 type*,FeeBasedCondition feeBasedCondition,TimeBasedCondition timeBasedCondition)
AutoCompoundAction(uint64 maxGasProportionX64*,uint64 poolSlippageX64*,uint64 swapSlippageX64*)
AutoCompoundConfig(AutoCompoundCondition condition,AutoCompoundAction action)
AutoExitAction(uint64 maxGasProportionX64*,uint64 swapSlippageX64*,uint64 liquiditySlippageX64*,bool withdrawOnly*,address tokenOutAddress)
AutoExitConfig(Condition condition,AutoExitAction action)
AutoHarvestAction(uint64 maxGasProportionX64,uint64 swapSlippageX64,uint64 liquiditySlippageX64,bool keepAsPaid,address tokenOutAddress)   * new type (v5 reused AutoExitAction)
AutoHarvestConfig(uint8 type*,AutoCompoundCondition condition,AutoHarvestAction action*)
OrderConfig(RebalanceConfig rebalanceConfig,RangeOrderConfig rangeOrderConfig,AutoCompoundConfig autoCompoundConfig,AutoExitConfig autoExitConfig,AutoHarvestConfig autoHarvestConfig)
PriceRef(address token,address nfpm,address pairToken,uint24 fee,int24 tickSpacing)                  * new (price spec §6.5)
Order(int64 chainId,address nfpmAddress,uint256 tokenId,uint8 orderType*,OrderConfig config,uint64 signatureTime*,uint64 expiration*,uint256 nonce*,PriceRef[] priceRefs*)
```

  Dropped from v5: `RebalanceAutoCompound` / `RebalanceAutoCompoundAction` (replaced by `compoundFees`). Every
  field named `type` in EIP-712 is `_type` in Solidity, as in `StructHash.sol`. The Solidity struct for `Order` is named `OrderV6` (EIP-712 type name stays `Order`); all others
  use the EIP-712 names. Enum values (as `uint8` constants in `library OrderV6Enums` — Solidity enums would make
  `abi.decode` revert on unknown values, which is fine too; builder's call):
  `OrderType {REBALANCE=0, RANGE_ORDER=1, AUTO_COMPOUND=2, AUTO_HARVEST=3, AUTO_EXIT=4}`,
  `ConditionType {NONE=0, TICK=1, PRICE=2, RATIO=3}` (v5 `CONDITION_TYPE_PERCENTAGE` = TICK),
  `ActionType {TICK=0, PRICE=1, RATIO=2}` (v5 `ACTION_TYPE_PERCENTAGE` = TICK),
  `ScheduleType {FEE_BASED=0, TIME_BASED=1}` (both `AutoCompoundCondition.type` and `AutoHarvestConfig.type`).
  The validator reads only: `orderType`, `nfpmAddress`, every `maxGasProportionX64`, `compoundFees`, `recurring`,
  `gteType`/`lteType` and their three actions, `zeroToOne`, `withdrawOnly`, `keepAsPaid`, `tokenOutAddress`; the
  router reads `chainId`, `nfpmAddress`, `tokenId`, `orderType`, `recurring`, `signatureTime`, `expiration`, `nonce`.
  The price plan adds: the router reads `rebalanceCondition.timeBuffer` and `priceRefs`; the `PriceGuard` reads the
  ten slippage fields (all `uint64` X64 now, price spec §6.4: they are enforced). `priceRefs` is an array of structs:
  hash it as `keccak256(abi.encodePacked(hash(ref_0), …))` (EIP-712 array rule).
- Produces: `library OrderHashV6 { function hash(OrderV6 memory o) internal pure returns (bytes32 structHash); }`
  with one `*_TYPEHASH` constant per struct (canonical EIP-712 `encodeType`: primary type, then referenced types
  sorted by name).
- Produces (test): `abstract contract OrderV6Builder is Test` with
  `_rebalanceOrder(address nfpm, uint256 tokenId, bool recurring) returns (OrderV6 memory)`,
  `_compoundOrder(address nfpm, uint256 tokenId)`, `_harvestOrder(address nfpm, uint256 tokenId, address tokenOut, bool keepAsPaid)`,
  `_exitOrder(address nfpm, uint256 tokenId, address tokenOut, bool withdrawOnly)`,
  `_rangeOrder(address nfpm, uint256 tokenId, bool zeroToOne)` (all: `chainId = block.chainid`,
  `signatureTime = block.timestamp`, `expiration = 0`, `nonce = 0`, `maxGasProportionX64 = 0.3 * 2^64 = 5534023222112865280`,
  rebalance `gteType = lteType = TICK` with offsets `(600, 600)`; every slippage field `0.005·2^64 = 92233720368547758`
  (so each type's tolerance is 1%); `priceRefs` empty; other v5-kept fields zero), plus
  `_withPriceRef(OrderV6 memory o, address token, address nfpm, address pairToken, uint24 fee, int24 tickSpacing) returns (OrderV6 memory)`, and
  `_signV6(V3UtilsRouter router, uint256 key, OrderV6 memory o) returns (bytes memory order, bytes memory sig)`.

- [ ] **Step 1: Init submodules and confirm the baseline builds**

Run: `git submodule update --init --recursive && forge build`
Expected: compiles; `forge test --match-path 'test/router/{Router,Selectors}.t.sol'` passes.

- [ ] **Step 2: Write the fixture and the failing tests**

`test/router/fixtures/order-v6.json`: a full `eth_signTypedData_v4` payload — `types` (EIP712Domain + all 17
types above, written independently from the Solidity), `primaryType: "Order"`, domain
`{name: "V3UtilsRouter", version: "1", chainId: 42161, verifyingContract: "0x00000000000000000000000000000000000B0B00"}`,
and a `message` with every field non-zero/non-default (distinct values, so a swapped field changes the hash), with
two `priceRefs` (so array hashing and order are pinned).

```solidity
function test_digest_matchesTypedDataFixture() public {
    OrderV6 memory o = _fixtureOrder(); // same values as the JSON message
    bytes32 expected = vm.eip712HashTypedData(vm.readFile("test/router/fixtures/order-v6.json"));
    assertEq(keccak256(abi.encodePacked("\x19\x01", _fixtureDomainSeparator(), OrderHashV6.hash(o))), expected);
}
function testFuzz_hash_bindsTopLevelFields(uint64 expiration, uint256 nonce, uint256 tokenId) public {
    // hash differs from the base order when any one of these differs
}
```

In this task the digest is computed in the test as `keccak256("\x19\x01", domainSeparator, OrderHashV6.hash(o))`,
with the domain separator built from the fixture's domain (the router still hashes v5 until Task 5, which adds
`test_routerDigest_matchesTypedDataFixture` using `deployCodeTo` at `0xB0B00`). Record the expected digest in the
JSON as `"_expectedDigest"` for FE/BE.

- [ ] **Step 3: Run to see them fail**

Run: `forge test --match-path test/router/order/OrderHashV6.t.sol -vv` → FAIL (missing types).

- [ ] **Step 4: Implement `OrderV6.sol` and `OrderV6Builder.sol`**

- [ ] **Step 5: Run to see them pass**

Same command → PASS.

- [ ] **Step 6: Commit** — `feat(router): order v6 types and EIP-712 hashing`

---

### Task 2: `IAdapter.poolState` on every adapter

**Files:**
- Modify: `src/router/interfaces/IAdapter.sol`, `src/router/adapters/{UniV3Adapter,AdapterBase,AlgebraV1Adapter,AlgebraIntegralAdapter,AerodromeAdapter,RamsesV3Adapter}.sol`
- Create: `src/router/adapters/PoolStateLib.sol`
- Modify: `test/router/adapters/AdapterConformance.sol` (harness + one test)
- Modify: `test/router/mocks/MockModule.sol` (`MockModule` gains `position`/`poolState` stubs — see Interfaces)

**Interfaces:**
- Produces: `function poolState(address nfpm, PoolKey calldata key) external payable returns (uint160 sqrtPriceX96, int24 tick, int24 tickSpacing);`
  (`onlyDelegateCall`, like `position`). Resolves the pool with the adapter's own `pool(nfpm, key)` logic.
- Produces: `library PoolStateLib { function read(address pool, bytes4 stateSelector) internal view returns (uint160 sqrtPriceX96, int24 tick, int24 tickSpacing); }`
  — `staticcall`s `stateSelector` and decodes **only the first two words** (`slot0` layouts differ between Uni,
  Pancake (`uint32 feeProtocol`), Slipstream and Ramses; Algebra's `globalState` starts with `(price, tick)` too),
  then `tickSpacing()` on the pool. Uni/Pancake/Aero/Ramses use `slot0()`, Algebra V1/Integral `globalState()`.
- Produces (mock): `MockModule.setView(Position memory p, uint160 sqrtPriceX96, int24 tick, int24 tickSpacing)` and
  `position(address,uint256)` / `poolState(address,PoolKey)` returning the stored values (it is delegatecalled as an
  adapter, so store them in a test-only ERC-7201 slot, not plain storage).

- [ ] **Step 1: Failing conformance test** — in `AdapterConformance`:
  `test_conformance_poolState()`: for the fixture's minted position, `poolState` returns
  `tickSpacing == pool.tickSpacing()`, `sqrtPriceX96 != 0`, and
  `TickMath.getSqrtRatioAtTick(tick) <= sqrtPriceX96 < TickMath.getSqrtRatioAtTick(tick + 1)`.
- [ ] **Step 2: Run** `forge test --match-path 'test/router/adapters/*.t.sol' --match-test poolState` → FAIL.
- [ ] **Step 3: Implement** `PoolStateLib` and `poolState` in all five adapters; add the mock stubs.
- [ ] **Step 4: Run** the same (with `FOUNDRY_EVM_VERSION=cancun` for Aerodrome) → PASS on all five suites.
- [ ] **Step 5: Commit** — `feat(router): adapters expose poolState`

---

### Task 3: `RangeCheck` library (new-range shape + current tick)

**Files:**
- Create: `src/router/validator/RangeCheck.sol`
- Create: `test/router/validator/RangeCheck.t.sol`

**Interfaces:**
- Consumes: `TickOffsetAction`, `PriceOffsetAction`, `TokenRatioAction` (Task 1).
- Produces: `library RangeCheck { function matches(uint8 actionType, TickOffsetAction memory t, PriceOffsetAction memory p, TokenRatioAction memory r, uint160 sqrtPriceX96, int24 tick, int24 spacing, int24 lo, int24 hi) internal pure returns (bool); }`
  (an unknown `actionType` returns false). The RATIO rule reads only `tickWidth`; `token0RatioX64` is not read.

Rules (spec §6.5; `s = spacing`, `ceilS(x) = ceil(x / s) * s`, `minU = ceilS(MIN_TICK)`, `maxU = floor(MAX_TICK / s) * s`):
- Always: `lo % s == 0`, `hi % s == 0`, `lo < hi`, `lo <= tick < hi`. Else false.
- `clamped = lo == minU || hi == maxU`.
- **TICK** (`w = tickLowerOffset + tickUpperOffset`) and **RATIO** (`w = tickWidth`): with
  `base = max(ceilS(w), s)`, true iff `clamped ? hi - lo <= base + s : (hi - lo == base || hi - lo == base + s)`.
  (Derivation: outward rounding of an unaligned anchor adds at most one spacing; backend forces `hi = lo + s` when
  they meet — `lp-auto-txn/service/executor/util.go:17-126`.)
- **PRICE:** compute the backend's range at `sqrtPriceX96`, round outward, clamp to `[minU, maxU]`, then true iff
  `clamped || |(hi - lo) - (hiE - loE)| <= 2 * s`. Algorithm (the signature does not pin it):

```solidity
uint256 p = baseToken == 1 ? (1 << 192) / sqrtPriceX96 : sqrtPriceX96;
// sqrt(p^2 - lo^2) and sqrt(p^2 + hi^2) without overflow: shift all three right by k so (p + max(lo,hi)) < 2^127,
// Math.sqrt on the shifted squares, shift the results left by k. p <= lo => lower sqrt is 0 => MIN_TICK.
// Clamp each sqrt into [MIN_SQRT_RATIO, MAX_SQRT_RATIO - 1] before TickMath.getTickAtSqrtRatio.
// baseToken == 1: (tLo, tHi) = (-tHi, -tLo). Then loE = floorS(tLo), hiE = ceilS(tHi), clamp, and if hiE == loE: hiE += s.
```

- [ ] **Step 1: Failing tests** (`RangeCheck.t.sol`, a harness exposing `matches`):
  - `test_tick_exactWidths()`: s=10, offsets (600,600) (base 1200), tick=1234: `[630,1830]` true,
    `[630,1840]` true, `[630,1850]` false, `[640,1830]` false.
  - `test_tick_shiftedRangeStillContainingTick()`: s=60, offsets (1200,1200), tick=0: `[-2400,0]` false (tick==hi),
    `[-2340,60]` true, `[-60,2340]` true.
  - `test_containsTick_boundaries()`: s=1 and s=200, `tick == lo` true, `tick == hi` false.
  - `test_ratio_width()`: tickWidth=1000, s=10 → widths 1000/1010 true, 1020 false; tickWidth 0 → width s true.
  - `test_tick_clampedAtMinMax()`: tick near MIN_TICK with lo == minU accepts a narrower width.
  - `test_price_matchesBackendVectors()`: 4 vectors (PRICE action; base 0 and 1; s = 1 and 60) produced by a
    throwaway Go test calling `calculateRebalanceActionOutput`-path code in
    `krystal-core-services/lp-auto-txn/service/executor/util.go` (not committed there; the repo's `util_test.go` only
    has `TestRound`). Paste `(sqrtPriceX96, offsets, s, lo, hi)` as constants. Each vector's `[lo, hi]` is true; the
    same `lo` with `hi + 3s` is false.
  - `test_price_extremePrices_noOverflow()`: sqrtPriceX96 = MIN_SQRT_RATIO+1 and MAX_SQRT_RATIO-1, base 0 and 1,
    offsets up to `type(uint160).max >> 1`: no revert.
- [ ] **Step 2: Run** `forge test --match-path test/router/validator/RangeCheck.t.sol` → FAIL.
- [ ] **Step 3: Implement** `RangeCheck`.
- [ ] **Step 4: Run** → PASS.
- [ ] **Step 5: Commit** — `feat(router): RangeCheck for signed rebalance ranges`

---

### Task 4: `OrderValidator`

**Files:**
- Create: `src/router/interfaces/IOrderValidator.sol`, `src/router/validator/OrderValidator.sol`
- Modify: `src/router/RouterTypes.sol` (add `PositionView`)
- Create: `test/router/validator/OrderValidator.t.sol` (pure unit tests, no fork)

**Interfaces:**
- Consumes: `OrderV6` + enums (Task 1), `RangeCheck.matches` (Task 3), param structs in `RouterTypes.sol`,
  `AutoAction` (`AUTO_ADJUST=0, AUTO_EXIT=1, AUTO_COMPOUND=2, AUTO_HARVEST=3`).
- Produces: in `RouterTypes.sol`:
  `struct PositionView { address nfpm; uint256 tokenId; Position position; uint160 sqrtPriceX96; int24 tick; int24 tickSpacing; }`
- Produces: `interface IOrderValidator { function validate(uint8 action, bytes calldata actionData, bytes calldata order, PositionView calldata v) external view; }`
  with errors `ActionNotAllowed()`, `WrongTarget()`, `EmptyPosition()`, `FeeAboveSigned()`, `CompoundFeesMismatch()`,
  `WrongSwapToken()`, `WrongDestToken()`, `NotFullExit()`, `SwapsNotAllowed()`, `RangeMismatch()`.
- Produces: `contract OrderValidator is IOrderValidator { constructor(uint64 maxPlatformFeeX64_); function maxPlatformFeeX64() external view returns (uint64); }`

Checks (`cfg = order.config`, `P = maxPlatformFeeX64`, `G = the type's maxGasProportionX64`; all fee sums in uint256):

| orderType | allowed action | decode `actionData` as | checks |
|---|---|---|---|
| REBALANCE | AUTO_ADJUST | `AdjustRangeParams` | target; `position.liquidity != 0` (`EmptyPosition`); `compoundFees == cfg.rebalanceConfig.compoundFees`; `gasFeeX64 <= G`, `protocolFeeX64 <= P`, `performanceFeeX64 <= G + P`; every `swaps[i].tokenOut ∈ {token0, token1}`; `RangeCheck.matches(gteType, *GteAction…) \|\| matches(lteType, *LteAction…)` on `mint.tickLower/Upper` |
| AUTO_EXIT | AUTO_EXIT | `DecreaseAndSwapParams` | target; `decrease.liquidity >= position.liquidity` (`NotFullExit`); `withdrawOnly ? swaps.length == 0 : (destToken == tokenOutAddress && every swap tokenOut == tokenOutAddress)`; fees as REBALANCE |
| RANGE_ORDER | AUTO_EXIT | `DecreaseAndSwapParams` | target; full exit; `want = zeroToOne ? token1 : token0`; `destToken == want`, every swap `tokenOut == want`; fees as REBALANCE with `G = cfg.rangeOrderConfig.action.maxGasProportionX64` |
| AUTO_COMPOUND | AUTO_COMPOUND | `CompoundParams` | target; `performanceFeeX64 <= G + P`; every swap `tokenOut ∈ {token0, token1}` |
| AUTO_HARVEST | AUTO_HARVEST | `HarvestParams` | target; `keepAsPaid ? swaps.length == 0 : (destToken == tokenOutAddress && every swap tokenOut == tokenOutAddress)`; `performanceFeeX64 <= G + P` |

"target" = `params.nfpm == v.nfpm && params.tokenId == v.tokenId && order.nfpm == v.nfpm` (`WrongTarget`).
Any other `(orderType, action)` pair → `ActionNotAllowed`. Trigger conditions, slippages, `minLiquidity`, schedules
are **not** checked (spec §3, §6.5).

- [ ] **Step 1: Failing tests** — one passing case per order type plus one revert per check, named
  `test_<type>_<check>` (e.g. `test_rebalance_gasAboveSigned_reverts`, `test_exit_withdrawOnlyWithSwaps_reverts`,
  `test_rangeOrder_wrongSide_reverts`, `test_harvest_keepAsPaidWithSwaps_reverts`,
  `test_compound_swapToThirdToken_reverts`, `test_rebalance_lteActionMatches_passes`,
  `test_wrongActionForType_reverts` (fuzz over all 5×4 pairs: exactly the 5 table pairs pass the type gate)).
  Use `G = 0.3·2^64`, `P = 18446744073709551`; boundary `== G` passes, `G + 1` reverts.
- [ ] **Step 2: Run** `forge test --match-path test/router/validator/OrderValidator.t.sol` → FAIL.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run** → PASS; `OrderValidator` size printed by adding it to `test_sizes` (Task 7) — check it here
  with `forge build --sizes | grep OrderValidator` (< 24,576).
- [ ] **Step 5: Commit** — `feat(router): OrderValidator checks action params against the signed order`

---

### Task 5: Router authorization — v6, expiry, nonce, one-shot, validator call

**Files:**
- Create: `src/router/base/OrderAuth.sol` (abstract; router-own storage + checks)
- Modify: `src/router/V3UtilsRouter.sol`, `src/router/IRouterErrors.sol`
- Create: `test/router/mocks/MockOrderValidator.sol` (accepts everything; records the last call's args)
- Modify: `test/router/Router.t.sol`, `test/router/CoreBase.t.sol`, `test/router/Automation.t.sol`,
  `test/router/order/OrderHashV6.t.sol` (enable the router-level digest assertion)

**Interfaces:**
- Consumes: Task 1 (`OrderV6`, `OrderHashV6`, builders), Task 2 (`poolState`), Task 4 (`IOrderValidator`, `PositionView`).
- Produces (router external API):
  - `hashOrder(bytes order) view returns (bytes32)` — now v6.
  - `invalidateNonces(uint256 newMinNonce)` — caller's own; `newMinNonce > minNonce(msg.sender)` else `InvalidNonce()`;
    emits `NoncesInvalidated(address indexed account, uint256 newMinNonce)`.
  - `minNonce(address account) view returns (uint256)`, `isOrderUsed(address account, bytes32 digest) view returns (bool)`.
  - `setOrderValidator(address)` (ADMIN, `_checkTarget` — needs code, refused after lock), `orderValidator() view returns (address)`,
    event `OrderValidatorSet(address validator)`.
  - event `OrderExecuted(address indexed account, bytes32 indexed digest, address nfpm, uint256 tokenId, uint8 action)`.
- Produces (errors in `IRouterErrors`): `OrderExpired()`, `InvalidNonce()`, `OrderUsed()`, `NoOrderValidator()`
  (plus Task 6's `NotInLineage()`, `OrderSuperseded()` — declare them here).
- `executeAutomation` order of checks (spec §6.2): adapter + holder → decode v6, `chainId`, `nfpm`, expiry
  (`expiration == 0 || block.timestamp <= expiration`), `nonce >= minNonce[account]` → signature, not cancelled,
  one-shot not used → [Task 6: lineage, supersede] → validator set (`NoOrderValidator`) → build `PositionView` via
  the adapter (`position`, then `poolState(nfpm, pos.key)`) → `staticcall` `validate` (bubble revert) → record and
  delegate (as today) → mark one-shot used → emit `OrderExecuted`.
- One-shot: `orderType == REBALANCE && !config.rebalanceConfig.recurring`, `AUTO_EXIT`, `RANGE_ORDER`;
  key `keccak256(abi.encode(account, digest))`.

- [ ] **Step 1: Migrate the helpers.** Replace every `StructHash.Order` order builder in `Router.t.sol`,
  `CoreBase.t.sol` and `Automation.t.sol` with `OrderV6Builder`; register `MockOrderValidator` in unit setUps
  (`Router.t.sol`, `CoreBase.t.sol`) and the real `OrderValidator(18446744073709551)` in fork setUps
  (`Automation.t.sol`), with orders whose config matches what each existing test sends. `MockModule` (adapter stand-in)
  gets `setView` in setUp.
- [ ] **Step 2: Failing tests** in `Router.t.sol`:
  `test_auto_expiredOrder_reverts` (warp past `expiration`), `test_auto_expirationZero_neverExpires`,
  `test_auto_nonceBelowMin_reverts`, `test_invalidateNonces_mustIncrease`, `test_invalidateNonces_onlyOwnAccount`,
  `test_auto_oneShot_secondRunReverts` (non-recurring rebalance, exit, range order: `OrderUsed`),
  `test_auto_recurringAndCompound_reusable`, `test_oneShot_revertedRunNotMarked` (flow reverts → `isOrderUsed` false →
  retry succeeds), `test_auto_noValidator_reverts`, `test_auto_validatorRevertBubbles`,
  `test_auto_validatorGetsPositionView` (MockOrderValidator recorded `v.tick/v.tickSpacing/v.position` equal
  `setView` values), `test_setOrderValidator_lockedAndCodeChecks`, `test_auto_emitsOrderExecuted`.
- [ ] **Step 3: Run** `forge test --match-path 'test/router/{Router,CoreBase}.t.sol'` → new tests FAIL.
- [ ] **Step 4: Implement** `OrderAuth` + router changes; remove the router's `StructHash` import.
- [ ] **Step 5: Run** all router suites: `FOUNDRY_EVM_VERSION=cancun forge test --match-path 'test/router/**'` → all
  PASS, including the new `test_routerDigest_matchesTypedDataFixture` (`OrderHashV6.t.sol`: `vm.chainId(42161)`,
  `deployCodeTo("V3UtilsRouter.sol:V3UtilsRouter", address(0xB0B00))`, `hashOrder(abi.encode(o))` equals the fixture).
- [ ] **Step 6: Size check** — `forge build --sizes | grep V3UtilsRouter` ≤ 24,576. Over → stop and raise it.
- [ ] **Step 7: Commit** — `feat(router): v6 orders with expiry, nonce, one-shot and OrderValidator`

---

### Task 6: Lineage and supersede

**Files:**
- Modify: `src/router/base/OrderAuth.sol`, `src/router/V3UtilsRouter.sol`, `src/router/RouterStorage.sol`,
  `src/router/modules/CoreModify.sol` (`adjustRange`)
- Test: `test/router/Router.t.sol` (unit, `MockModule` fallback sets `mintedTokenId`), `test/router/Automation.t.sol` (fork)

**Interfaces:**
- Produces: `RouterStorage.Layout.mintedTokenId` (uint256, appended). `adjustRange` sets it to `m.tokenId` only when
  `s.automationAccount != address(0)`; the router's `_delegate` clears it with `expectedNft`.
- Produces (router-own): `link[keccak256(abi.encode(account, nfpm, tokenId))] = Link{uint224 root; uint32 seq}`
  (unset ⇒ root = tokenId, seq = 0; a root ≥ 2^224 reverts `TokenIdTooLarge()` on write);
  `latest[keccak256(abi.encode(account, nfpm, root, orderType))] = Latest{uint32 seq; uint64 signatureTime}`.
- Produces: `lineage(address account, address nfpm, uint256 tokenId) view returns (uint256 root, uint32 seq)`;
  event `PositionLinked(address indexed account, address indexed nfpm, uint256 oldTokenId, uint256 newTokenId, uint256 root, uint32 seq)`.
- Checks (inserted where Task 5 marked): with `Q = order.tokenId`, `P = tokenId`:
  `root(Q) == root(P) && seq(Q) <= seq(P)` else `NotInLineage()`; `(seq(Q), signatureTime) >= latest` (lexicographic)
  else `OrderSuperseded()`.
- After the flow: `latest = max(latest, (seq(Q), signatureTime))`; if `action == AUTO_ADJUST && mintedTokenId != 0`:
  `link[newId] = {root(P), seq(P) + 1}`, emit `PositionLinked`. Written for one-off rebalances too.

- [ ] **Step 1: Failing unit tests** (`Router.t.sol`, MockModule fallback writes `mintedTokenId` from its calldata):
  `test_lineage_threeGenerations` (order on root runs on gen 1, 2, 3), `test_lineage_orderOnChildNotValidForParent`,
  `test_lineage_siblingRootRefused`, `test_lineage_transferBreaksAndRevives` (A→B: B's holder check passes but A's
  link is not B's → B's order on root refused, A's order refused by holder; back to A: A's order runs),
  `test_supersede_newerOnChildKillsRootOrder`, `test_supersede_isPerOrderType` (re-signed rebalance does not stop the
  root compound order), `test_supersede_laterSignatureSamePosition`, `test_lineage_writtenForOneOffRebalance`,
  `test_positionLinked_emitted`, `test_userAdjustRange_writesNoLineage` (via `execute`; `mintedTokenId` slot is 0
  after and `lineage(newId)` is `(newId, 0)`).
- [ ] **Step 2: Failing fork test** in `Automation.t.sol` (Arbitrum Uni v3, real `OrderValidator`):
  `test_recurringRebalanceChain_endToEnd` — sign a recurring rebalance order on position R; push the pool out of
  range; operator `adjustRange` → R1; again → R2 (same order); assert `lineage(R2) == (R, 2)`; re-sign on R2, run it
  → R3; the original order now reverts `OrderSuperseded` on R3. Base Aero variant
  `test_recurringRebalanceChain_staked` (cancun): the same chain while staked (holder via farm).
- [ ] **Step 3: Run** → FAIL. **Step 4: Implement.** **Step 5: Run** the Task 5 commands → all PASS; size check again.
- [ ] **Step 6: Commit** — `feat(router): position lineage and per-type supersede`

---

### Task 7: Deploy script, guards, as-built notes, PR

**Files:**
- Modify: `script/V3UtilsRouter.s.sol` (deploy `OrderValidator(18446744073709551)`, `setOrderValidator`; add
  `orderValidator` to `Deployment`), `test/router/Deploy.t.sol`, `test/router/Selectors.t.sol` (router selector list
  gains `invalidateNonces`, `minNonce`, `isOrderUsed`, `lineage`, `setOrderValidator`, `orderValidator`; `test_sizes`
  gains `OrderValidator`), `docs/superpowers/specs/2026-11-25-router-order-validation-design.md` §10

- [ ] **Step 1: Failing guards** — `Deploy.t.sol::test_deploy_base_registersEverything` asserts
  `router.orderValidator() != address(0)` and `OrderValidator(router.orderValidator()).maxPlatformFeeX64() == 18446744073709551`;
  selector/size tests updated. Run → FAIL. **Step 2: Implement** the script change. **Step 3: Run** → PASS.
- [ ] **Step 4: Full suite** — `FOUNDRY_EVM_VERSION=cancun forge test` → PASS; paste the summary line into §10.
- [ ] **Step 5: As built** — fill spec §10: final v6 type strings (link the fixture), storage layout of `OrderAuth`,
  sizes from `forge build --sizes`, gas of `executeAutomation` for an adjust with/without lineage write (from
  `forge test --gas-report` on the fork test), anything that deviated from the spec.
- [ ] **Step 6: Commit** — `feat(router): deploy OrderValidator; as-built notes`
- [ ] **Step 7: Push and open the draft PR**

```bash
git push -u origin feat/v3-router-enforcement
gh pr create --draft --repo KrystalDeFi/v3utils --base feat/v3-router --head feat/v3-router-enforcement \
  --title "feat(router): on-chain order validation (v6 orders, lineage, OrderValidator)" --body "<summary + spec link + follow-ups>"
```
