// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.0;

import "forge-std/Script.sol";
import {V3UtilsRouter} from "../src/router/V3UtilsRouter.sol";
import {CoreMint} from "../src/router/modules/CoreMint.sol";
import {CoreModify} from "../src/router/modules/CoreModify.sol";
import {ICoreMint} from "../src/router/interfaces/ICoreMint.sol";
import {ICoreModify} from "../src/router/interfaces/ICoreModify.sol";
import {UniV3Adapter} from "../src/router/adapters/UniV3Adapter.sol";
import {AlgebraV1Adapter} from "../src/router/adapters/AlgebraV1Adapter.sol";
import {AerodromeAdapter} from "../src/router/adapters/AerodromeAdapter.sol";
import {RamsesV3Adapter} from "../src/router/adapters/RamsesV3Adapter.sol";
import {AlgebraIntegralAdapter} from "../src/router/adapters/AlgebraIntegralAdapter.sol";
import {AeroGaugeFarm} from "../src/router/farms/AeroGaugeFarm.sol";
import {OrderValidator} from "../src/router/validator/OrderValidator.sol";
import {PriceGuard} from "../src/router/price/PriceGuard.sol";
import {AutoAction} from "../src/router/RouterTypes.sol";
import {IAccessManager} from "../src/router/access/IAccessManager.sol";
import {IAccessManagerMulticall} from "./IAccessManagerMulticall.sol";
import {RouterAccess} from "../src/router/access/RouterAccess.sol";
import {ManagerSetup} from "../test/router/helpers/ManagerSetup.sol";

/// @notice Deploys V3UtilsRouter, its two modules, the adapters the chain needs, the OrderValidator, the PriceGuard and
/// (with AERO_GAUGE_FACTORY) the Aero gauge farm, and initializes the router against the shared AccessManager. Plain
/// CREATE (the init args differ per chain); the deployer EOA is tx.origin, so it may call `initialize`. The deployer
/// needs no role anywhere: every privileged call (registries, role mapping, grants) is left to ADMIN, the manager's
/// admin (the Safe). After the broadcast the script writes `safe-batches/v3router-<chainId>-<router>.json`, a Safe
/// Transaction Builder batch (one `manager.multicall`) that ADMIN signs to wire the router; check it with
/// `CheckV3UtilsRouter` afterwards. It never calls `lock()`: lock by hand once the deployment is checked.
/// The manager is not deployed here: its address is CREATE2-derived from the fixture and its initial admin (the Safe,
/// `RouterAccess.SAFE`; it never changes with later admin handovers), and the script refuses to run until it has code
/// and ADMIN holds ADMIN_ROLE on it (so ADMIN may later be a timelock).
/// Env (see sample.env): PRIVATE_KEY, ADMIN (a holder of the manager's ADMIN_ROLE), OPERATOR, WITHDRAWER, SWAP_ROUTER, FEE_TAKER,
/// NATIVE_WETH, NATIVE_MODE (required: 0 WRAPPED, 1 ENSHRINED), ADAPTERS (`nfpm:kind,nfpm:kind`; kind is uni, algebrav1,
/// aerodrome, ramses or integral), OBSERVATION_TARGET (only on chains outside the built-in table: 1, 10, 56, 137,
/// 8453, 42161; 1..2000), and optionally AERO_GAUGE_FACTORY, AERO_REWARD_TOKEN, AERO_COMPOUND_ENABLED (set the first
/// two together; the farm is registered on every `aerodrome` NFPM; AERO_COMPOUND_ENABLED must be `true` or `false` when
/// set). MANAGER_INITIAL_ADMIN overrides the manager's initial admin (default: the Safe); it exists for fork tests.
contract V3UtilsRouterScript is Script {
    struct Deployment {
        V3UtilsRouter router;
        CoreMint coreMint;
        CoreModify coreModify;
        AeroGaugeFarm farm;
        OrderValidator orderValidator;
        PriceGuard priceGuard;
    }

    struct Aero {
        address gaugeFactory;
        address rewardToken;
        bool compoundEnabled;
    }

    uint256 internal constant KIND_AERODROME = 2;
    /// @dev Platform fee cap (0.1%) the validator adds to a signed gas-proportion cap; see the order-validation spec.
    uint64 internal constant MAX_PLATFORM_FEE_X64 = 18446744073709551;
    /// @dev Price guard: 200 ticks (about 2%) spot-vs-TWAP, 5% value slippage (Q64).
    int24 internal constant MAX_DEVIATION_TICKS = 200;
    uint64 internal constant MAX_SLIPPAGE_X64 = 922337203685477580;

    /// @dev Set by `run`, read back by tests.
    Deployment public deployed;
    /// @dev Resolved before the broadcast starts, so a bad config fails with nothing sent.
    uint16 internal observationTarget;
    /// @dev Per-NFPM adapter and farm (address(0) = none) the broadcast deployed, parallel to the ADAPTERS list; the batch
    /// registers them.
    address[] internal batchNfpms;
    address[] internal batchAdapters;
    address[] internal batchFarms;

    function run() external returns (Deployment memory d) {
        uint256 deployerPrivateKey = vm.envUint("PRIVATE_KEY");
        address swapRouter = _required("SWAP_ROUTER");
        require(swapRouter.code.length > 0, "SWAP_ROUTER has no code on this chain");
        address feeTaker = _required("FEE_TAKER");
        address weth = _required("NATIVE_WETH");
        uint8 nativeMode = _nativeMode();
        require(nativeMode <= 1, "NATIVE_MODE must be 0 (WRAPPED) or 1 (ENSHRINED)");
        // an ENSHRINED view with no code is skipped by the flows (they treat a codeless non-native token as absent)
        if (nativeMode == 1) require(weth.code.length > 0, "NATIVE_WETH has no code (ENSHRINED needs the token view)");

        Aero memory aero = Aero({
            gaugeFactory: _addrOr("AERO_GAUGE_FACTORY"),
            rewardToken: _addrOr("AERO_REWARD_TOKEN"),
            compoundEnabled: _boolOr("AERO_COMPOUND_ENABLED")
        });
        require(
            (aero.gaugeFactory == address(0)) == (aero.rewardToken == address(0)),
            "AERO_GAUGE_FACTORY and AERO_REWARD_TOKEN go together"
        );
        (address[] memory nfpms, string[] memory kinds) = _parseAdapters(_cfg("ADAPTERS"));

        observationTarget = _observationTarget();

        address operator = _required("OPERATOR");
        address withdrawer = _required("WITHDRAWER");
        address manager = _requireManager(_required("ADMIN"));

        vm.startBroadcast(deployerPrivateKey);

        d.router = new V3UtilsRouter();
        d.coreMint = new CoreMint();
        d.coreModify = new CoreModify();
        // Only the deployer (tx.origin) can initialize; everything else is wired by ADMIN through the batch below.
        d.router.initialize(manager, swapRouter, feeTaker, weth, nativeMode);
        d.orderValidator = new OrderValidator(MAX_PLATFORM_FEE_X64);
        d.priceGuard = new PriceGuard(MAX_DEVIATION_TICKS, MAX_SLIPPAGE_X64);
        _deployAdapters(d, nfpms, kinds, aero);
        deployed = d;

        vm.stopBroadcast();

        _writeBatch(
            address(d.router),
            manager,
            buildBatch(d, manager, operator, withdrawer, batchNfpms, batchAdapters, batchFarms)
        );

        console.log("V3UtilsRouter:", address(d.router));
        console.log("CoreMint:", address(d.coreMint));
        console.log("CoreModify:", address(d.coreModify));
        console.log("OrderValidator:", address(d.orderValidator));
        console.log("PriceGuard:", address(d.priceGuard));
        if (address(d.farm) != address(0)) console.log("AeroGaugeFarm:", address(d.farm));
        console.log("Wiring batch written: sign it with ADMIN, then run CheckV3UtilsRouter. Not locked: call lock() once checked.");
    }

    /// @dev The manager is deployed separately (CREATE2, same address on every chain, fixed by its initial admin); the
    /// batch needs `admin` to hold ADMIN_ROLE on it.
    function _requireManager(address admin) internal view returns (address manager) {
        address initialAdmin = _addrOr("MANAGER_INITIAL_ADMIN");
        if (initialAdmin == address(0)) initialAdmin = RouterAccess.SAFE;
        manager = RouterAccess.managerAddress(ManagerSetup.creationCode(), initialAdmin);
        require(manager.code.length > 0, "AccessManager not deployed");
        (bool adminIsAdmin,) = IAccessManager(manager).hasRole(RouterAccess.ADMIN_ROLE, admin);
        require(adminIsAdmin, "ADMIN is not the AccessManager admin");
    }

    /// @dev NATIVE_MODE is required: a forgotten value must not silently deploy a WRAPPED router.
    function _nativeMode() internal view returns (uint8) {
        string memory nm = _cfg("NATIVE_MODE");
        require(bytes(nm).length > 0, "NATIVE_MODE required");
        return uint8(vm.parseUint(nm));
    }

    /// @dev Empty means false; anything else must parse as a bool (a typo reverts instead of reading as false).
    function _boolOr(string memory key) internal view returns (bool) {
        string memory v = _cfg(key);
        return bytes(v).length == 0 ? false : vm.parseBool(v);
    }

    /// @dev One adapter per kind, shared by every NFPM of that kind; the farm goes on every `aerodrome` NFPM. Only
    /// deploys: the registrations are in the batch.
    function _deployAdapters(Deployment memory d, address[] memory nfpms, string[] memory kinds, Aero memory aero)
        internal
    {
        address[5] memory byKind;
        for (uint256 i = 0; i < nfpms.length; i++) {
            uint256 k = _kindIndex(kinds[i]);
            if (byKind[k] == address(0)) byKind[k] = _deployAdapter(k);
            address farm_;
            if (k == KIND_AERODROME && aero.gaugeFactory != address(0)) {
                if (address(d.farm) == address(0)) {
                    d.farm = new AeroGaugeFarm(aero.gaugeFactory, aero.rewardToken, aero.compoundEnabled);
                }
                farm_ = address(d.farm);
            }
            batchNfpms.push(nfpms[i]);
            batchAdapters.push(byKind[k]);
            batchFarms.push(farm_);
        }
        require(
            aero.gaugeFactory == address(0) || address(d.farm) != address(0),
            "AERO_GAUGE_FACTORY set but no aerodrome NFPM in ADAPTERS"
        );
    }

    /// @notice The calls `ADMIN` executes (as one `manager.multicall`) to wire `d.router`: role mapping and labels,
    /// the operator/withdrawer grants (skipped when already held), then every registry entry through
    /// `manager.execute(router, ...)`. Never contains `lock()`.
    function buildBatch(
        Deployment memory d,
        address manager,
        address operator,
        address withdrawer,
        address[] memory nfpms,
        address[] memory adapters,
        address[] memory farms
    ) public view returns (bytes[] memory calls) {
        // upper bound: 2 mappings + 2 labels + 2 grants + 6 modules + 4 selectors + 2 + one per adapter and farm
        Batch memory b = Batch(new bytes[](18 + nfpms.length * 2), 0);
        _roleCalls(b, IAccessManager(manager), address(d.router), operator, withdrawer);
        _registryCalls(b, IAccessManager(manager), d, nfpms, adapters, farms);
        calls = new bytes[](b.n);
        for (uint256 i = 0; i < b.n; i++) calls[i] = b.calls[i];
    }

    struct Batch {
        bytes[] calls;
        uint256 n;
    }

    function _push(Batch memory b, bytes memory c) private pure {
        b.calls[b.n++] = c;
    }

    function _roleCalls(Batch memory b, IAccessManager m, address router, address operator, address withdrawer)
        private
        view
    {
        bytes4[] memory opSel = new bytes4[](1);
        opSel[0] = V3UtilsRouter.executeAutomation.selector;
        _push(b, abi.encodeCall(m.setTargetFunctionRole, (router, opSel, RouterAccess.V3_ROUTER_OPERATOR)));
        bytes4[] memory wSel = new bytes4[](3);
        wSel[0] = V3UtilsRouter.withdrawERC20.selector;
        wSel[1] = V3UtilsRouter.withdrawERC721.selector;
        wSel[2] = V3UtilsRouter.withdrawNative.selector;
        _push(b, abi.encodeCall(m.setTargetFunctionRole, (router, wSel, RouterAccess.WITHDRAWER)));
        _push(b, abi.encodeCall(m.labelRole, (RouterAccess.V3_ROUTER_OPERATOR, RouterAccess.V3_ROUTER_OPERATOR_LABEL)));
        _push(b, abi.encodeCall(m.labelRole, (RouterAccess.WITHDRAWER, RouterAccess.WITHDRAWER_LABEL)));
        (bool opHas,) = m.hasRole(RouterAccess.V3_ROUTER_OPERATOR, operator);
        if (!opHas) _push(b, abi.encodeCall(m.grantRole, (RouterAccess.V3_ROUTER_OPERATOR, operator, 0)));
        (bool wHas,) = m.hasRole(RouterAccess.WITHDRAWER, withdrawer);
        if (!wHas) _push(b, abi.encodeCall(m.grantRole, (RouterAccess.WITHDRAWER, withdrawer, 0)));
    }

    function _registryCalls(
        Batch memory b,
        IAccessManager m,
        Deployment memory d,
        address[] memory nfpms,
        address[] memory adapters,
        address[] memory farms
    ) private pure {
        address router = address(d.router);
        address mint = address(d.coreMint);
        address modify = address(d.coreModify);
        _push(b, _exec(m, router, abi.encodeCall(V3UtilsRouter.setModule, (ICoreMint.swapAndMint.selector, mint))));
        _push(b, _exec(m, router, abi.encodeCall(V3UtilsRouter.setModule, (ICoreMint.swapAndIncrease.selector, mint))));
        _push(b, _exec(m, router, abi.encodeCall(V3UtilsRouter.setModule, (ICoreModify.decreaseAndSwap.selector, modify))));
        _push(b, _exec(m, router, abi.encodeCall(V3UtilsRouter.setModule, (ICoreModify.adjustRange.selector, modify))));
        _push(b, _exec(m, router, abi.encodeCall(V3UtilsRouter.setModule, (ICoreModify.compound.selector, modify))));
        _push(b, _exec(m, router, abi.encodeCall(V3UtilsRouter.setModule, (ICoreModify.harvest.selector, modify))));
        // executeAutomation's action -> flow mapping (AutoAction ordinals)
        _push(b, _exec(m, router, abi.encodeCall(V3UtilsRouter.setAutoSelector, (uint8(AutoAction.AUTO_ADJUST), ICoreModify.adjustRange.selector))));
        _push(b, _exec(m, router, abi.encodeCall(V3UtilsRouter.setAutoSelector, (uint8(AutoAction.AUTO_EXIT), ICoreModify.decreaseAndSwap.selector))));
        _push(b, _exec(m, router, abi.encodeCall(V3UtilsRouter.setAutoSelector, (uint8(AutoAction.AUTO_COMPOUND), ICoreModify.compound.selector))));
        _push(b, _exec(m, router, abi.encodeCall(V3UtilsRouter.setAutoSelector, (uint8(AutoAction.AUTO_HARVEST), ICoreModify.harvest.selector))));
        _push(b, _exec(m, router, abi.encodeCall(V3UtilsRouter.setOrderValidator, (address(d.orderValidator)))));
        _push(b, _exec(m, router, abi.encodeCall(V3UtilsRouter.setPriceGuard, (address(d.priceGuard)))));
        for (uint256 i = 0; i < nfpms.length; i++) {
            _push(b, _exec(m, router, abi.encodeCall(V3UtilsRouter.setAdapter, (nfpms[i], adapters[i]))));
        }
        for (uint256 i = 0; i < nfpms.length; i++) {
            if (farms[i] != address(0)) {
                _push(b, _exec(m, router, abi.encodeCall(V3UtilsRouter.setFarm, (nfpms[i], farms[i]))));
            }
        }
    }

    function _exec(IAccessManager m, address router, bytes memory data) private pure returns (bytes memory) {
        return abi.encodeCall(m.execute, (router, data));
    }

    /// @dev Safe Transaction Builder format: one transaction, `manager.multicall(calls)`.
    function _writeBatch(address router, address manager, bytes[] memory calls) internal {
        string memory dir = "safe-batches";
        vm.createDir(dir, true);
        string memory path = string.concat(
            dir, "/v3router-", vm.toString(block.chainid), "-", vm.toString(router), ".json"
        );
        bytes memory data = abi.encodeCall(IAccessManagerMulticall.multicall, (calls));
        string memory json = string.concat(
            '{"version":"1.0","chainId":"', vm.toString(block.chainid),
            '","createdAt":', vm.toString(block.timestamp * 1000),
            ',"meta":{"name":"V3UtilsRouter ', vm.toString(router),
            ' wiring","description":"AccessManager role mapping, grants and registry entries for the new router (never locks)."}',
            ',"transactions":[{"to":"', vm.toString(manager),
            '","value":"0","data":"', vm.toString(data),
            '","contractMethod":null,"contractInputsValues":null}]}'
        );
        vm.writeFile(path, json);
        console.log("Safe batch:", path);
    }

    function _deployAdapter(uint256 k) internal returns (address) {
        uint16 target = observationTarget;
        if (k == 0) return address(new UniV3Adapter(target));
        if (k == 1) return address(new AlgebraV1Adapter());
        if (k == KIND_AERODROME) return address(new AerodromeAdapter(target));
        if (k == 3) return address(new RamsesV3Adapter(target));
        return address(new AlgebraIntegralAdapter());
    }

    /// @dev Observation cardinality the Uni-like adapters grow a pool's ring to (the 60 s TWAP window
    /// (x 1.25) needs about one sample per block-time slice of it): per-chain table, others from OBSERVATION_TARGET
    /// (must be set, 1..2000: a bump costs about 22k gas per slot, so a larger target would make a mint run out of gas).
    function _observationTarget() internal view returns (uint16) {
        uint256 id = block.chainid;
        if (id == 1) return 8;
        if (id == 10 || id == 137 || id == 8453) return 40;
        if (id == 56) return 100;
        if (id == 42161) return 300;
        uint256 t = vm.parseUint(_cfg("OBSERVATION_TARGET")); // reverts when unset
        require(t >= 1 && t <= 2000, "OBSERVATION_TARGET must be 1..2000");
        return uint16(t);
    }

    function _kindIndex(string memory kind) internal pure returns (uint256) {
        bytes32 h = keccak256(bytes(kind));
        if (h == keccak256("uni")) return 0;
        if (h == keccak256("algebrav1")) return 1;
        if (h == keccak256("aerodrome")) return KIND_AERODROME;
        if (h == keccak256("ramses")) return 3;
        if (h == keccak256("integral")) return 4;
        revert(string.concat("unknown adapter kind: ", kind));
    }

    function _required(string memory key) internal view returns (address a) {
        a = vm.parseAddress(_cfg(key));
        require(a != address(0), string.concat(key, " must be non-zero"));
    }

    function _addrOr(string memory key) internal view returns (address) {
        string memory v = _cfg(key);
        return bytes(v).length == 0 ? address(0) : vm.parseAddress(v);
    }

    /// @dev Config source: the environment (empty when unset). Virtual so tests can override single keys without
    /// touching the process-wide environment.
    function _cfg(string memory key) internal view virtual returns (string memory) {
        return vm.envOr(key, string(""));
    }

    /// @dev `nfpm:kind,nfpm:kind` into parallel arrays.
    function _parseAdapters(string memory raw) internal view returns (address[] memory nfpms, string[] memory kinds) {
        string[] memory pairs = vm.split(raw, ",");
        nfpms = new address[](pairs.length);
        kinds = new string[](pairs.length);
        for (uint256 i = 0; i < pairs.length; i++) {
            string[] memory kv = vm.split(pairs[i], ":");
            require(kv.length == 2, string.concat("ADAPTERS entry must be nfpm:kind: ", pairs[i]));
            nfpms[i] = vm.parseAddress(kv[0]);
            require(nfpms[i] != address(0), "ADAPTERS nfpm must be non-zero");
            kinds[i] = kv[1];
        }
    }

    // To ignore from test coverage
    function test() external {}
}
