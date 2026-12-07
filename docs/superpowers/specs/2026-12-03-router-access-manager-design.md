# V3UtilsRouter on a shared AccessManager — design

Date: 2026-12-03 · Branch `feat/router-access-manager` (stacked on `feat/v3-router-enforcement`, PR #66)

## 1. Intent

Operator keys are rotated on a routine schedule. Today every automation contract keeps its own
`AccessControl` operator list (`V3Automation`, `V4UtilsRouter`, the three vault automators, and the
draft `V3UtilsRouter`), so one rotation = one multisig transaction **per contract per chain**.

We introduce one OpenZeppelin `AccessManager` per chain that owns the permissions of every **new**
Krystal contract on that chain. A rotation becomes one multisig transaction per chain, regardless of how
many contracts use the key. `V3UtilsRouter` is the first consumer.

## 2. Goals, non-goals, anti-goals

Goals
- `V3UtilsRouter` delegates every privileged check (operator, admin, withdrawer) to the chain's manager.
- The manager has the same address on every chain.
- Operator rotation is a two-step overlap (grant new → backend switches → revoke old) with no window in
  which in-flight automation txs fail.
- The design lets us later move rotation to a dedicated rotation key, and add timelock delays, with
  manager configuration only — no redeploy of the router.

Non-goals
- Retrofitting already-deployed contracts (V3Utils, V3Automation, V4UtilsRouter, vault automators).
  They are not upgradeable; they keep their own roles until they are replaced.
- Emergency kill of a leaked key in minutes (the multisig is the rotator; speed is multisig speed).
- A dedicated rotation key or execution delays at launch (possible later, see §7).

Anti-goals
- Moving any pinned v3utils library CREATE2 address (CommonLib, Nfpm, StructHash) or changing the
  build of the legacy contracts. This rules out bumping v3utils' solc/OZ (see §4).
- Any state where a router function is callable by nobody-intended because a role mapping was missed
  in a way that *opens* access. (AccessManager's default — unmapped function ⇒ `ADMIN_ROLE` — keeps
  mistakes closed.)

## 3. Constraints

- v3utils compiles everything with solc 0.8.15 and OZ 4.9.6. OZ's `AccessManager`/`AccessManaged`
  need `^0.8.20`. Metadata includes remappings and settings, so a dependency change moves every
  pinned library address (`foundry.toml` notes; PR #60).
- Router runtime is ~23,036 B (limit 24,576). Removing `AccessControl` frees more than the managed
  client adds; still check size.
- The router delegatecalls modules/adapters/farms that use the ERC-7201 `RouterStorage`; nothing in
  the router may add a plain-slot variable those could collide with.
- Admin today is the Safe `0x9A99252A76f7B40Cbf2002a8dB2977C85fA306DF` (same address on every chain;
  recreated by replay where missing).

## 4. Approaches

Considered (user picked 1 on 2026-12-03):
1. **Fully managed (picked).** Router is `AccessManaged`; every privileged function is `restricted`;
   the manager maps selector → role. One place per chain for all permissions; built-in execution/grant
   delays and guardian for later; safe default for unmapped functions. Cost: per-deploy role mapping
   and admin calls routed via the manager.
2. Hybrid — keep `AccessControl` for admin/withdrawer, ask the manager only for operator. Smaller change,
   but two permission systems, admin still per-contract, timelock still separate.
3. Own minimal `OperatorRegistry` — avoids the OZ bump but is hand-rolled access code and loses delays
   and guardian.

Within 1, how the router gets OZ5 semantics (my call, user offered a bump):
- **Picked: port `AccessManaged` to 0.8.15** inside v3utils (verbatim logic from OZ at v4utils' commit 441b1c1c
  `AccessManaged.sol` + `AuthorityUtils.sol`, plus the `IAccessManager`/`IAuthority` interface subset
  it calls). The manager contract itself is the unmodified OZ `AccessManager` as vendored in v4utils, which
  is at OZ commit 441b1c1c (untagged, between v5.3.0 and v5.4.0; not the v5.3.0 tag, which would give a different
  manager address, 0xCB45...528e).
- Rejected: bump the whole repo to ≥0.8.20/OZ5 (rewrites deployed contracts' sources, moves pinned
  addresses); dual solc + dual OZ in one Foundry project (new remappings move every address; fragile
  build).

## 5. Design

### 5.1 The manager
- Contract: OZ `AccessManager`, unmodified, at the v4utils submodule commit 441b1c1c (untagged, between v5.3.0
  and v5.4.0; see §4). The deploy script pins the build with `CREATION_CODE_HASH` and refuses any other. `initialAdmin` = Safe `0x9A99…06DF`.
- Built in v4utils under a **new, separate foundry profile** `accessmanager` (my call): solc 0.8.26,
  `evm_version = "paris"` (no PUSH0/MCOPY, so the same bytecode runs on every target chain),
  `optimizer_runs = 200`, `bytecode_hash = "none"`. v4utils' default profile (cancun, 10,000 runs) is
  **not** touched, so none of its existing CREATE2 addresses move.
- Deployed via CREATE2 through the deterministic deployer `0x4e59b44847b379578588920cA78FbF26c0B4956C`
  (the same factory v4utils' `CommonScript` already uses) with a fixed salt → same manager address on
  every chain. Script: `v4utils/script/AccessManager.s.sol`. The Safe need not exist yet at deploy time
  (the admin is just an address), but must exist before the first Safe batch on that chain.
- The compiled creation code (from the pinned profile) is committed to v3utils
  (`test/router/fixtures/`) and is the **single source of truth** for the manager address: v3utils
  tests deploy the real manager from it via `deployCode`, and the v3utils deploy script computes the
  CREATE2 address from it and asserts that code exists there on the target chain.

### 5.2 Roles (uint64 ids, labelled on-chain with `labelRole`, recorded in a table in the repo docs)
| id | label | holders at launch | used for |
|----|-------|-------------------|----------|
| 0 | `ADMIN_ROLE` (OZ built-in) | Safe | manager admin; also every router function left unmapped |
| 1 | `V3_ROUTER_OPERATOR` | the lp-auto-txn operator key(s) for v3 router automation | `executeAutomation` |
| 2 | `WITHDRAWER` | same holders as today's router WITHDRAWER (deployer key per the Elysium/Base practice) | `withdrawERC20`, `withdrawERC721`, `withdrawNative` |

Router functions that stay unrestricted (no `restricted` modifier): `execute`, `cancelOrder`,
`initialize` (keeps its own `tx.origin` initializer guard), `onERC721Received`, and all views.

- Operator roles are **per product** (my call): future consumers get their own ids (e.g. v4 router
  operator, vault operator) so a key for one product cannot run another. Rotating a key that holds
  several roles is still one Safe tx (manager `multicall` of grants/revokes).
- Router admin functions (`set*`, `lock`, `pause`, `unpause`) are **not mapped** — they fall to
  `ADMIN_ROLE` (my call: fewer mappings to get wrong; a dedicated config/pauser role can be added later
  by mapping those selectors, no redeploy).
- All grant/execution delays = 0 at launch (same trust as today).

### 5.3 Router changes
- Replace `AccessControl` with the ported `AccessManaged` client:
  - the constructor stays no-arg (`_initializer = tx.origin`). `initialize` drops its
    `admin`/`operator`/`withdrawer` args and takes `authority` (non-zero) instead; it still sets swap
    router, fee taker, native config and the default fee caps, so that part needs no Safe signature.
    The authority is stored in a dedicated ERC-7201 slot (not slot 0).
  - `restricted` modifier = OZ semantics: `canCall(msg.sender, address(this), msg.sig)`; immediate →
    ok; delayed → `consumeScheduledOp`; else revert `AccessManagedUnauthorized(caller)`.
  - `authority()`, `setAuthority(address)` callable only by the current authority (lets the Safe move
    the router to a new manager), `isConsumingScheduledOp()`.
  - The manager's `execute` path (caller == manager) must work, since `AccessManager.canCall` handles
    `caller == address(this)` via its executing-op check — keep OZ's logic verbatim.
- Every `onlyRole(...)` becomes `restricted`.
- Remove `ADMIN_ROLE`/`OPERATOR_ROLE`/`WITHDRAWER_ROLE` constants and the AccessControl ABI
  (`hasRole`, `grantRole`, …). Off-chain checks move to `manager.hasRole(roleId, account)`.
- Only the router's external entry point is checked; delegatecalled modules are unchanged.
- `lock()` does not freeze `authority` (moving to a new manager must stay possible; equivalent power to
  today's DEFAULT_ADMIN after lock). Update the router's `@custom:security` NatSpec to say the manager's
  `ADMIN_ROLE` now carries the custody-level power.
- Expected cost: one extra STATICCALL to the manager per privileged call (~5–7k gas on
  `executeAutomation`); accepted.

### 5.4 Deployment flow (changes ops)
Today the deployer registers modules/adapters/farms/validator/guard in the deploy broadcast, then hands
roles to the Safe. With a shared manager, mapping `executeAutomation` to the operator role is a manager
admin action, so **a Safe signature is needed for every new router regardless**; the registry goes into
that same Safe tx:
1. `script/V3UtilsRouter.s.sol` (rewritten): computes the manager address from the fixture and asserts
   code exists there; deploys router + modules/adapters/farms/validator/guard; calls
   `initialize(authority = manager, swapRouter, feeTaker, weth, nativeMode)`. It no longer registers
   anything and no longer grants/renounces roles. `Deploy.t.sol` is redone to match.
2. The same script writes a Safe Transaction Builder JSON batch: one `manager.multicall` containing
   - `setTargetFunctionRole(router, [executeAutomation], 1)`,
     `setTargetFunctionRole(router, [withdrawERC20, withdrawERC721, withdrawNative], 2)`;
   - `labelRole` for ids not yet labelled on that chain;
   - `grantRole(1, operator, 0)`, `grantRole(2, withdrawer, 0)` when not already members;
   - the registry as `manager.execute(router, data)` calls: `setModule`, `setAdapter`, `setFarm`,
     `setAutoSelector`, `setOrderValidator`, `setPriceGuard` (and any later config change).
3. Safe signs one tx per chain → router live. `Verify.s.sol` (extended) reads back the mapping, role
   members and registry.
4. `lock()` stays a **separate, manual** Safe action after verification, as today.

`script/GrantRole.s.sol` and `script/Init.s.sol` stay for the legacy contracts only; router references
in them, if any, are removed. The router has no live off-chain consumer of its role constants yet; the
lp-auto-txn router integration reads `manager.hasRole(1, key)` when it is built.

Scope of this work: the v3utils changes above, plus a v4utils PR with the `accessmanager` profile and
`AccessManager.s.sol`. The per-chain manager deployments and Safe batches are ops, run at rollout.

### 5.5 Rotation runbook (operator key)
1. Safe: `manager.grantRole(1, newKey, 0)` (batched across chains as one tx per chain).
2. Backend switches its KMS key to `newKey`; wait for in-flight txs from `oldKey` to settle.
3. Safe: `manager.revokeRole(1, oldKey)`.
Steps 1 and 3 can be batched with the next rotation's step 1 to keep it at one Safe tx per chain per
rotation.

### 5.6 Tests
- Unit/fork test bases deploy the real manager from the fixture, set mappings as in §5.4, and grant
  roles; existing tests that `vm.prank(operator)` keep working once setup is switched.
- New tests: unauthorized caller reverts `AccessManagedUnauthorized`; unmapped function only callable
  by `ADMIN_ROLE`; `manager.execute(router, setX)` works; operator rotation (grant new, revoke old) —
  old key reverts, new key runs; `setAuthority` only by current authority; a role with an execution
  delay forces schedule → execute (covers the port's delayed path); granting a delayed role makes an
  immediate call revert.
- Port fidelity: a differential test of the ported `canCallWithDelay` against the OZ semantics (cases: immediate,
  delayed, unauthorized, manager-as-caller). **Dropped** (see §8): the port is byte-identical to OZ below the pragma
  and behavioural tests against the real manager cover it.

## 6. Left to the builder
- Exact salt, file/contract names for the port (suggest `src/router/access/`), fixture format.
- How the deploy script emits the Safe batch (Transaction Builder JSON or a forge script that prints
  calldata) and how the verify script reads the mapping back.
- Whether existing router tests switch via a shared setup helper or per suite.

## 7. Later (not now, no redeploy needed)
- Dedicated rotation key: `setRoleAdmin(1, OPERATOR_ADMIN)`, grant `OPERATOR_ADMIN` to the key, set a
  grant delay on role 1, alert on `RoleGranted`; Safe keeps `ADMIN_ROLE` and can revoke.
- Timelock on admin: give router config selectors their own role with an execution delay; keep a
  zero-delay pauser role so `pause` stays fast.
- Other consumers (next v4 router, vault v3 automators) point at the same manager with their own
  operator role ids.

## 8. As built

Role table (ids and on-chain labels from `RouterAccess`; set by the deploy batch via `labelRole`):

| Id | Label | Held by | Mapped functions on the router |
|----|-------|---------|--------------------------------|
| 0 | `ADMIN_ROLE` (manager built-in) | the Safe | every function not mapped below (registries, config, `pause`/`unpause`, `lock`) |
| 1 | `V3_ROUTER_OPERATOR` | the backend operator key | `executeAutomation` |
| 2 | `WITHDRAWER` | the rescue address | `withdrawERC20`, `withdrawERC721`, `withdrawNative` |

Deploy flow: `script/V3UtilsRouter.s.sol` computes the manager address from the fixture and `ADMIN`, requires it to be
deployed with `ADMIN` as admin, deploys and `initialize`s the router against it (the deployer holds no role), and writes
`safe-batches/v3router-<chainId>-<router>.json`: one Safe Transaction Builder transaction, `manager.multicall(calls)`.
The calls are the two `setTargetFunctionRole` mappings, the two `labelRole`s, `grantRole` for the operator and withdrawer
(skipped when already held, so a second router on the same manager only maps its own selectors), then
`manager.execute(router, ...)` for the registries (6 `setModule`, 4 `setAutoSelector`, validator, guard, each adapter and
farm). `lock()` is never in the batch. After the Safe executes it, `script/CheckV3UtilsRouter.s.sol` (`make
check-v3router`) reads the state back and reverts on the first mismatch; `lock()` is then called by hand. The Base-fork
`Deploy.t.sol` suite is the end-to-end test (deploy, execute the batch as the admin, check); no chain has a manager yet,
so there was no live dry run. Operator rotation follows the §5.5 runbook unchanged.

Router runtime size: 21,761 B (`test_sizes`; limit 24,576).

Gas on `executeAutomation`: the access check is one `canCall` staticcall to the manager. Measured by calling
`executeAutomation` as the operator with an unregistered NFPM (it reverts `UnsupportedNfpm` right after the check, the
same point on both versions) from a cold state (`vm.cool` on the manager and router) on this branch against commit
`14233c3` (the router with its own `AccessControl`, checked out in a throwaway worktree): 24,012 gas now vs 14,793 gas
before, about +9,200 gas per automation run (the cold account access to the manager, its role/target/delay storage reads
and the staticcall decoding, against a single local role SLOAD). A warm manager (a second run in the same transaction or
block-level access list) costs less.

Provenance: the `src/router/access/` ports are from OpenZeppelin Contracts as vendored in v4utils at commit 441b1c1c
(untagged, between v5.3.0 and v5.4.0), not from the v5.3.0 tag. The manager address (0x5df2...9257 for the Safe as
initial admin) depends on that exact commit; the v4utils deploy script pins `CREATION_CODE_HASH`.

Admin handover: the manager's CREATE2 address is fixed by its initial admin (the Safe), so both scripts derive it from
`RouterAccess.SAFE` (override: `MANAGER_INITIAL_ADMIN`, for fork tests) and separately require `ADMIN` to hold role 0;
ADMIN_ROLE can later move to a timelock without breaking them. `updateAuthority` belongs to the manager, not the router:
the router only has `setAuthority`, callable by the current authority alone, and `lock()` does not freeze it.

`CheckV3UtilsRouter.check` (the gate before `lock()`) also asserts the router's `weth()` / `nativeMode()` equal
`NATIVE_WETH` / `NATIVE_MODE` (which the deploy script now requires), operator and withdrawer execution delays are 0,
the router is not closed on the manager, and every admin selector (`setModule`, `setAdapter`, `setFarm`,
`setAutoSelector`, `setOrderValidator`, `setPriceGuard`, `setSwapRouter`, `setNativeConfig`, `setFeeTaker`,
`setMaxFeeX64`, `lock`, `pause`, `unpause`) maps to role 0.

The measured +9.2k gas on `executeAutomation` exceeds the §5.3 estimate of 5-7k (cold account access plus the manager's
SLOADs) and is accepted.

The planned §5.6 differential test of `canCallWithDelay` was dropped: the port is byte-identical to OZ below the pragma
(verified by diff), and the behavioural tests against the real manager (delayed path, unauthorized, rotation) cover it.
