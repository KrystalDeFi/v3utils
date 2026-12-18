// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.0;

import "forge-std/Script.sol";
import {IAccessControl} from "@openzeppelin/contracts/access/IAccessControl.sol";
import {V3UtilsRouter} from "../src/router/V3UtilsRouter.sol";
import {CoreMint} from "../src/router/modules/CoreMint.sol";
import {CoreModify} from "../src/router/modules/CoreModify.sol";
import {ICoreMint} from "../src/router/interfaces/ICoreMint.sol";
import {ICoreModify} from "../src/router/interfaces/ICoreModify.sol";
import {UniV3Adapter} from "../src/router/adapters/UniV3Adapter.sol";
import {AlgebraV1Adapter} from "../src/router/adapters/AlgebraV1Adapter.sol";
import {AerodromeAdapter} from "../src/router/adapters/AerodromeAdapter.sol";
import {RamsesV3Adapter, IRamsesVoter} from "../src/router/adapters/RamsesV3Adapter.sol";
import {AlgebraIntegralAdapter} from "../src/router/adapters/AlgebraIntegralAdapter.sol";
import {AeroGaugeFarm} from "../src/router/farms/AeroGaugeFarm.sol";
import {OrderValidator} from "../src/router/validator/OrderValidator.sol";
import {AutoAction} from "../src/router/RouterTypes.sol";
import {V3UtilsRouterConfig as Config} from "./V3UtilsRouterConfig.sol";

interface ISafe {
    function getThreshold() external view returns (uint256);
}

/// @notice Deploys V3UtilsRouter to any number of chains in one run, from `config/v3router.json`. Use the Makefile
/// targets (dryrun/deploy/check/verify-v3router), which set the build profile the router's address depends on.
///
/// Per chain: deploys the router, modules, order validator, adapters and Aero farm, initializes, registers, gives OPERATOR_ROLE to the
/// configured operators and DEFAULT_ADMIN_ROLE + ADMIN_ROLE to the Safe, then the deployer renounces both. The deployer
/// is admin only in between (registration needs ADMIN_ROLE) and holds no role at the end. Never calls `lock()`.
///
/// Once the Safe is admin, the deployer still deploys any missing code, and the registrations and role grants only the
/// Safe can make go to a Safe Transaction Builder batch, `broadcast/v3router-safe/<chainId>.json`.
///
/// Everything is CREATE2 through the canonical factory, so the same router code has one address on every chain (changed
/// code is a new router at a new address), and a rerun skips what is already there: after a run that stopped halfway, run
/// it again. forge simulates every chain before it sends anything, so a failed requirement on any chain means no
/// transaction on all of them.
contract V3UtilsRouterScript is Script {
    struct Deployment {
        V3UtilsRouter router;
        address coreMint;
        address coreModify;
        address orderValidator;
        address[] adapters; // parallel to the config's nfpms
        address farm; // zero when the chain has none
    }

    /// @dev Not "krystal.V3UtilsRouter": that salt's router, 0x50eF…A705 on Base, is an abandoned first deploy.
    bytes32 public constant SALT = keccak256("krystal.V3UtilsRouter.2");
    string internal constant ADDRESSES = "contracts.json";
    /// @dev The OrderValidator's cap on a protocol fee (0.1%), also the unsigned part of a rebalance's or an exit's
    /// performance-fee cap. The same on every chain, so the validator has one address.
    uint64 internal constant MAX_PLATFORM_FEE_X64 = 18446744073709551;

    /// @dev Router calls left to the Safe on the chain being deployed.
    bytes[] internal safeCalls;

    // ---------------------------------------------------------------- entry points

    /// @notice Deploys to `chainIds` as the configured deployer. forge sets msg.sender to the signing wallet, or to its
    /// default sender in a dry run without one.
    function run(uint256[] calldata chainIds) external {
        address deployer = Config.deployer(Config.load());
        require(msg.sender == deployer || msg.sender == DEFAULT_SENDER, "the signer is not the configured deployer");
        _requireUnique(chainIds);
        for (uint256 i = 0; i < chainIds.length; i++) {
            _fork(chainIds[i]);
            deploy(chainIds[i], deployer);
        }
    }

    /// @notice Read-only: reverts unless the live router matches the config on every chain.
    function check(uint256[] calldata chainIds) external {
        address deployer = Config.deployer(Config.load());
        for (uint256 i = 0; i < chainIds.length; i++) {
            _fork(chainIds[i]);
            checkChain(chainIds[i], deployer);
            console.log("OK", _config(chainIds[i]).name, address(predict(chainIds[i], deployer).router));
        }
    }

    /// @notice Writes the addresses of every chain's live deployment to `contracts.json`, after the same checks as
    /// `check`. Not part of `run`: forge executes that before it sends anything, so it would record a deployment that may
    /// never happen.
    function record(uint256[] calldata chainIds) external {
        address deployer = Config.deployer(Config.load());
        for (uint256 i = 0; i < chainIds.length; i++) {
            _fork(chainIds[i]);
            checkChain(chainIds[i], deployer);
            _record(chainIds[i], deployer);
        }
    }

    /// @notice Prints one `forge verify-contract` command per deployed contract and chain, and a `skip:` line for each
    /// one not deployed. The API key stays a shell variable.
    function verify(uint256[] calldata chainIds) external {
        address deployer = Config.deployer(Config.load());
        for (uint256 i = 0; i < chainIds.length; i++) {
            _fork(chainIds[i]);
            _printVerify(chainIds[i], deployer);
        }
    }

    // ---------------------------------------------------------------- one chain (the current fork)

    /// @notice Deploys on the current chain, or finishes a deployment that stopped halfway. After the hand-over, writes
    /// what only the Safe can change to a Safe batch instead.
    function deploy(uint256 chainId, address deployer) public returns (Deployment memory d) {
        Config.Chain memory c = _config(chainId);
        _preflight(c, chainId, deployer);
        d = predict(chainId, deployer);
        delete safeCalls;

        vm.startBroadcast(deployer);
        _create(_routerCode(deployer));
        _create(type(CoreMint).creationCode);
        _create(type(CoreModify).creationCode);
        _create(_validatorCode());
        for (uint256 i = 0; i < c.nfpms.length; i++) {
            _create(_adapterCode(c, c.nfpms[i].kind));
        }
        if (d.farm != address(0)) _create(_farmCode(c));

        // weth is non-zero once initialized
        if (d.router.weth() == address(0)) {
            d.router.initialize(deployer, c.operators[0], c.withdrawer, c.swapRouter, c.feeTaker, c.weth, c.nativeMode);
        }
        _registerFlows(d, deployer);
        _registerNfpms(c, d, deployer);
        _handOver(c, d.router, deployer);
        vm.stopBroadcast();

        if (safeCalls.length == 0) checkChain(chainId, deployer);
        else _writeSafeBatch(c, chainId, address(d.router));
        _log(c, d);
    }

    /// @notice Where `deployer`'s deployment is, or would be, on `chainId`.
    function predict(uint256 chainId, address deployer) public view returns (Deployment memory d) {
        Config.Chain memory c = _config(chainId);
        d.router = V3UtilsRouter(payable(_addressOf(_routerCode(deployer))));
        d.coreMint = _addressOf(type(CoreMint).creationCode);
        d.coreModify = _addressOf(type(CoreModify).creationCode);
        d.orderValidator = _addressOf(_validatorCode());
        d.adapters = new address[](c.nfpms.length);
        for (uint256 i = 0; i < c.nfpms.length; i++) {
            d.adapters[i] = _addressOf(_adapterCode(c, c.nfpms[i].kind));
        }
        if (c.aeroGaugeFactory != address(0)) d.farm = _addressOf(_farmCode(c));
    }

    /// @notice Reverts with the first difference between the live router and the config, on the current chain. Roles are
    /// not enumerable on-chain: this checks every address the deploy touches, not that no other address has a role.
    function checkChain(uint256 chainId, address deployer) public view {
        Config.Chain memory c = _config(chainId);
        Deployment memory d = predict(chainId, deployer);
        V3UtilsRouter r = d.router;
        require(address(r).code.length > 0, "router is not deployed");

        require(!r.hasRole(r.DEFAULT_ADMIN_ROLE(), deployer), "deployer still has DEFAULT_ADMIN_ROLE");
        require(!r.hasRole(r.ADMIN_ROLE(), deployer), "deployer still has ADMIN_ROLE");
        require(!r.hasRole(r.OPERATOR_ROLE(), deployer), "deployer has OPERATOR_ROLE");
        require(!r.hasRole(r.WITHDRAWER_ROLE(), deployer), "deployer has WITHDRAWER_ROLE");
        require(r.hasRole(r.DEFAULT_ADMIN_ROLE(), c.admin), "Safe lacks DEFAULT_ADMIN_ROLE");
        require(r.hasRole(r.ADMIN_ROLE(), c.admin), "Safe lacks ADMIN_ROLE");
        require(r.hasRole(r.WITHDRAWER_ROLE(), c.withdrawer), "withdrawer lacks WITHDRAWER_ROLE");
        for (uint256 i = 0; i < c.operators.length; i++) {
            require(r.hasRole(r.OPERATOR_ROLE(), c.operators[i]), "an operator lacks OPERATOR_ROLE");
        }

        require(r.swapRouter() == c.swapRouter, "swapRouter differs");
        require(r.feeTaker() == c.feeTaker, "feeTaker differs");
        require(r.weth() == c.weth, "weth differs");
        require(r.nativeMode() == c.nativeMode, "nativeMode differs");

        (bytes4[6] memory sels, address[6] memory modules) = _flows(d);
        for (uint256 i = 0; i < sels.length; i++) {
            require(modules[i].code.length > 0, "a module is not deployed");
            require(r.module(sels[i]) == modules[i], "a flow has the wrong module");
        }
        bytes4[4] memory auto_ = _autoSelectors();
        for (uint8 i = 0; i < auto_.length; i++) {
            require(r.autoSelector(i) == auto_[i], "an automation action has the wrong flow");
        }
        require(d.orderValidator.code.length > 0, "the order validator is not deployed");
        require(r.orderValidator() == d.orderValidator, "the order validator differs");
        for (uint256 i = 0; i < c.nfpms.length; i++) {
            address nfpm = c.nfpms[i].nfpm;
            require(d.adapters[i].code.length > 0, "an adapter is not deployed");
            require(r.adapter(nfpm) == d.adapters[i], "an NFPM has the wrong adapter");
            address farm = _farmOf(c, d, i);
            require(farm == address(0) || farm.code.length > 0, "the farm is not deployed");
            require(r.farm(nfpm) == farm, "an NFPM has the wrong farm");
        }
    }

    // ---------------------------------------------------------------- steps

    /// @dev Everything that can be wrong with the config or the chain, before the first transaction.
    function _preflight(Config.Chain memory c, uint256 chainId, address deployer) internal view {
        require(block.chainid == chainId, "connected to the wrong chain");
        require(CREATE2_FACTORY.code.length > 0, "no CREATE2 factory on this chain");
        require(deployer.balance > 0, "deployer has no native balance");

        // handing the admin roles to an address with nobody behind it cannot be undone
        require(c.admin.code.length > 0, "the Safe is not deployed on this chain");
        require(ISafe(c.admin).getThreshold() > 1, "the Safe needs more than one signature");
        require(c.admin != deployer && c.withdrawer != deployer, "deployer must not be given a role");
        require(c.withdrawer != address(0), "no withdrawer");
        require(c.operators.length > 0, "no operators");
        for (uint256 i = 0; i < c.operators.length; i++) {
            require(c.operators[i] != address(0), "operator is zero");
            require(c.operators[i] != deployer, "deployer must not be given a role");
        }

        require(c.feeTaker != address(0), "no fee taker");
        require(c.swapRouter.code.length > 0, "swap router has no code");
        require(c.weth.code.length > 0, "weth has no code");
        require(c.nfpms.length > 0, "no NFPMs");
        bool aero;
        for (uint256 i = 0; i < c.nfpms.length; i++) {
            require(c.nfpms[i].nfpm.code.length > 0, "an NFPM has no code");
            aero = aero || c.nfpms[i].kind == Config.Kind.Aerodrome;
        }
        if (c.ramsesVoter != address(0)) {
            require(c.ramsesVoter.code.length > 0, "Ramses voter has no code");
            require(
                IRamsesVoter(c.ramsesVoter).ram() != address(0) && IRamsesVoter(c.ramsesVoter).xRam() != address(0),
                "Ramses voter has no ram/xRam"
            );
        }
        if (c.aeroGaugeFactory != address(0)) {
            require(aero, "a gauge factory but no Aerodrome NFPM");
            require(c.aeroGaugeFactory.code.length > 0, "gauge factory has no code");
            require(c.aeroRewardToken.code.length > 0, "Aero reward token has no code");
        }
    }

    function _registerFlows(Deployment memory d, address deployer) internal {
        (bytes4[6] memory sels, address[6] memory modules) = _flows(d);
        for (uint256 i = 0; i < sels.length; i++) {
            if (d.router.module(sels[i]) == modules[i]) continue;
            _admin(d.router, deployer, abi.encodeCall(V3UtilsRouter.setModule, (sels[i], modules[i])));
        }
        bytes4[4] memory auto_ = _autoSelectors();
        for (uint8 i = 0; i < auto_.length; i++) {
            if (d.router.autoSelector(i) == auto_[i]) continue;
            _admin(d.router, deployer, abi.encodeCall(V3UtilsRouter.setAutoSelector, (i, auto_[i])));
        }
        if (d.router.orderValidator() != d.orderValidator) {
            _admin(d.router, deployer, abi.encodeCall(V3UtilsRouter.setOrderValidator, (d.orderValidator)));
        }
    }

    function _registerNfpms(Config.Chain memory c, Deployment memory d, address deployer) internal {
        for (uint256 i = 0; i < c.nfpms.length; i++) {
            address nfpm = c.nfpms[i].nfpm;
            if (d.router.adapter(nfpm) != d.adapters[i]) {
                _admin(d.router, deployer, abi.encodeCall(V3UtilsRouter.setAdapter, (nfpm, d.adapters[i])));
            }
            address farm = _farmOf(c, d, i);
            if (d.router.farm(nfpm) != farm) {
                _admin(d.router, deployer, abi.encodeCall(V3UtilsRouter.setFarm, (nfpm, farm)));
            }
        }
    }

    /// @dev The Safe gets both admin roles before the deployer gives up either.
    function _handOver(Config.Chain memory c, V3UtilsRouter r, address deployer) internal {
        for (uint256 i = 0; i < c.operators.length; i++) {
            _grant(r, r.OPERATOR_ROLE(), c.operators[i], deployer);
        }
        _grant(r, r.DEFAULT_ADMIN_ROLE(), c.admin, deployer);
        _grant(r, r.ADMIN_ROLE(), c.admin, deployer);
        if (r.hasRole(r.ADMIN_ROLE(), deployer)) r.renounceRole(r.ADMIN_ROLE(), deployer);
        if (r.hasRole(r.DEFAULT_ADMIN_ROLE(), deployer)) r.renounceRole(r.DEFAULT_ADMIN_ROLE(), deployer);
    }

    function _grant(V3UtilsRouter r, bytes32 role, address account, address deployer) internal {
        if (r.hasRole(role, account)) return;
        if (r.hasRole(r.DEFAULT_ADMIN_ROLE(), deployer)) r.grantRole(role, account);
        else safeCalls.push(abi.encodeCall(IAccessControl.grantRole, (role, account)));
    }

    /// @dev An ADMIN_ROLE call: made by the deployer before the hand-over, left to the Safe after it.
    function _admin(V3UtilsRouter r, address deployer, bytes memory data) internal {
        if (!r.hasRole(r.ADMIN_ROLE(), deployer)) {
            safeCalls.push(data);
            return;
        }
        (bool ok, bytes memory ret) = address(r).call(data);
        if (!ok) {
            assembly {
                revert(add(ret, 32), mload(ret))
            }
        }
    }

    // ---------------------------------------------------------------- tables

    function _flows(Deployment memory d) internal pure returns (bytes4[6] memory sels, address[6] memory modules) {
        sels = [
            ICoreMint.swapAndMint.selector,
            ICoreMint.swapAndIncrease.selector,
            ICoreModify.decreaseAndSwap.selector,
            ICoreModify.adjustRange.selector,
            ICoreModify.compound.selector,
            ICoreModify.harvest.selector
        ];
        modules = [d.coreMint, d.coreMint, d.coreModify, d.coreModify, d.coreModify, d.coreModify];
    }

    /// @dev Indexed by `AutoAction`.
    function _autoSelectors() internal pure returns (bytes4[4] memory s) {
        s[uint8(AutoAction.AUTO_ADJUST)] = ICoreModify.adjustRange.selector;
        s[uint8(AutoAction.AUTO_EXIT)] = ICoreModify.decreaseAndSwap.selector;
        s[uint8(AutoAction.AUTO_COMPOUND)] = ICoreModify.compound.selector;
        s[uint8(AutoAction.AUTO_HARVEST)] = ICoreModify.harvest.selector;
    }

    function _farmOf(Config.Chain memory c, Deployment memory d, uint256 i) internal pure returns (address) {
        return c.nfpms[i].kind == Config.Kind.Aerodrome ? d.farm : address(0);
    }

    function _routerCode(address deployer) internal pure returns (bytes memory) {
        return abi.encodePacked(type(V3UtilsRouter).creationCode, abi.encode(deployer));
    }

    function _validatorCode() internal pure returns (bytes memory) {
        return abi.encodePacked(type(OrderValidator).creationCode, abi.encode(MAX_PLATFORM_FEE_X64));
    }

    function _farmCode(Config.Chain memory c) internal pure returns (bytes memory) {
        return abi.encodePacked(type(AeroGaugeFarm).creationCode, _farmArgs(c));
    }

    function _farmArgs(Config.Chain memory c) internal pure returns (bytes memory) {
        return abi.encode(c.aeroGaugeFactory, c.aeroRewardToken, c.aeroCompound);
    }

    function _adapterCode(Config.Chain memory c, Config.Kind kind) internal pure returns (bytes memory) {
        if (kind == Config.Kind.Uni) return type(UniV3Adapter).creationCode;
        if (kind == Config.Kind.AlgebraV1) return type(AlgebraV1Adapter).creationCode;
        if (kind == Config.Kind.Aerodrome) return type(AerodromeAdapter).creationCode;
        if (kind == Config.Kind.Ramses) {
            return abi.encodePacked(type(RamsesV3Adapter).creationCode, abi.encode(c.ramsesVoter));
        }
        return type(AlgebraIntegralAdapter).creationCode;
    }

    function _adapterName(Config.Kind kind) internal pure returns (string memory) {
        if (kind == Config.Kind.Uni) return "UniV3Adapter";
        if (kind == Config.Kind.AlgebraV1) return "AlgebraV1Adapter";
        if (kind == Config.Kind.Aerodrome) return "AerodromeAdapter";
        if (kind == Config.Kind.Ramses) return "RamsesV3Adapter";
        return "AlgebraIntegralAdapter";
    }

    // ---------------------------------------------------------------- helpers

    /// @dev Overridden by tests.
    function _config(uint256 chainId) internal view virtual returns (Config.Chain memory) {
        return Config.chain(Config.load(), chainId);
    }

    /// @dev Overridden by tests, so they never overwrite a batch waiting for the Safe.
    function _safeBatchDir() internal view virtual returns (string memory) {
        return "broadcast/v3router-safe/";
    }

    /// @dev The RPC is keyed by chain id, and the node must agree.
    function _fork(uint256 chainId) internal {
        vm.createSelectFork(vm.envString(string.concat("RPC_", vm.toString(chainId))));
        require(block.chainid == chainId, string.concat("RPC_", vm.toString(chainId), " is another chain's node"));
    }

    function _requireUnique(uint256[] calldata ids) internal pure {
        require(ids.length > 0, "no chain ids");
        for (uint256 i = 0; i < ids.length; i++) {
            for (uint256 j = i + 1; j < ids.length; j++) {
                require(ids[i] != ids[j], "a chain id is listed twice");
            }
        }
    }

    function _addressOf(bytes memory initCode) internal pure returns (address) {
        return address(
            uint160(uint256(keccak256(abi.encodePacked(bytes1(0xff), CREATE2_FACTORY, SALT, keccak256(initCode)))))
        );
    }

    /// @dev No-op when the contract is already there: the address commits to the exact creation code.
    function _create(bytes memory initCode) internal {
        address target = _addressOf(initCode);
        if (target.code.length > 0) return;
        (bool ok,) = CREATE2_FACTORY.call(abi.encodePacked(SALT, initCode));
        require(ok && target.code.length > 0, "CREATE2 deployment failed");
    }

    // ---------------------------------------------------------------- output

    function _log(Config.Chain memory c, Deployment memory d) internal view {
        console.log("==", c.name, block.chainid);
        console.log("V3UtilsRouter", address(d.router));
        console.log("CoreMint", d.coreMint);
        console.log("CoreModify", d.coreModify);
        console.log("OrderValidator", d.orderValidator);
        for (uint256 i = 0; i < c.nfpms.length; i++) {
            if (_seenKind(c, i)) continue;
            console.log(_adapterName(c.nfpms[i].kind), d.adapters[i]);
        }
        if (d.farm != address(0)) console.log("AeroGaugeFarm", d.farm);
        console.log("admin, withdrawer", c.admin, c.withdrawer);
        for (uint256 i = 0; i < c.operators.length; i++) {
            console.log("operator", c.operators[i]);
        }
    }

    function _record(uint256 chainId, address deployer) internal {
        Config.Chain memory c = _config(chainId);
        Deployment memory d = predict(chainId, deployer);
        _writeAddress(chainId, "V3UtilsRouter", address(d.router));
        _writeAddress(chainId, "CoreMint", d.coreMint);
        _writeAddress(chainId, "CoreModify", d.coreModify);
        _writeAddress(chainId, "OrderValidator", d.orderValidator);
        for (uint256 i = 0; i < c.nfpms.length; i++) {
            if (_seenKind(c, i)) continue;
            _writeAddress(chainId, _adapterName(c.nfpms[i].kind), d.adapters[i]);
        }
        if (d.farm != address(0)) _writeAddress(chainId, "AeroGaugeFarm", d.farm);
        // writeJson drops the newline at the end of the file
        vm.writeFile(ADDRESSES, string.concat(vm.readFile(ADDRESSES), "\n"));
    }

    /// @dev Keys are camelCase and addresses lowercase, like the rest of the file. Other entries are left as they are.
    function _writeAddress(uint256 chainId, string memory name, address at) internal {
        bytes(name)[0] |= 0x20;
        vm.writeJson(vm.toLowercase(vm.toString(at)), ADDRESSES, string.concat(".", vm.toString(chainId), ".", name));
        console.log(name, at);
    }

    /// @dev The Safe app's Transaction Builder loads this file; the calls run in order, in one transaction.
    function _writeSafeBatch(Config.Chain memory c, uint256 chainId, address router) internal {
        string memory txs;
        for (uint256 i = 0; i < safeCalls.length; i++) {
            txs = string.concat(
                txs,
                i == 0 ? "" : ",",
                '{"to":"',
                vm.toString(router),
                '","value":"0","data":"',
                vm.toString(safeCalls[i]),
                '","contractMethod":null,"contractInputsValues":null}'
            );
        }
        string memory id = vm.toString(chainId);
        string memory dir = _safeBatchDir();
        string memory path = string.concat(dir, id, ".json");
        vm.createDir(dir, true);
        vm.writeFile(
            path,
            string.concat(
                '{"version":"1.0","chainId":"',
                id,
                '","createdAt":0,"meta":{"name":"V3UtilsRouter ',
                c.name,
                '","description":"","txBuilderVersion":"1.18.0","createdFromSafeAddress":"',
                vm.toString(c.admin),
                '"},"transactions":[',
                txs,
                "]}\n"
            )
        );
        console.log("== the Safe must execute", safeCalls.length, "calls on", c.name);
        console.log(
            string.concat("   Safe app > Transaction Builder > load ", path, ", then make record-v3router CHAINS=", id)
        );
    }

    function _printVerify(uint256 chainId, address deployer) internal view {
        Config.Chain memory c = _config(chainId);
        Deployment memory d = predict(chainId, deployer);
        string memory flags = _verifierFlags(c, chainId);
        _printVerify(address(d.router), "src/router/V3UtilsRouter.sol:V3UtilsRouter", abi.encode(deployer), flags);
        _printVerify(d.coreMint, "src/router/modules/CoreMint.sol:CoreMint", "", flags);
        _printVerify(d.coreModify, "src/router/modules/CoreModify.sol:CoreModify", "", flags);
        _printVerify(
            d.orderValidator,
            "src/router/validator/OrderValidator.sol:OrderValidator",
            abi.encode(MAX_PLATFORM_FEE_X64),
            flags
        );
        for (uint256 i = 0; i < c.nfpms.length; i++) {
            if (_seenKind(c, i)) continue;
            string memory name = _adapterName(c.nfpms[i].kind);
            bytes memory args = c.nfpms[i].kind == Config.Kind.Ramses ? abi.encode(c.ramsesVoter) : bytes("");
            _printVerify(d.adapters[i], string.concat("src/router/adapters/", name, ".sol:", name), args, flags);
        }
        if (d.farm != address(0)) {
            _printVerify(d.farm, "src/router/farms/AeroGaugeFarm.sol:AeroGaugeFarm", _farmArgs(c), flags);
        }
    }

    function _printVerify(address at, string memory id, bytes memory args, string memory flags) internal view {
        if (at.code.length == 0) {
            console.log(
                string.concat(
                    "skip: ", id, " is not deployed at ", vm.toString(at), " on chain ", vm.toString(block.chainid)
                )
            );
            return;
        }
        string memory cmd = string.concat("forge verify-contract ", vm.toString(at), " ", id);
        if (args.length > 0) cmd = string.concat(cmd, " --constructor-args ", vm.toString(args));
        console.log(string.concat(cmd, flags));
    }

    function _seenKind(Config.Chain memory c, uint256 i) internal pure returns (bool) {
        for (uint256 j = 0; j < i; j++) {
            if (c.nfpms[j].kind == c.nfpms[i].kind) return true;
        }
        return false;
    }

    /// @dev Always passes the URL and the key: forge would otherwise read VERIFIER_URL and VERIFIER_API_KEY from .env,
    /// which belong to a single chain, and VERIFIER_API_KEY wins over --etherscan-api-key. Blockscout gets an empty key.
    /// The key is left for the shell to expand, so it never shows up in forge's output.
    function _verifierFlags(Config.Chain memory c, uint256 chainId) internal pure returns (string memory f) {
        string memory id = vm.toString(chainId);
        string memory url = c.verifierUrl;
        if (bytes(url).length == 0 && keccak256(bytes(c.verifier)) == keccak256("etherscan")) {
            url = string.concat("https://api.etherscan.io/v2/api?chainid=", id);
        }
        f = string.concat(" --chain ", id, " --watch --verifier ", c.verifier);
        if (bytes(url).length > 0) f = string.concat(f, ' --verifier-url "', url, '"');
        if (keccak256(bytes(c.verifier)) == keccak256("blockscout")) return string.concat(f, ' --verifier-api-key ""');
        f = string.concat(f, ' --verifier-api-key "${VERIFIER_API_KEY_', id, ':-$ETHERSCAN_API_KEY}"');
    }

    // To ignore from test coverage
    function test() external {}
}
