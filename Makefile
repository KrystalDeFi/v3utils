ifneq (,$(wildcard ./.env))
    include .env
    export
endif

DEPLOY_CMD = forge script script/$(CONTRACT).s.sol:$(CONTRACT)Script --rpc-url $(RPC_URL) --broadcast
VERIFY_CMD = forge script script/Verify.s.sol:Verify$(CONTRACT)Script | awk 'END{print}' | bash

build: src/V3Utils.sol clean
	forge build
test: src/V3Utils.sol test/*
	forge test
.PHONY: clean v3utils v3automation structhash libs-check-v3utils libs-check-v3automation
clean:
	forge clean && rm -rf cache
v3utils:
	$(eval FOUNDRY_PROFILE=v3utilslinker)
	$(eval CONTRACT=V3Utils)
v3automation:
	$(eval FOUNDRY_PROFILE=linker)
	$(eval CONTRACT=V3Automation)
# Libraries are reached by DELEGATECALL, so a linked address that holds the wrong code runs the
# wrong logic silently - exactly what happened on Arc, where a stale CommonLib stayed pinned after
# its source changed. (A *missing* address is safe: solc guards library calls with an extcodesize
# check, so the call reverts.) foundry.toml's `libraries` is the only source of truth for what gets
# linked; check-libs.sh asserts each pinned address holds the bytecode we build, on the target chain.
# The profile is spelled out rather than read from $(FOUNDRY_PROFILE): that variable is set by an
# $(eval) in a sibling prerequisite's recipe, so its value here would depend on prerequisite order.
libs-check-v3utils:
	@script/check-libs.sh v3utilslinker

libs-check-v3automation:
	@script/check-libs.sh linker

structhash:
	$(eval CONTRACT=StructHash)
nfpm:
	$(eval CONTRACT=Nfpm)
commonlib:
	$(eval CONTRACT=CommonLib)
deploy-%: %
	$(DEPLOY_CMD)
deploy-v3utils: libs-check-v3utils
deploy-structhash:
deploy-nfpm:
deploy-commonlib:
deploy-v3automation: libs-check-v3automation

verify-%: %
	$(VERIFY_CMD)
verify-v3utils: libs-check-v3utils
verify-structhash:
verify-nfpm:
verify-commonlib:
verify-v3automation: libs-check-v3automation v3automation
	$(VERIFY_CMD)
init-v3utils:
init-v3automation:
init-%: %
	forge script script/Init.s.sol:$(CONTRACT)InitializeScript --rpc-url $(RPC_URL) --broadcast
grant-role-v3automation: v3automation
	forge script script/GrantRole.s.sol:V3AutomationGrantRoleScript --rpc-url $(RPC_URL) --broadcast 
grant-role-v3utils: v3utils
	forge script script/GrantRole.s.sol:$(CONTRACT)GrantRoleScript --rpc-url $(RPC_URL) --broadcast
deploy-everything:
	make deploy-nfpm
	make deploy-commonlib
	make deploy-structhash
	make deploy-v3utils
	make deploy-v3automation
	make verify-nfpm
	make verify-commonlib
	make verify-structhash
	make verify-v3utils
	make verify-v3automation
	make init-v3utils
	make init-v3automation
	make grant-role

# --- V3UtilsRouter (src/router) ---------------------------------------------------------------------
# One run deploys to every chain in CHAINS; what each chain gets is in script/config/v3router.json. Nothing is sent
# unless all of them simulate cleanly. The deployer holds no role at the end (the Safe is admin), and the router has the
# same address on every chain.
#   make dryrun-v3router CHAINS=8453,10               simulate (no transactions, no key)
#   make deploy-v3router CHAINS=8453,10 ACCOUNT=name  deploy with that keystore, which must be the config's deployer; asks
#                                                     for its password once. Safe to rerun: it finishes what is missing.
#                                                     Then records the addresses
#   make record-v3router CHAINS=8453,10               check the live routers, then write their addresses to contracts.json
#   make check-v3router  CHAINS=8453,10               compare the live routers with the config, roles included; run it
#                                                     before the Safe calls lock()
#   make verify-v3router CHAINS=8453,10               verify every deployed contract on its chain's explorer
# Once the Safe is admin, a deploy still deploys what code is missing but leaves registrations and role grants to the
# Safe: it writes broadcast/v3router-safe/<chainId>.json for the Safe app's Transaction Builder.
# The deploy passes --start-fresh because the script reads from the chain what is missing; forge would otherwise refuse to
# rerun after an interrupted broadcast.
# Needs RPC_<chainId> for each chain, and to verify ETHERSCAN_API_KEY or VERIFIER_API_KEY_<chainId> (see sample.env).
# FORGE_FLAGS passes anything else to the deploy, e.g. FORGE_FLAGS="--with-gas-price 20gwei".
.PHONY: dryrun-v3router deploy-v3router record-v3router check-v3router verify-v3router v3router-args
V3ROUTER_SCRIPT = FOUNDRY_PROFILE=v3router forge script script/V3UtilsRouter.s.sol:V3UtilsRouterScript
v3router-args:
	@test -n "$(CHAINS)" || { echo "set CHAINS, e.g. CHAINS=8453,10"; exit 1; }
dryrun-v3router: v3router-args
	$(V3ROUTER_SCRIPT) --sig 'run(uint256[])' '[$(CHAINS)]'
deploy-v3router: v3router-args
	@test -n "$(ACCOUNT)" || { echo "set ACCOUNT to the deployer's keystore name (cast wallet list)"; exit 1; }
	$(V3ROUTER_SCRIPT) --sig 'run(uint256[])' '[$(CHAINS)]' --account $(ACCOUNT) --broadcast --slow --start-fresh $(FORGE_FLAGS)
	@$(MAKE) record-v3router CHAINS=$(CHAINS) || { echo "deployed, but not recorded: run make record-v3router CHAINS=$(CHAINS)"; exit 1; }
record-v3router: v3router-args
	$(V3ROUTER_SCRIPT) --sig 'record(uint256[])' '[$(CHAINS)]'
check-v3router: v3router-args
	$(V3ROUTER_SCRIPT) --sig 'check(uint256[])' '[$(CHAINS)]'
verify-v3router: v3router-args
	@out=$$($(V3ROUTER_SCRIPT) --sig 'verify(uint256[])' '[$(CHAINS)]') || { echo "$$out"; exit 1; }; \
	printf '%s\n' "$$out" | sed -n 's/^ *\(skip: \)/\1/p'; \
	printf '%s\n' "$$out" | sed -n 's/^ *\(forge verify-contract\)/\1/p' | { rc=0; while IFS= read -r cmd; do \
		echo "$$cmd"; FOUNDRY_PROFILE=v3router sh -c "$$cmd" </dev/null || rc=1; \
	done; exit $$rc; }
