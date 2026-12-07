# V3UtilsRouter AccessManager Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Move every privileged check of `V3UtilsRouter` to a shared per-chain OpenZeppelin 5.3 `AccessManager`, so operator keys rotate with one Safe tx per chain.

**Architecture:** v4utils gets an isolated foundry profile that builds the unmodified OZ 5.3 `AccessManager` for `paris` and a CREATE2 deploy script (same address on every chain). v3utils stays on solc 0.8.15/OZ 4.9.6: it gets a 0.8.15 port of OZ's `AccessManaged` client, the manager's creation code as a committed fixture, and a router whose `onlyRole` checks become `restricted`. The router deploy script stops registering anything itself and instead writes one Safe Transaction Builder batch (role mapping + grants + registry) per chain.

**Tech Stack:** Foundry, Solidity 0.8.15 (v3utils) / 0.8.26 (v4utils), OpenZeppelin 4.9.6 (v3utils) / 5.3.0 (v4utils).

**Spec:** `docs/superpowers/specs/2026-12-03-router-access-manager-design.md` (v3utils, branch `feat/router-access-manager`). Read it before any task.

## Global Constraints

- v3utils: do not change `solc = "0.8.15"`, OZ 4.9.6, `remappings.txt`, or any file under `src/` outside `src/router/` (pinned CREATE2 libraries must not move).
- Manager = OZ 5.3.0 `AccessManager`, unmodified, `initialAdmin` = Safe `0x9A99252A76f7B40Cbf2002a8dB2977C85fA306DF` on real chains.
- Manager build: solc 0.8.26, `evm_version = "paris"`, `optimizer_runs = 200`, `via_ir = false`, `bytecode_hash = "none"`; v4utils' default profile untouched.
- Manager deployed via CREATE2 factory `0x4e59b44847b379578588920cA78FbF26c0B4956C`, salt `keccak256("krystal.access-manager.v1")`.
- Role ids: `0` ADMIN_ROLE (OZ built-in), `1` `V3_ROUTER_OPERATOR`, `2` `WITHDRAWER`. All grant/execution delays 0 at launch.
- Mapped router selectors: `executeAutomation` → 1; `withdrawERC20`, `withdrawERC721`, `withdrawNative` → 2. Everything else privileged stays unmapped (falls to role 0). Unrestricted: `execute`, `cancelOrder`, `initialize`, `onERC721Received`, `receive`, `invalidateNonces`, views.
- Router runtime size must stay ≤ 24,576 B (`test/router/Selectors.t.sol::test_sizes`).
- `lock()` is never in the generated Safe batch.
- Fork tests: `FOUNDRY_EVM_VERSION=cancun forge test --match-path 'test/router/**'` (see memory: staked-router fork suites need cancun).

## Review Focus

1. A router initialized but whose Safe batch has not run yet: the operator must be refused (`executeAutomation` unmapped ⇒ admin-only) — test in Task 3 (`test_access_beforeBatch_operatorRefused`).
2. `initialize` with an authority that has no code (EOA or zero) must revert, never leave a router whose every privileged call silently succeeds or is permanently dead — Task 3 (`test_initialize_authorityMustHaveCode`).
3. Manager `setTargetClosed(router, true)` must freeze every restricted function while user `execute` keeps working — Task 3 (`test_access_targetClosed_freezesPrivilegedOnly`).
4. An operator role with an execution delay must still be runnable via schedule → execute, not bricked by the `nonReentrant`/`whenNotPaused` modifiers after `restricted` — Task 3 (`test_access_delayedOperator_scheduleThenExecute`).
5. Running the deploy script for a second router on a chain where roles are already granted must produce a batch that maps the new router without re-granting (no delay reset) — Task 4 (`test_deploy_secondRouter_batchSkipsExistingGrants`).

---

### Task 1: v4utils — isolated AccessManager build profile, CREATE2 deploy script, fixture export

Repo: v4utils. Worktree: `git -C ~/projects/v4utils fetch origin && git -C ~/projects/v4utils worktree add ~/workspace/krystal/.claude/worktrees/v4utils-access-manager -b feat/access-manager origin/master`.

**Files:**
- Modify: `foundry.toml` (append a new profile only)
- Create: `access/AccessManagerDeploy.s.sol`
- Create: `access/AccessManagerDeploy.t.sol`
- Modify: `.gitignore` (add `out-accessmanager/`, `cache-accessmanager/`)

**Interfaces:**
- Produces: contract `AccessManagerDeployScript` with `bytes32 public constant SALT = keccak256("krystal.access-manager.v1")`, `function predict(address admin) public view returns (address)` and `function run() external returns (address manager)` (env `ADMIN`; idempotent — returns the existing address without broadcasting a create if code is already there; requires `IAccessManager(manager).hasRole(0, ADMIN)` afterwards).
- Produces: the hex creation code (no constructor args) at `out-accessmanager/AccessManager.sol/AccessManager.json` `.bytecode.object` — Task 2 copies it.
- Produces: the predicted address for `admin = 0x9A99252A76f7B40Cbf2002a8dB2977C85fA306DF` — record it in the script NatSpec as `EXPECTED_MANAGER`; Task 2 pins the same constant.

- [ ] **Step 1: Add the profile**

```toml
[profile.accessmanager]
src = "access"
test = "access"
script = "access"
out = "out-accessmanager"
cache_path = "cache-accessmanager"
libs = ["lib"]
solc_version = "0.8.26"
evm_version = "paris"
optimizer = true
optimizer_runs = 200
via_ir = false
bytecode_hash = "none"
```
If OZ 5.3 `AccessManager` does not compile for `paris`, stop and report (do not silently switch EVM version; the spec's same-bytecode-everywhere guarantee depends on it).

- [ ] **Step 2: Write the failing test** `access/AccessManagerDeploy.t.sol`:
  - `test_predict_matchesCreate2`: `predict(admin) == vm.computeCreate2Address(SALT, keccak256(abi.encodePacked(type(AccessManager).creationCode, abi.encode(admin))), CREATE2_FACTORY)`.
  - `test_run_deploysOnce_adminSet`: with `ADMIN` env set, `run()` returns `predict(admin)`, code length > 0, `hasRole(0, admin)` is `(true, 0)`; a second `run()` returns the same address and does not revert.
  - `test_expectedManager_pinned`: `predict(0x9A99252A76f7B40Cbf2002a8dB2977C85fA306DF) == EXPECTED_MANAGER`.
  - `test_noPush0`: the runtime code of the deployed manager contains no `0x5f` opcode at an instruction boundary (walk the bytecode skipping PUSH data).

- [ ] **Step 3: Run and see it fail** — `FOUNDRY_PROFILE=accessmanager forge test` → fails to compile (script missing).

- [ ] **Step 4: Implement `access/AccessManagerDeploy.s.sol`** — `new AccessManager{salt: SALT}(admin)` inside `vm.startBroadcast()` only when `predict(admin).code.length == 0`. Fill `EXPECTED_MANAGER` from the test's output.

- [ ] **Step 5: Run** — `FOUNDRY_PROFILE=accessmanager forge test` → all pass; `forge build` (default profile) still succeeds and `git diff --stat` shows no change to existing sources.

- [ ] **Step 6: Commit** — `feat(access): isolated AccessManager build + CREATE2 deploy script`. Open a PR against `master` (`gh pr create --repo KYRDTeam/v4utils`), body = what/why, the predicted address, and the deploy command `FOUNDRY_PROFILE=accessmanager forge script access/AccessManagerDeploy.s.sol --rpc-url $RPC_URL --broadcast`.

---

### Task 2: v3utils — AccessManaged port, manager fixture, role constants, test helper

Repo: v3utils, worktree `~/workspace/krystal/.claude/worktrees/v3utils-access-manager` (branch `feat/router-access-manager`).

**Files:**
- Create: `src/router/access/IAuthority.sol`, `IAccessManaged.sol`, `IAccessManager.sol`, `AuthorityUtils.sol` — copied from `~/projects/v4utils/lib/openzeppelin-contracts/contracts/access/manager/` (OZ 5.3.0), only the pragma changed to `^0.8.0` and a header line `// Ported from OpenZeppelin Contracts v5.3.0 (unchanged except pragma)`.
- Create: `src/router/access/AccessManaged.sol` — port of OZ 5.3 `AccessManaged`, storage moved to ERC-7201.
- Create: `src/router/access/RouterAccess.sol` — `library RouterAccess` constants.
- Create: `test/router/fixtures/AccessManager.creationCode.hex` — the creation code from Task 1 (one line, `0x…`).
- Create: `test/router/helpers/ManagerSetup.sol`
- Test: `test/router/access/AccessManaged.t.sol`, `test/router/mocks/MockManaged.sol`

**Interfaces:**
- Consumes: Task 1 creation code and `EXPECTED_MANAGER`.
- Produces:
  - `abstract contract AccessManaged is IAccessManaged` (no constructor): `modifier restricted()`, `function authority() public view returns (address)`, `function setAuthority(address newAuthority) public`, `function isConsumingScheduledOp() public view returns (bytes4)`, `function _setAuthority(address newAuthority) internal` (emits `AuthorityUpdated`), `function _checkCanCall(address caller, bytes calldata data) internal`. Errors/events exactly as OZ's `IAccessManaged` (`AccessManagedUnauthorized(address)`, `AccessManagedRequiredDelay(address,uint32)`, `AccessManagedInvalidAuthority(address)`, `AuthorityUpdated(address)`).
  - Storage: `struct AccessManagedStorage { address authority; bool consumingSchedule; }` at `keccak256(abi.encode(uint256(keccak256("krystal.v3utils.router.access")) - 1)) & ~bytes32(uint256(0xff))`, `@custom:storage-location erc7201:krystal.v3utils.router.access`.
  - `library RouterAccess`: `uint64 constant ADMIN_ROLE = 0; uint64 constant V3_ROUTER_OPERATOR = 1; uint64 constant WITHDRAWER = 2; string constant V3_ROUTER_OPERATOR_LABEL = "V3_ROUTER_OPERATOR"; string constant WITHDRAWER_LABEL = "WITHDRAWER"; bytes32 constant MANAGER_SALT = keccak256("krystal.access-manager.v1"); address constant CREATE2_FACTORY = 0x4e59b44847b379578588920cA78FbF26c0B4956C; address constant SAFE = 0x9A99252A76f7B40Cbf2002a8dB2977C85fA306DF; address constant EXPECTED_MANAGER = <Task 1 value>; function managerAddress(bytes memory creationCode, address admin) internal pure returns (address)`.
  - `library ManagerSetup` (test helper, uses the forge `Vm` at the cheatcode address): `creationCode() returns (bytes memory)` (reads the fixture), `deploy(address admin) returns (IAccessManager)` (plain CREATE), `deployCreate2(address admin) returns (IAccessManager)` (through `CREATE2_FACTORY`, returns `managerAddress(...)`; no-op if code exists), `wireRouter(IAccessManager m, address admin, address router, address operator, address withdrawer)` (pranks `admin`: maps the selectors from Global Constraints, grants roles 1 and 2 with delay 0).

- [ ] **Step 1: Copy fixture, write failing tests** `test/router/access/AccessManaged.t.sol` against `MockManaged` (a tiny `AccessManaged` with `initAuthority(address)`, `restrictedPing()` and `restrictedPingWithArg(uint256)` that increment a counter, deployed with a real manager from `ManagerSetup.deploy`):
  - `test_fixture_matchesExpectedManager`: `RouterAccess.managerAddress(ManagerSetup.creationCode(), RouterAccess.SAFE) == RouterAccess.EXPECTED_MANAGER`.
  - `test_storageSlot_matchesErc7201`: the slot constant equals the formula; after `initAuthority(m)`, `vm.load(mock, SLOT) == bytes32(uint256(uint160(m)))`.
  - `test_noAuthority_reverts`: before `initAuthority`, `restrictedPing` reverts `AccessManagedUnauthorized(caller)`.
  - `test_unmapped_onlyAdmin`: admin succeeds; a random caller reverts `AccessManagedUnauthorized(caller)`.
  - `test_mapped_roleMemberImmediate`: map `restrictedPing` to role 1, grant `op` delay 0 → `op` succeeds; after `revokeRole(1, op)` → reverts.
  - `test_managerExecute_path`: admin calls `m.execute(mock, abi.encodeCall(restrictedPing, ()))` → succeeds (manager-as-caller branch).
  - `test_delayed_requiresSchedule`: map `restrictedPingWithArg` to role 1, grant `op` with execution delay 1 hour → `op` calling it directly reverts `IAccessManager.AccessManagerNotScheduled` (the client takes the `consumeScheduledOp` path); `op` calls `m.schedule(mock, data, 0)`, `vm.warp(block.timestamp + 1 hours)`, `op` calls `mock.restrictedPingWithArg(7)` directly → succeeds (counter incremented), and `isConsumingScheduledOp()` is `bytes4(0)` afterwards.
  - `test_setAuthority_onlyCurrent_mustHaveCode`: random caller → `AccessManagedUnauthorized`; via `m.updateAuthority(mock, newManager)` → `authority() == newManager`, event `AuthorityUpdated`; updating to an EOA reverts `AccessManagedInvalidAuthority`.

- [ ] **Step 2: Run** — `forge test --match-path test/router/access/AccessManaged.t.sol` → compile failure.

- [ ] **Step 3: Implement** the interface copies, `AccessManaged.sol` (OZ logic verbatim; `_msgSender()`/`_msgData()` become `msg.sender`/`msg.data`; `setAuthority` checks `newAuthority.code.length == 0 → AccessManagedInvalidAuthority`), `RouterAccess.sol`, `ManagerSetup.sol`.

- [ ] **Step 4: Run** — same command → PASS; `forge build` clean; `git diff --stat -- src/ ':!src/router'` empty.

- [ ] **Step 5: Commit** — `feat(router): port OZ AccessManaged client + AccessManager fixture`.

---

### Task 3: Router on the manager

**Files:**
- Modify: `src/router/V3UtilsRouter.sol` (inheritance, `initialize`, every `onlyRole`, role constants, NatSpec `Roles:`/`@custom:security` lines)
- Modify: `src/router/IRouterErrors.sol` only if an error becomes unused (`ZeroAddress` stays — feeTaker)
- Modify: `test/router/RouterTestBase.sol`, `test/router/Router.t.sol`, `test/router/CoreBase.t.sol`, `test/router/adapters/UniV3Adapter.t.sol`, `test/router/flows/UniV3FlowBase.sol`, `test/router/flows/CoreMint.t.sol`, `test/router/flows/CoreModifySlippage.t.sol`, `test/router/price/PriceEnforcement.t.sol`, `test/router/Selectors.t.sol`
- Test: new tests in `test/router/Router.t.sol` (section `// ---- access`)

**Interfaces:**
- Consumes: Task 2 `AccessManaged`, `RouterAccess`, `ManagerSetup`.
- Produces: `contract V3UtilsRouter is AccessManaged, Pausable, ReentrancyGuard, IERC721Receiver, OrderAuth` and
  `function initialize(address authority_, address swapRouter_, address feeTaker_, address weth_, uint8 nativeMode_) external` — same `NotInitializer`/`AlreadyInitialized`/`ZeroAddress`(feeTaker)/native/swap-router checks as today; `authority_.code.length == 0` → `AccessManagedInvalidAuthority(authority_)`; calls `_setAuthority`. The router no longer exposes `ADMIN_ROLE`, `OPERATOR_ROLE`, `WITHDRAWER_ROLE`, `DEFAULT_ADMIN_ROLE`, `hasRole`, `getRoleAdmin`, `grantRole`, `revokeRole`, `renounceRole`, `supportsInterface`; it exposes `authority`, `setAuthority`, `isConsumingScheduledOp`.
- Test helper contract (`RouterTestBase`): `IAccessManager internal manager;` and `_deployRouter(weth_)` now deploys the manager with `routerAdmin` as admin, initializes with it, and calls `ManagerSetup.wireRouter(manager, routerAdmin, address(r), routerOperator, routerWithdrawer)`. Suites that pranked `routerAdmin` / `routerOperator` / `routerWithdrawer` keep working unchanged.

- [ ] **Step 1: Write the failing access tests** in `Router.t.sol` (`_missingRole(account, role)` is replaced by `_unauthorized(account)` = `abi.encodeWithSelector(IAccessManaged.AccessManagedUnauthorized.selector, account)`, and every existing use switches to it):
  - `test_initialize_authorityMustHaveCode`: zero → `AccessManagedInvalidAuthority(address(0))`; an EOA → same error with that address.
  - `test_access_beforeBatch_operatorRefused`: router initialized against a manager with no mapping/grants → `operator` calling `executeAutomation` reverts `_unauthorized(operator)`; `admin` (role 0) is not refused by access control (it gets past `restricted`; assert the revert, if any, is not `AccessManagedUnauthorized`).
  - `test_access_operatorRotation`: `grantRole(1, newOp, 0)` → both old and new run `executeAutomation` past access control; `revokeRole(1, oldOp)` → old reverts `_unauthorized(oldOp)`, new still passes.
  - `test_access_adminFunctions_unmappedAdminOnly`: for each of `setModule, setAdapter, setFarm, setAutoSelector, setOrderValidator, setPriceGuard, setSwapRouter, setNativeConfig, setFeeTaker, setMaxFeeX64, lock, pause, unpause`: operator and withdrawer revert `_unauthorized`; admin direct call and `manager.execute(router, data)` both succeed (use `pause`/`unpause` and `setFeeTaker` as the executed examples).
  - `test_access_targetClosed_freezesPrivilegedOnly`: `manager.setTargetClosed(router, true)` → admin `pause()` and operator `executeAutomation` revert `_unauthorized`; a user `execute` of `MockModule.ping` still succeeds.
  - `test_access_delayedOperator_scheduleThenExecute`: grant role 1 with 1 h execution delay → direct `executeAutomation` reverts `AccessManagerNotScheduled`; `manager.schedule(router, data, 0)` by the operator, warp 1 h, operator sends the same calldata → passes access control (assert it reaches the order checks: same revert the immediate-operator path gives for that order, not an access error).
  - `test_setAuthority_onlyManager`: admin EOA calling `router.setAuthority` reverts `_unauthorized(admin)`; `manager.updateAuthority(router, m2)` moves it.
  - Update `test_initialize_onlyDeployerOnce_andDefaults`, `test_withdraw_onlyWithdrawer`, `test_registries_requireCode_andAdminRole`, `test_autoSelector_adminOnly_unset_frozenByLock` and the others using roles to the new `initialize` and `_unauthorized`; replace role-membership asserts with `manager.hasRole(...)` / `router.authority()` asserts.
  - `Selectors.t.sol`: drop the AccessControl/ERC165 selectors from the router list, add `authority()`, `setAuthority(address)`, `isConsumingScheduledOp()`; collision check must still pass.

- [ ] **Step 2: Run** — `FOUNDRY_EVM_VERSION=cancun forge test --match-path 'test/router/**'` → compile failures.

- [ ] **Step 3: Implement the router change** — swap the inheritance and modifiers (`restricted` takes `onlyRole`'s position, so `executeAutomation` is `restricted nonReentrant whenNotPaused`), new `initialize`, remove role constants, rewrite the `Roles:` NatSpec to point at the manager and the `@custom:security` line to: the manager's `ADMIN_ROLE` has custody-level power until `lock()`; `lock()` does not freeze `authority`.

- [ ] **Step 4: Update the other test bases** listed in Files to the new `initialize` + `ManagerSetup` wiring.

- [ ] **Step 5: Run the whole router suite** — `FOUNDRY_EVM_VERSION=cancun forge test --match-path 'test/router/**'` → all pass; `test_sizes` passes and prints the router size (record it in the commit message). Then `forge test` (default, whole repo) → legacy suites unaffected.

- [ ] **Step 6: Commit** — `feat(router): delegate access control to the shared AccessManager`.

---

### Task 4: Deploy script, Safe batch, state check, docs

**Files:**
- Modify: `script/V3UtilsRouter.s.sol`
- Create: `script/CheckV3UtilsRouter.s.sol`
- Modify: `test/router/Deploy.t.sol`
- Modify: `foundry.toml` (default profile `fs_permissions` only — the fixtures read entry exists; add `{ access = "read-write", path = "./safe-batches" }`; fs_permissions is not solc input, so no CREATE2 address moves), `.gitignore` (`safe-batches/`), `Makefile` (router section comments + a `check-v3router` target), `sample.env` (router section)
- Modify: spec `docs/superpowers/specs/2026-12-03-router-access-manager-design.md` — add §8 "As built" (role table with on-chain labels, rotation runbook pointer, router size, gas delta on `executeAutomation` from the gas report).

**Interfaces:**
- Consumes: Task 2 `RouterAccess`, Task 3 `initialize(authority_, …)`.
- Produces:
  - `V3UtilsRouterScript.run()` — env: `PRIVATE_KEY, ADMIN` (manager admin = Safe; used to compute the manager address), `OPERATOR, WITHDRAWER, SWAP_ROUTER, FEE_TAKER, NATIVE_WETH, NATIVE_MODE, ADAPTERS, OBSERVATION_TARGET, AERO_*` as today. Before broadcasting: computes `manager = RouterAccess.managerAddress(fixture, ADMIN)`, requires code there and `hasRole(0, ADMIN)`. Broadcast: deploys router/modules/adapters/farm/validator/guard (unchanged), `initialize(manager, …)`. No setter calls, no grants/renounces. After the broadcast: builds `bytes[] calls` and writes the batch.
  - `function buildBatch(Deployment memory d, address manager, address operator, address withdrawer, address[] memory nfpms, address[] memory adapters, address[] memory farms) public view returns (bytes[] memory calls)` — order: `setTargetFunctionRole(router,[executeAutomation],1)`, `setTargetFunctionRole(router,[withdrawERC20,withdrawERC721,withdrawNative],2)`, `labelRole(1,…)`, `labelRole(2,…)`, `grantRole(1,operator,0)` only if `!hasRole(1,operator)`, `grantRole(2,withdrawer,0)` only if `!hasRole(2,withdrawer)`, then `execute(router, …)` for the 6 `setModule`, 4 `setAutoSelector`, `setOrderValidator`, `setPriceGuard`, each `setAdapter`, each `setFarm`. (The script records the per-NFPM adapter/farm it deployed so the batch can reference them.)
  - Batch file `safe-batches/v3router-<chainId>-<router>.json`, Safe Transaction Builder format: `{"version":"1.0","chainId":"<id>","createdAt":<ms>,"meta":{"name":"V3UtilsRouter <router> wiring","description":"…"},"transactions":[{"to":"<manager>","value":"0","data":"<multicall(calls)>","contractMethod":null,"contractInputsValues":null}]}`.
  - `CheckV3UtilsRouterScript.check(address router, address operator, address withdrawer, string adapters) public view` — reverts with a reason on the first mismatch: authority = expected manager; target function roles; operator/withdrawer membership; 6 modules have code and pair as in today's Deploy test; 4 auto selectors; validator/guard set; each NFPM's adapter has code; farm on aerodrome NFPMs when `AERO_GAUGE_FACTORY` set; `locked() == false`. `run()` reads `V3ROUTER` + the same env and calls `check`.

- [ ] **Step 1: Rewrite the failing tests** in `Deploy.t.sol`:
  - `test_deploy_base_registersEverything` (renamed `test_deploy_base_batchWiresEverything`): Base fork; `ManagerSetup.deployCreate2(dpAdmin)`; run the script; read the batch file, assert it has exactly one transaction to the manager; `vm.prank(dpAdmin)` + low-level call with its `data`; then `new CheckV3UtilsRouterScript().check(...)` passes, plus today's value asserts (fee caps, weth, native mode, validator/guard params, observation targets 40, not locked). Before executing the batch: `router.module(swapAndMint) == address(0)` and operator `executeAutomation` reverts `AccessManagedUnauthorized`.
  - `test_deploy_noManager_reverts`: no manager deployed → `run()` reverts with `"AccessManager not deployed"`.
  - `test_deploy_secondRouter_batchSkipsExistingGrants`: run, execute batch, run again → second batch has no `grantRole` call (decode `multicall` arg, check selectors) but has both `setTargetFunctionRole` calls for the new router; executing it makes `check` pass for router #2 and router #1 still passes.
  - `test_deploy_lockNeverInBatch`: no decoded call (including inside `execute`) has `lock`'s selector.
  - Keep `_assertUnknownChainNeedsObservationTarget` / `_assertBadConfigsRevert` working against the new script.

- [ ] **Step 2: Run** — `FOUNDRY_EVM_VERSION=cancun forge test --match-path test/router/Deploy.t.sol` → fail.

- [ ] **Step 3: Implement** the script changes, `CheckV3UtilsRouter.s.sol`, `foundry.toml` fs_permissions, `.gitignore`, `Makefile` (`check-v3router: FOUNDRY_EVM_VERSION=cancun forge script script/CheckV3UtilsRouter.s.sol:CheckV3UtilsRouterScript --rpc-url $(RPC_URL)`; update the router section comment to the new flow: deploy → sign the batch in Safe → `make check-v3router` → `lock()` by hand), `sample.env` (ADMIN is now the manager admin; add `V3ROUTER` for the check).

- [ ] **Step 4: Run** — the Deploy suite passes; then `FOUNDRY_EVM_VERSION=cancun forge test --match-path 'test/router/**'` and `forge test` pass. (No live dry run: no chain has a manager yet; the Base-fork Deploy test is the end-to-end check. Say so in the PR.)

- [ ] **Step 5: Write spec §8 "As built"** with the numbers from Step 4 and Task 3.

- [ ] **Step 6: Commit** — `feat(router): deploy script emits a Safe batch for the AccessManager wiring`. Push the branch and open a draft PR based on `feat/v3-router-enforcement` (`gh pr create --repo KrystalDeFi/v3utils --head feat/router-access-manager --base feat/v3-router-enforcement --draft`), linking the v4utils PR from Task 1.
