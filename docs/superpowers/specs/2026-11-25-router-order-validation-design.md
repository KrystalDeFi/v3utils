# V3UtilsRouter: on-chain order validation (order v6, position lineage, OrderValidator)

Status: approved 2026-11-25. §3's price non-goal was superseded by `2026-11-30-router-price-enforcement-design.md`
(PR #66, branch `feat/v3-router-enforcement`; not carried into this branch) (TWAP-priced whole-action value check) on 2026-12-01, and **is back in force since 2026-12-16**, when that layer was
removed (§11). Of §6.5's "not checked", `timeBuffer` is now checked as spacing between recurring rebalances (§11).
Branch `feat/v3-router-orders`, stacked on `feat/v3-router` (PR #65). Extends
`2026-11-18-v3utils-router-design.md` (the router spec); section refs like "router §6.2" point there.

## 1. Intent

Today `executeAutomation` checks four things about an order: chain, NFPM, signer, not cancelled
(`_validateOrder`). Together with the holder check, **any order an account signed authorizes any action, with any
params, on any of its positions on that NFPM.** The backend (lp-auto-txn) is the only thing tying an order to a
position, an action and the signed config.

The 2026-11-21 incident showed what that costs: injected tx objects got signed by our operator. The user wants the
backend's checks brought on-chain, so that an operator that runs whatever it is handed can still only do **what the
user signed, on the position they signed it for (or its recurring descendants)**.

Two user ideas drive the design:

1. **Lineage registry.** The router records, for every position minted by an automated rebalance, which chain of
   positions it descends from. An order signed on any ancestor (or the position itself) validates; when the user
   re-signs on a newer position, the chain of authority restarts there.
2. **Validate the tx params against the signed order** as far as possible, so the calldata cannot instruct something
   different from what was signed.

## 2. Goals

- An order authorizes only: its own `tokenId` and that position's automated-rebalance descendants, held by the same
  account; and only the action its order type maps to.
- The action's params are checked against the signed config wherever that needs no price trust (§6.5).
- A newer order supersedes an older one of the same type on the same chain, gaslessly, from its first execution.
- Signed expiry. Signed nonce with an on-chain bulk invalidation (`invalidateNonces`), for future FE/BE use.
- One-shot orders (non-recurring rebalance, exit, range order) run once.
- The router keeps the authorization checks fixed; the parameter checks live in a swappable (until `lock()`)
  `OrderValidator`, so a mistake there is fixed without re-approvals or re-signing.

## 3. Non-goals

- **Price verification.** User decision (2026-11-25): prices are trusted to the operator. No oracle, TWAP or
  pool-price reference for swaps. Signed `swapSlippageX64` / `liquiditySlippageX64` are **not** enforced on-chain.
  Consequence, stated once: a forged AUTO_EXIT with `amountOutMin = 1` still drains a user who has a live exit order.
  The Kafka HMAC signing (krystal-services #9266) closes the injection path; the contract does not.
- **Trigger conditions.** User decision (2026-11-25): no trigger condition is checked on-chain, the range order's
  included. The backend evaluates them on candle highs/lows/closes with a `timeBuffer` history and never re-checks at
  broadcast (up to ~2 min later per attempt), so a spot re-check would revert on any retrace. A forged trigger can
  only rebalance or exit early, under params the user signed.
  *Superseded 2026-12-02: the trigger is now checked at execution, see `2026-12-02-router-trigger-check-design.md`.*
- Backend and frontend work for v6 (typed data, `version/v6` sig helper, lineage events consumer). Listed in §8 as
  follow-ups; not built here.
- ~~Lineage for manual (user `execute`) rebalances.~~ *Reversed 2026-12-09:* the premise was wrong. V3Utils' manual
  rebalance emits the same `ChangeRange` event as V3Automation, and lp-auto-txn's `position_mapping_monitor.go` copies
  the recurring orders on it, so a manual rebalance never broke the chain. The router now links a user's own
  `adjustRange` too (§6.3) and records its reference (trigger-check spec §6.2).

## 4. Anti-goals

- A check that reverts legitimate automation in normal market movement (e.g. requiring the trigger price still hold
  at broadcast). A validator that bricks recurring rebalances is worse than none.
- Superseding across order types: re-signing a rebalance order must not kill the compound order on the same chain.
- Any validator power to move funds: it is called by `staticcall` only.

## 5. Approaches (decided: B)

- **A. Everything in the router.** One fixed contract, simplest audit. Rejected: the router has 6.2 KB of margin
  (18.4 of 24.6 KB) and any check fix means a new router, new approvals, new signatures.
- **B. Router does authorization, a pluggable `OrderValidator` does params.** *User's pick.* The router keeps the
  fixed checks (signature, cancel, nonce, expiry, holder, lineage, supersede, one-shot) and writes lineage; it
  `staticcall`s the validator registered for the router with `(action, actionData, order, position view)`. The
  validator is frozen by `lock()` like the modules. Before lock ADMIN can swap in a weaker validator — the same power
  ADMIN already has over modules.
- **C. Each flow module validates its own params.** Rejected: order parsing spreads over CoreMint/CoreModify (~15 KB
  each), and every future flow has to remember to validate; forgetting is a silent hole.

Order struct: **new v6** (user's pick) over keeping `StructHash.Order` — users re-sign for the router's domain anyway,
and v6 adds a signed expiry and nonce and replaces strings with enums.

Re-sign: **both** supersede-on-first-use and a nonce (user's pick). The nonce is in the contract now; FE/BE may sign
nonce 0 until they integrate `invalidateNonces`.

## 6. Design

### 6.1 Order v6

EIP-712 domain: name `V3UtilsRouter`, version `1` (unchanged — no orders exist under it yet). New struct, hashed in the
router (a `StructHashV6` library compiled in, replacing `StructHash.Order` there; V3Automation keeps `StructHash`).

```
OrderV6 {
  uint64  chainId;
  address account;        // the signer; every per-account record below is keyed by it
  address nfpm;
  uint256 tokenId;        // position the user signed on
  uint8   orderType;      // OrderType enum
  OrderConfigV6 config;
  uint64  signatureTime;  // set by the backend at sign time (unix s), as today
  uint64  expiration;     // unix s; 0 = never
  uint256 nonce;          // valid iff nonce >= minNonce[account]
}
enum OrderType { REBALANCE, RANGE_ORDER, AUTO_COMPOUND, AUTO_HARVEST, AUTO_EXIT }
```

`OrderConfigV6` carries the same content as today's `OrderConfig` (all five sub-configs, so the backend can keep
verifying a row's config from the signature, per #9266), with these changes:

- Every `string` type becomes a `uint8` enum: condition type (`NONE, TICK, PRICE, RATIO`), action type
  (`TICK, PRICE, RATIO`), auto-compound/harvest condition type (`FEE_BASED, TIME_BASED`).
- Rebalance: `autoCompound` becomes an explicit `bool compoundFees` (today only `feeToPrincipalRatioThreshold != 0`
  matters; the value is never compared). The gte/lte action split stays as signed today.
- Auto-exit: add `bool withdrawOnly`. Today `tokenOutAddress == 0` means "no swap", but in the router `address(0)` is
  native; v6 makes the two explicit.
- Auto-harvest gets its own action struct instead of reusing the exit action (v5 shares `AutoExitAction`, and the
  backend reads an empty token out as "keep as paid" for harvest too), with `bool keepAsPaid` and `tokenOutAddress`,
  so harvest-to-native can be signed. *My call* (from the builder check): the typehash is fixed in the router, so the
  ambiguity has to be settled now.
- Range order: drop `gteTickAbsolute` / `lteTickAbsolute` — the backend never reads them (it uses the position's own
  ticks).
- `maxGasProportionX64` is signed explicitly for every type. The backend's "0 means default 0.29" for
  compound/harvest moves to sign time; on-chain 0 means no gas fee allowed.
- Types (user decision, 2026-11-25): **v5's field names and types are kept for every field the router and
  validator do not read** (ratios, slippages, `minFeeEarnedUsdX64`, condition offsets, `timeBuffer`, …), so the
  backend's v6 helper is a v5 copy plus the deliberate changes. Read fields compared by order or used in arithmetic
  become unsigned: `maxGasProportionX64` → `uint64`, rebalance price-action offsets → `uint160`,
  `signatureTime` → `uint64`. Equality-only reads (`chainId`) keep v5's type. Ratios stay `int256` X64 (the validator
  never reads them; a ratio of 1.0 is 2^64 and would not fit `uint64`). The full list is in the plan, Task 1.

Exact field list, ordering and typehash strings: builder's call, documented in the code and in §10 as built.

### 6.2 Router: `executeAutomation`

Signature unchanged: `executeAutomation(account, nfpm, tokenId, action, actionData, order, signature)`. Checks, in
order (each a distinct custom error):

1. `nfpm` has an adapter; `account` holds `tokenId` (wallet or farm) — unchanged.
2. Decode `OrderV6`; `chainId`, `account`, `nfpm` match; `expiration == 0 || block.timestamp <= expiration`;
   `nonce >= minNonce[account]`.
3. Signature valid for `account` (EOA or ERC-1271, `SignatureValidator`); digest not cancelled; if one-shot, digest
   not used.
4. **Lineage** (§6.3): `order.tokenId` is `tokenId` or an ancestor of it on `account`'s chain.
5. **Supersede** (§6.4): the order is not older than the newest order of its type already run on this chain.
6. Build the position view (§6.6) and `staticcall` `orderValidator.validate(...)`; any revert bubbles, and an answer
   other than `validate.selector` reverts `NoOrderValidator` (a target with no code or a catch-all fallback
   returns nothing, which must not read as a pass).
7. Record the automation account/target (as today), delegatecall the flow.
8. After the flow: write supersede state, mark one-shot used, write lineage if the flow minted a position (§6.3),
   emit `OrderExecuted(account, digest, nfpm, tokenId, action)`.

`hashOrder(bytes)` hashes v6. `cancelOrder` / `isOrderCancelled` unchanged. New:
`invalidateNonces(uint256 newMinNonce)` (caller's own; must increase; emits `NoncesInvalidated(account, newMin)`),
`minNonce(account)`, `isOrderUsed(account, digest)`, `lineage(account, nfpm, tokenId)`.
`setOrderValidator(address)` (ADMIN, needs code, frozen by `lock()`), `orderValidator()`.
`executeAutomation` reverts if no validator is set.

**One-shot types:** REBALANCE with `recurring == false`, AUTO_EXIT, RANGE_ORDER. Marked used after a successful run
(`used[keccak(account, digest)]`). Compound, harvest and recurring rebalance are reusable.

### 6.3 Lineage

Router-own storage, keyed by account so a transfer breaks the chain:

```
link[keccak(account, nfpm, tokenId)] = { uint256 root; uint32 seq }   // unset => root = tokenId, seq = 0
```

- **Write:** when an automated AUTO_ADJUST mints `newId` from `oldId`:
  `link[newId] = { root: root(oldId), seq: seq(oldId) + 1 }`. Emit
  `PositionLinked(account, nfpm, oldId, newId, root, seq)` (the backend can map positions from this).
  The flow reports the minted id through a new per-call flow-state field `RouterStorage.mintedTokenId` (set by
  `adjustRange` under automation, read and cleared by the router after the delegatecall; appended to the layout).
  Written for every automated rebalance, recurring or not, because the backend carries compound/harvest/exit orders
  across a one-off rebalance too.
- **Write, manual (2026-12-09):** a user's own `adjustRange` through `execute` links the same way, under the caller's
  account (`execute`'s account is always `msg.sender`, who holds `oldId`), so a manual rebalance does not break the
  recurring orders, as with V3Utils. `adjustRange` reports `mintedTokenId` under `execute` too, plus the replaced
  position in two appended flow-state fields `mintedFromNfpm` / `mintedFromTokenId` (written only outside automation,
  where the router knows the target itself). `execute` links, emits `PositionLinked`, clears all three, and records
  the mint's reference price (`AutomationPrice.recordReference`). A root above 2^224 is skipped instead of reverted:
  bookkeeping never blocks a user's own action. Cost: about 140k gross execution gas per manual rebalance, about 80k
  net after the temporary slots' refunds (the link and the reference are two new storage slots).
  Consequence, accepted: any order of the account signed on an ancestor now reaches the manual mint, one-shot orders
  included, as with automated links. lp-auto-txn marks one-shot rebalances done on the event, so it does not run them.
- **Check:** with `L(x) = link[keccak(account, nfpm, x)]` (defaults as above), an order signed on `Q = order.tokenId`
  is valid for position `P = tokenId` iff `root(Q) == root(P) && seq(Q) <= seq(P)`.
- **No forks:** the validator requires `position.liquidity != 0` for AUTO_ADJUST, so an emptied position cannot be
  rebalanced again into a second child with the same `seq`. *Revised 2026-12-10 (PR #66 review, user decision):*
  that does not hold once the emptied parent is refilled, and a user's own `adjustRange` (linked since 12-09) never
  passes the validator. So the router records a "has child" bit per position when it links one: an automated
  rebalance of a position that has a child reverts `AlreadyRebalanced()` (after the flow), and a user's own
  rebalance of one mints an unlinked position that starts its own chain.
- Packing (`root` is a tokenId; real ids fit far below 2^224) is builder's call.

*My call, changed from the shape discussed in chat:* chat proposed `anchor[newId] = order.tokenId` (the authorizing
order's id). That breaks when only one order type is re-signed: rebalancing under a rebalance order re-signed on T
would anchor the child to T and cut off a compound order signed on the root. Root + sequence per position, with
superseding tracked per order type (§6.4), keeps every type's chain intact.

### 6.4 Supersede (per chain, per order type)

```
latest[keccak(account, nfpm, root, orderType)] = { uint32 seq; uint64 signatureTime }
```

- **Check:** refuse if `(seq(Q), order.signatureTime) < latest` (lexicographic).
- **Write after a successful run:** `latest = max(latest, (seq(Q), order.signatureTime))`.

So once an order signed on a newer position (or later on the same position) runs, every older order of that type on
the chain is dead for good; other types are untouched. Recurring copies in the backend keep the original
`signatureTime`, which is consistent. Window: an older order still runs until the newer one first runs — the nonce
(§6.2) closes that when FE/BE integrate it.

*As built 2026-12-11 (lp-auto-txn parity).* A recurring rebalance is superseded only by a newer **recurring**
rebalance that ran. lp-auto-txn keeps one recurring and up to three one-shot rebalances per position and, whatever
rebalance runs, copies the recurring one to the new position; under the rule above a newer one-shot running first
ended the recurring order (`OrderSuperseded` on the copy). The key gains a flag,
`latest[keccak(account, nfpm, root, orderType, recurringOnly)]`: every run raises the `recurringOnly == false` slot, a
recurring rebalance also raises the `true` one; a recurring rebalance checks the `true` slot, every other order the
`false` slot. So a one-shot is still superseded by any newer rebalance that ran (lp-auto-txn closes one-shots after any
rebalance), and nothing changes for the other types. Cost: a user who replaces a recurring order with a one-shot
(lp-auto-txn deletes the old row) leaves the old signature live on-chain until it is cancelled or its nonce
invalidated; the one-shot running no longer ends it.

### 6.5 OrderValidator (params)

Stateless contract, `validate(uint8 action, bytes actionData, bytes order, PositionView v) external view returns
(bytes4)`, answering its own selector when the action is inside the order. It
decodes `actionData` per action (the same param structs the flows take) and the order, and reverts with a specific
error on mismatch. One constructor-immutable tunable (redeploy to change, before lock): `maxPlatformFeeX64`, the cap
on the unsigned platform fees (protocol/liquidity and the non-gas part of performance). Deploy value 0.1%, twice
today's largest configured fee (v5 tier fee ≤ 0.05%, `auto_lp_v4_performance_fee_percent` 0.05%); *my call*. The
router's 30/30/32% caps still apply on top.

*As built 2026-12-11.* The premise was wrong: production `auto_lp_v4_performance_fee_percent` is 0.02 (2%), so with gas
folded in every compound/harvest failed `FeeAboveSigned` unless the signed gas budget covered the 2% too. User
decision: the validator holds the router to what the user **signed** and keeps a bound only on what comes out of
**principal**. Compound and harvest now carry their own `gasFeeX64` (GAS_FEE on the same earnings as PERFORMANCE_FEE,
farm rewards included; nothing is folded) and the validator checks only `gasFeeX64 <= maxGasProportionX64`. Their
PERFORMANCE_FEE is not signed and is bounded only by the router's admin cap (32%), as with V3Automation.
`maxPlatformFeeX64` (0.1%) still caps `protocolFeeX64` (principal) and the unsigned part of a rebalance's or exit's
performance fee. lp-txn must send gas and performance separately to the router, not folded (#9245 stays for
V3Automation).

**Type → action** (lives in the validator so new order types need no new router; *my call*):
REBALANCE → AUTO_ADJUST; RANGE_ORDER, AUTO_EXIT → AUTO_EXIT; AUTO_COMPOUND → AUTO_COMPOUND;
AUTO_HARVEST → AUTO_HARVEST. Anything else reverts.

**All actions:** `params.nfpm == order.nfpm`, `params.tokenId == tokenId` (the router passes `tokenId`; the flow
already enforces its target).

| Action (order type) | Checks |
|---|---|
| AUTO_ADJUST (REBALANCE) | `position.liquidity != 0`; `compoundFees == config.compoundFees`; `gasFeeX64 <= maxGasProportionX64`; `protocolFeeX64`, `performanceFeeX64 <= maxPlatformFeeX64`; every swap's `tokenOut` is `token0` or `token1`; new range matches the gte **or** the lte action (below). |
| AUTO_EXIT (AUTO_EXIT) | `decrease.liquidity == type(uint128).max` (the flow clamps it to "all"; 2026-12-10: an exact amount could be griefed by anyone adding dust liquidity to the position before the run, so lp-auto-txn must encode the max); `withdrawOnly` ⇒ `swaps` empty and `destToken` a known token (below); else `destToken == tokenOutAddress` and every swap's `tokenOut == tokenOutAddress`; fees as above. |
| AUTO_EXIT (RANGE_ORDER) | full liquidity as above (and a position with no liquidity is refused for both exits, `EmptyPosition`: a decrease of 0 is fees-only, which would add GAS_FEE to PERFORMANCE_FEE); `destToken` and every swap's `tokenOut` `== (zeroToOne ? token1 : token0)`; fees as above. |
| AUTO_COMPOUND | `gasFeeX64 <= maxGasProportionX64` (2026-12-11: gas is its own fee, no longer folded; `performanceFeeX64` is not checked here); every swap's `tokenOut` is `token0` or `token1`. |
| AUTO_HARVEST | `keepAsPaid` ⇒ `swaps` empty and `destToken` a known token; else `destToken == tokenOutAddress` (zero = native) and every swap's `tokenOut == tokenOutAddress`; fees as compound. |

What the user ends up holding is decided by the swaps, so the swap `tokenOut` checks are the ones that matter for the
output. `destToken` names what `amountOut` reports, but the flow also tracks it and calls its `balanceOf` and
`transfer`, so with no swaps it must still be a known token: a pool token, the farm's reward, `weth` or native (the
same set as a swap's `tokenIn`).

**New range** (mirrors `lp-auto-txn/service/executor/util.go:17-126`, using the on-chain current tick `t` instead of
the trigger candle's close, rounding outward to `tickSpacing`, clamped to MIN/MAX tick):

- TICK: `[floor(t - lowerOff), ceil(t + upperOff)]`.
- RATIO: `lo = t - (1 - token0Ratio) * tickWidth`, `hi = lo + tickWidth`, then round.
- PRICE: from the on-chain `sqrtPriceX96` (reversed for `baseToken == 1`):
  `sqrt(P² ∓ off²)` → ticks, swap-and-negate for base 1, then round.

The backend computed its range from the trigger candle, not the broadcast block, so the check does not pin the
bounds to `t`. It requires (user decision, 2026-11-25: the tolerance scales with the range, no constant):

- **Shape as signed.** TICK and RATIO: `hi - lo` equals the signed width after outward rounding (exact). PRICE: the
  width recomputed from the on-chain price, within one `tickSpacing` per side.
  *As built 2026-12-11 (lp-auto-txn parity, user approved):* PRICE offsets are absolute price amounts, so the width in
  ticks moves with the price, and the backend sizes the range at its trigger block's price. With the width pinned to
  the execution price, a ±30% range on a spacing-1 pool reverted `RangeMismatch` after a 0.05% move (±10% at
  spacing 10 after 1%). The width may now be anything between the widths expected at the current price moved 5% down
  and up (the width is monotonic in the price), plus one spacing per side. 5% is about twice the 200-tick spot gate,
  for the backend's trigger-to-execution lag. Placement is still checked at the current price.
- **Placed as signed.** The new range overlaps the expected one (derived at `t` as above, rounded outward and
  clamped). When the expected range covers `t`, the new one must cover it too (`lo <= t < hi`): it may sit anywhere
  around `t`, and only reverts if the price has left the new range before the tx lands.
- **One-sided ranges are allowed** (2026-12-10, user decision: it is the user's intention). A signed shape can put
  the whole range above or below the price (TICK with a zero upper offset at an aligned tick, RATIO with
  `token0Ratio <= 0` or `>= 1`); the new range then only has to overlap the expected one, so it may be off by up to
  its width either way. RATIO is anchored by the signed ratio (it used to be checked for width only).

Gte vs lte: the validator accepts either action — the backend picks one from the trigger direction, which is
off-chain (and for base-1 price conditions is flipped relative to the user's wording), and accepting either loses
nothing worth protecting.

**Not checked:** trigger conditions (§3), `timeBuffer`, swap and liquidity
slippage, `minLiquidity`, compound/harvest fee-based or time-based conditions (USD and history), the condition's
`sqrtPriceX96`.

### 6.6 Position view and adapters

The validator needs the position and pool state, which only adapters (delegatecall-only) can read. The router builds
`PositionView { Position pos; uint160 sqrtPriceX96; int24 tick; int24 tickSpacing }` by delegatecalling the NFPM's
adapter: `position(nfpm, tokenId)` (exists) and a new `poolState(nfpm, key) returns (sqrtPriceX96, tick,
tickSpacing)` (new `IAdapter` function; Uni/Pancake/Aero `slot0`, Algebra `globalState`, per adapter). All five
adapters gain it and are re-registered.

### 6.7 Storage

- Router-own (never written by modules): `minNonce`, `used`, `link`, `latest`, `orderValidator`… *builder's call*
  whether `orderValidator` sits in router-own storage or `RouterStorage` (it is a registry; `lock()` must freeze it
  either way).
- `RouterStorage` (append-only): `mintedTokenId` (per-call flow state, cleared by the router).

## 7. Constraints

- Router stays under 24,576 B runtime with v6 hashing; measure with `forge build --sizes`. If it does not fit, stop
  and raise it — do not move hashing or signature checks into the validator.
- Solidity/foundry versions and fork-test setup as the router spec (§7, §8 there). Fork tests need cancun for Aero.
- All validator math must match the backend's rounding exactly where an exact check is used (TICK/RATIO width).

## 8. Follow-ups

Not in this PR: FE v6 typed data; lp-auto-txn `version/v6` sig helper and order picking (newest per
type); consume `PositionLinked` instead of `AdjustRange` for mapping; integrate `invalidateNonces` on re-sign.

## 9. Testing

Unit tests for every check and error (lineage across 3 generations, transfer breaks it, supersede per type, re-sign
mid-chain, one-shot, expiry, nonce, validator per action incl. current tick at range edges, rounding and MIN/MAX clamps), plus fork
tests of a recurring rebalance chain end to end on at least Uni v3 (Arbitrum) and Aero (Base). Port the backend's
range-calculation test vectors (`util.go` tests) into the validator tests.

## 10. As built

Branch `feat/v3-router-enforcement`. Test run at the end of the branch: 474 tests passed, 0 failed, 0 skipped (474 total tests), 38 suites (`FOUNDRY_EVM_VERSION=cancun forge test`); router suite 398 passed (`--match-path "test/router/**"`).

**Type strings.** The final v6 EIP-712 types (17 structs, `uint64` slippages and `timeBuffer`) are in
`test/router/fixtures/order-v6.json` (`types`, a sample `message` and `_expectedDigest`); the fixture is the contract
with the FE and lp-auto-txn. Domain unchanged: `V3UtilsRouter` / `1` / chainId / router.
`Order(int64 chainId,address account,address nfpmAddress,uint256 tokenId,uint8 orderType,OrderConfig config,uint64 signatureTime,uint64 expiration,uint256 nonce)`
(`account` since f5599ea; `PriceRef[] priceRefs` removed 2026-12-16, §11).

**Storage.** Router-own regular storage, in order (`forge inspect V3UtilsRouter storageLayout`):

| Slot | Variable | Notes |
|---|---|---|
| 0-2 | `_roles`, `_paused`, `_status` | unchanged |
| 3-4 | `_cancelledOrder`, `_orderUsed` | `OrderAuth` |
| 5 | `_minNonce` (account => uint256) | `OrderAuth` |
| 6 | `_orderValidator` | `OrderAuth`; set by ADMIN until `lock()` |
| 7 | `_link` (key => `Link{uint224 root; uint32 seq}`) | key = keccak(account, nfpm, tokenId) |
| 8 | `_latest` (key => uint96 `(seq << 64) OR signatureTime`) | key = keccak(account, nfpm, root, orderType, recurringOnly) (flag added 2026-12-11, §6.4) |
| 9-10 | `_initialized`, `_lastRunAt` | recurring spacing (§11) |

`RouterStorage` appends: `mintedTokenId`, `refSqrtPriceX96` (12-02 spec), `mintedFromNfpm`, `mintedFromTokenId`. The
price layer's `earned*` / `fee*` / `paid*` lists were removed on 2026-12-16 (nothing is deployed, so no slot is
reserved for them).

**Sizes** (`forge build --sizes`, runtime bytes; limit 24,576): V3UtilsRouter 24,554 (22 B margin), CoreMint 14,875,
CoreModify 16,345, OrderValidator 10,949, PriceGuard 13,042, AutomationPrice 7,760, UniV3Adapter 9,312,
AerodromeAdapter 8,951, RamsesV3Adapter 8,850, AlgebraV1Adapter 7,775, AlgebraIntegralAdapter 8,062, AeroGaugeFarm 5,673.
`Selectors.t.sol::test_sizes` covers all of them.

**Gas.** `executeAutomation` figures from the price-enforcement gas report (a run includes the guard snapshot and
check; see its §11): exit 916,444; compound 1,021,791; rebalance up to 1,303,253 (includes the lineage write).

**Deploy.** `script/V3UtilsRouter.s.sol` deploys `OrderValidator(18446744073709551)` and calls `setOrderValidator`;
`Deployment.orderValidator` exposes it; `Deploy.t.sol` asserts both.

**Deviations from this spec.**
- `weth` reaches the validator as `PositionView.weth` (appended after `reward`), not as a `validate()` argument or
  validator immutable: no signature change, one router storage read.
- *(Removed 2026-12-16 with the price layer.)* The validator required `PriceRef`s for the order's tokens and kept
  unpriced rewards unswapped (`MissingPriceRef`, `BadPriceRef`, `UnpricedRewardSwap`).
- Link packs `root` as `uint224` and `latest` as a `uint96` (the spec left packing to the builder); `OrderAuth` lives
  in `src/router/base/OrderAuth.sol`.
- The `mintedTokenId` gate is unobservable in tests (`execute` clears it anyway), and the fork `_assertRecordCleared`
  does not check slot 12. *(2026-12-09: the gate is gone; `adjustRange` reports every mint, see §6.3 "Write, manual".)*

**Known limitations (parked for the final review).**
- Lineage `(root, seq)` cannot tell an ancestor from a same-depth cousin. If an emptied root position is refilled,
  a recurring order on it can mint a second child with the same `(root, 1)`, and an order later signed on one child
  then passes on the other. The "no forks" assumption in §6.3 holds only without refills. Correction (final review):
  the account is not the only one who can refill: NFPM `increaseLiquidity` is permissionless, so anyone can. Still
  harmless value-wise: the fork child is dust and spacing shares the root's clock. Fixed since (f87172e): a
  position with a linked child refuses AUTO_ADJUST (`AlreadyRebalanced`).
- A future `signatureTime` can block later re-signs (signer-only harm).
- `@custom:security` lists in `OrderAuth` lack lineage/supersede; `TokenIdTooLarge` lacks `@dev`.

## 11. Price layer removed (2026-12-16)

User decision, 2026-12-16: keep the order verification on-chain and drop the price-impact / TWAP verification of
`2026-11-30-router-price-enforcement-design.md`. §3's non-goal holds again: swap prices and slippage are the
operator's, and the signed `swapSlippageX64` / `liquiditySlippageX64` are not enforced on-chain.

**Kept.** Everything in this spec (order v6, lineage, supersede, one-shot, the validator) plus what later work added
to it: the trigger check at execution and the recorded reference price (`2026-12-02-router-trigger-check-design.md`),
the review fixes (`EmptyPosition`, `NotFullExit` with `type(uint128).max`, `destToken` binding, `AlreadyRebalanced`)
and the recurring-rebalance spacing: a recurring
rebalance reverts `TooSoon` until its signed `timeBuffer`, capped at `MAX_TIME_BUFFER` (12 h), has passed since its
chain's last recurring run (`lastRunAt`). The spacing needs no price, and without a value check it is the main limit
on how often an operator can churn a position.

The PR #66 review fixes that are not about orders (adapter `beforeCustody` for Integral farming and Ramses gauge
rewards, the killed-gauge fallback to the wallet, a staked compound with nothing to add staying staked, the ENSHRINED
dust rounding) ship separately, on top of PR #65.

**Removed.**
- `PriceGuard`, `IPriceGuard`, `setPriceGuard` / `priceGuard()`, `ValueChecked`, and the guard errors
  (`PriceDeviation`, `ValueLoss`, `GuardMismatch`, `InvalidPriceRef`, `NotConverted`, `ShortRedeposit`, `NoPriceGuard`,
  `AmountTooLarge`). Review findings #5 (exit converts fully) and #9 (rebalance re-deposits the principal) were
  closed by guard checks valued at the TWAP; they are open again and accepted. Concretely, the validator binds
  where an exit's, range order's or harvest's swaps go, not that they happen: an empty or dust swap list passes, the
  account receives the unconverted tokens and the one-shot order is used. lp-auto-txn never sends such a run (a failed
  swap build retries, then fails the run).
- The `AutomationPrice` library. The router does the validator call, the spacing and the reference recording itself
  and links no library (23,480 B, 1,096 B margin), so `make verify-v3router` needs no `--libraries`.
- `UniOracleLib`, `PriceMath`, `PriceConstants`; the adapters' `ensureObservations`, `poolTicks` and
  `observationTarget` constructor arg; the oracle-history growth on user and automated paths (`TwapWarming`); the
  deploy script's observation table and `OBSERVATION_TARGET`.
- `PriceRef[] priceRefs` in the signed `Order` (the type string above; the FE and lp-auto-txn sign the new one) and the
  validator's `MissingPriceRef` / `BadPriceRef` / `UnpricedRewardSwap`: an exit or harvest may pay out any signed token,
  and a farm reward may be swapped.
- `FlowReport` and its `RouterStorage` lists (`earned*`, `fee*`, `paid*`), which only fed the guard.
- `AlgebraIntegralAdapter`'s custom-deployer allowlist (`INTEGRAL_CUSTOM_DEPLOYERS`, `UntrustedOracle`): it existed
  because a custom pool's deployer picks the oracle plugin. Integral custom pools (THENA custom, Blackhole CL) can be
  automated again, and Blackhole no longer fails closed for want of an oracle.

**Consequences.**
- A compromised operator can again lose value through swaps it routes, up to whatever `amountOutMin` it sets (§3).
  The order checks still bind which order runs, on which position, with which fees, output token and range shape.
- The trigger check and the recorded reference read spot, now with no spot-vs-TWAP gate around them: a pushed spot
  can make a trigger pass early or skew the next reference (12-02 spec, header note).
- Backend: no `TwapWarming` handling and no per-block retry of `PriceDeviation` / `ValueLoss`; `priceRefs` is not signed.
- Gas: the price layer cost about 0.38M per automated run (12-11 fork traces); the new figures are not measured yet.
