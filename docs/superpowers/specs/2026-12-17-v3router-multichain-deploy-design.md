# V3UtilsRouter multichain deployment

**Why.** The router has to reach every Aero chain quickly. The first script deployed one chain per run from about 14
hand-edited env vars, which is slow and easy to get wrong.

**Goals**
- One command for any list of chain ids.
- The same Safe (`0x9A99252A76f7B40Cbf2002a8dB2977C85fA306DF`) is admin on every chain.
- The deployer holds no role when the run ends.

**Not in scope:** the backend, `lock()` (a separate manual step for the Safe), V3Utils and V3Automation deploys, and
the AccessManager variant (#67).

## Approaches

| Approach | Trade-off |
|---|---|
| **One run over many chains, committed config, CREATE2 (picked)** | Needs a one-argument constructor change |
| Same, with plain CREATE | No contract change, but a different address per chain |
| The Safe does all registration | The deployer never holds a role, but each chain needs four signatures before it works |

## Design

- **Config:** `script/config/v3router.json` holds everything that is not a secret: the deployer, the `defaults`, and one
  entry per chain that overrides them. It starts with the seven Aero chains (1, 10, 4663, 5042, 8453, 42161, 99901) and
  the Aero NFPM only. `script/V3UtilsRouterConfig.sol` only reads it, and refuses unknown keys, missing values and wrong
  address checksums. RPC URLs (`RPC_<chainId>`) and API keys stay in `.env`.
- **Deployer:** fixed in the config, because it is part of the router's address. A deploy signed by another wallet is
  refused.
- **Roles** (the user's decision):

  | Role | Holder |
  |---|---|
  | DEFAULT_ADMIN, ADMIN | Safe |
  | OPERATOR | the two wallets that operate V3Automation today |
  | WITHDRAWER | Safe |
  | deployer | none; it is admin only between `initialize` and the hand-over |

- **One address everywhere:** CREATE2 through the canonical factory. The constructor takes the initializer, so the
  address commits to our deployer: somebody who replays the deployment on a new chain gets a router only we can
  initialize. With `tx.origin` they would have owned our address there.
- **Bytecode:** the `v3router` profile drops the metadata hash, so only a code change moves the router's address. The
  script does not pin the code: run from changed router code, it deploys a new router at a new address.
- **Preflight:** before anything is sent the script checks the chain id, the Safe's code and threshold, the deployer's
  balance, that no configured role goes to the deployer, and that every configured contract has code. forge simulates
  all chains first, so one failure stops all of them.
- **Reruns:** each step is skipped when already done, so a run that stopped halfway is finished by running it again.
  After the hand-over, a config change reverts with a message that the Safe has to make it.
- **Check:** `make check-v3router` compares the live router with the config and fails if the deployer has any role.
  AccessControl cannot list role holders, so it cannot prove that no unknown address has one.
- **Addresses:** the deploy ends with `make record-v3router`, which runs the same check on the live chain and then writes
  the addresses to `contracts.json`. It is a separate forge run because forge executes the deploy script before it sends
  anything. It can be run alone for a chain that is already deployed.

## Before the first deployment

- Any router code change moves the address. Deploy from a merged commit.
- The Safe on Elysium (99901) is still 3-of-8; it is 4-of-9 elsewhere.
- The fee taker is `0x8E2A9D954e7c88a00d3571EeaB3d5E733a309426` on every chain. Some V3Utils and V3Automation deployments
  still use `0x8C4f68B691BDc29deCe2c4e569a6Cff3f042676f`.
