// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.0;

import {V3UtilsRouterScript} from "../../script/V3UtilsRouter.s.sol";
import {CheckV3UtilsRouterScript} from "../../script/CheckV3UtilsRouter.s.sol";
import {V3UtilsRouter} from "../../src/router/V3UtilsRouter.sol";
import {IAccessManager} from "../../src/router/access/IAccessManager.sol";
import {IAccessManagerMulticall} from "../../script/IAccessManagerMulticall.sol";
import {RouterAccess} from "../../src/router/access/RouterAccess.sol";
import {IAccessManaged} from "../../src/router/access/IAccessManaged.sol";
import {ICoreMint} from "../../src/router/interfaces/ICoreMint.sol";
import {ICoreModify} from "../../src/router/interfaces/ICoreModify.sol";
import {FeeType, AutoAction} from "../../src/router/RouterTypes.sol";
import {OrderValidator} from "../../src/router/validator/OrderValidator.sol";
import {PriceGuard} from "../../src/router/price/PriceGuard.sol";
import {UniV3Adapter} from "../../src/router/adapters/UniV3Adapter.sol";
import {AerodromeAdapter} from "../../src/router/adapters/AerodromeAdapter.sol";
import {RouterTestBase} from "./RouterTestBase.sol";
import {ManagerSetup} from "./helpers/ManagerSetup.sol";

/// @dev The script with config overrides: env vars are process-wide and forge runs tests in parallel, so the
/// rejection cases override single keys here instead of mutating the environment.
contract OverrideScript is V3UtilsRouterScript {
    mapping(string => string) internal overrides;
    mapping(string => bool) internal has;

    function setOverride(string memory key, string memory value) external {
        overrides[key] = value;
        has[key] = true;
    }

    function _cfg(string memory key) internal view override returns (string memory) {
        if (has[key]) return overrides[key];
        return super._cfg(key);
    }
}

/// @notice Runs the deploy script on a Base fork (cancun: the Aero farm reads the gauge factory).
contract DeployTest is RouterTestBase {
    address internal constant AERO_NFPM = 0x4857DB576eE0e45F10525eC59527BfD10beeC60b;
    address internal constant UNI_NFPM = 0x03a520b32C04BF3bEEf7BEb72E919cf822Ed34f1;
    address internal constant GAUGE_FACTORY = 0xf437f62053ACB121665b8fDBfeA8F214FB8E589d;
    address internal constant AERO = 0x3f5bF3EdAc59d650D8fDf9657a71F2f904A3a4Ee;
    address internal constant WETH = 0x4200000000000000000000000000000000000006;

    uint256 internal constant DEPLOYER_KEY = 0xA11CE5;

    address internal dpAdmin;
    address internal dpOperator;
    address internal dpWithdrawer;

    function _setEnv() internal {
        dpAdmin = makeAddr("dpAdmin");
        dpOperator = makeAddr("dpOperator");
        dpWithdrawer = makeAddr("dpWithdrawer");
        vm.setEnv("PRIVATE_KEY", vm.toString(DEPLOYER_KEY));
        vm.setEnv("ADMIN", vm.toString(dpAdmin));
        // forks have no manager at the Safe-derived address: the test admin is the manager's initial admin
        vm.setEnv("MANAGER_INITIAL_ADMIN", vm.toString(dpAdmin));
        vm.setEnv("OPERATOR", vm.toString(dpOperator));
        vm.setEnv("WITHDRAWER", vm.toString(dpWithdrawer));
        address swapRouter = makeAddr("dpSwapRouter");
        vm.etch(swapRouter, hex"00"); // the router refuses a codeless swap router
        vm.setEnv("SWAP_ROUTER", vm.toString(swapRouter));
        vm.setEnv("FEE_TAKER", vm.toString(makeAddr("dpFeeTaker")));
        vm.setEnv("NATIVE_WETH", vm.toString(WETH));
        vm.setEnv("NATIVE_MODE", "0");
        vm.setEnv("ADAPTERS", string.concat(vm.toString(UNI_NFPM), ":uni,", vm.toString(AERO_NFPM), ":aerodrome"));
        vm.setEnv("AERO_GAUGE_FACTORY", vm.toString(GAUGE_FACTORY));
        vm.setEnv("AERO_REWARD_TOKEN", vm.toString(AERO));
        vm.setEnv("AERO_COMPOUND_ENABLED", "true");
        vm.setEnv("OBSERVATION_TARGET", "");
    }

    function _adaptersEnv() internal view returns (string memory) {
        return vm.envString("ADAPTERS");
    }

    function _batchPath(address r) internal view returns (string memory) {
        return string.concat("safe-batches/v3router-", vm.toString(block.chainid), "-", vm.toString(r), ".json");
    }

    function _readBatchData(address r, address expectedManager) internal view returns (bytes memory data) {
        string memory json = vm.readFile(_batchPath(r));
        assertEq(vm.parseJsonString(json, ".chainId"), vm.toString(block.chainid));
        assertEq(vm.parseJsonString(json, ".version"), "1.0");
        assertEq(vm.parseJsonAddress(json, ".transactions[0].to"), expectedManager, "to the manager");
        assertEq(vm.parseJsonString(json, ".transactions[0].value"), "0");
        assertFalse(vm.keyExistsJson(json, ".transactions[1]"), "exactly one transaction");
        data = vm.parseJsonBytes(json, ".transactions[0].data");
    }

    function _execBatch(address m, address admin_, bytes memory data) internal {
        vm.prank(admin_);
        (bool ok, bytes memory ret) = m.call(data);
        assertTrue(ok, string(ret));
    }

    /// @dev The calls inside `multicall(calls)`.
    function decodeMulticall(bytes calldata data) external pure returns (bytes[] memory) {
        require(bytes4(data[:4]) == IAccessManagerMulticall.multicall.selector, "not a multicall");
        return abi.decode(data[4:], (bytes[]));
    }

    function _countSelector(bytes[] memory calls, bytes4 sel) internal pure returns (uint256 n) {
        for (uint256 i; i < calls.length; i++) {
            if (bytes4(calls[i]) == sel) n++;
        }
    }

    function _expected(uint8 nativeMode) internal view returns (CheckV3UtilsRouterScript.Expected memory) {
        return CheckV3UtilsRouterScript.Expected({
            managerInitialAdmin: dpAdmin, admin: dpAdmin, weth: WETH, nativeMode: nativeMode
        });
    }

    function _check(address r) internal {
        new CheckV3UtilsRouterScript().check(r, dpOperator, dpWithdrawer, _adaptersEnv(), _expected(0));
    }

    /// @dev Deploys on the Base fork, wires the router through the real batch and returns it with its manager.
    function _deployWired() internal returns (V3UtilsRouter r, IAccessManager m) {
        _forkBase();
        _setEnv();
        m = ManagerSetup.deployCreate2(dpAdmin);
        V3UtilsRouterScript script = new V3UtilsRouterScript();
        script.run();
        (r,,,,,) = script.deployed();
        _execBatch(address(m), dpAdmin, _readBatchData(address(r), address(m)));
        _check(address(r));
    }

    function test_check_nativeModeMismatch_reverts() public {
        (V3UtilsRouter r,) = _deployWired();
        CheckV3UtilsRouterScript c = new CheckV3UtilsRouterScript();
        vm.expectRevert(bytes("nativeMode differs from NATIVE_MODE"));
        c.check(address(r), dpOperator, dpWithdrawer, _adaptersEnv(), _expected(1));

        CheckV3UtilsRouterScript.Expected memory e = _expected(0);
        e.weth = makeAddr("otherWeth");
        vm.expectRevert(bytes("weth differs from NATIVE_WETH"));
        c.check(address(r), dpOperator, dpWithdrawer, _adaptersEnv(), e);
    }

    function test_check_adminSelectorOffRoleZero_reverts() public {
        (V3UtilsRouter r, IAccessManager m) = _deployWired();
        bytes4[] memory sel = new bytes4[](1);
        sel[0] = V3UtilsRouter.pause.selector;
        vm.prank(dpAdmin);
        m.setTargetFunctionRole(address(r), sel, RouterAccess.V3_ROUTER_OPERATOR);
        CheckV3UtilsRouterScript c = new CheckV3UtilsRouterScript();
        vm.expectRevert(bytes("an admin function is not mapped to ADMIN_ROLE"));
        c.check(address(r), dpOperator, dpWithdrawer, _adaptersEnv(), _expected(0));
    }

    function test_check_roleDelay_reverts() public {
        (V3UtilsRouter r, IAccessManager m) = _deployWired();
        vm.prank(dpAdmin);
        m.grantRole(RouterAccess.V3_ROUTER_OPERATOR, dpOperator, 1 hours); // re-grant with a delay
        CheckV3UtilsRouterScript c = new CheckV3UtilsRouterScript();
        vm.expectRevert(bytes("V3_ROUTER_OPERATOR has an execution delay"));
        c.check(address(r), dpOperator, dpWithdrawer, _adaptersEnv(), _expected(0));
    }

    function test_check_closedTarget_reverts() public {
        (V3UtilsRouter r, IAccessManager m) = _deployWired();
        vm.prank(dpAdmin);
        m.setTargetClosed(address(r), true);
        CheckV3UtilsRouterScript c = new CheckV3UtilsRouterScript();
        vm.expectRevert(bytes("router is closed on the manager"));
        c.check(address(r), dpOperator, dpWithdrawer, _adaptersEnv(), _expected(0));
    }

    /// @dev The manager address is fixed by its initial admin: a later handover of ADMIN_ROLE keeps both scripts working.
    function test_adminHandover_scriptsStillWork() public {
        _forkBase();
        _setEnv();
        IAccessManager m = ManagerSetup.deployCreate2(dpAdmin);
        address timelock = makeAddr("dpTimelock");
        vm.startPrank(dpAdmin);
        m.grantRole(RouterAccess.ADMIN_ROLE, timelock, 0);
        m.revokeRole(RouterAccess.ADMIN_ROLE, dpAdmin);
        vm.stopPrank();

        OverrideScript script = new OverrideScript();
        script.setOverride("ADMIN", vm.toString(timelock));
        script.run();
        (V3UtilsRouter r,,,,,) = script.deployed();
        _execBatch(address(m), timelock, _readBatchData(address(r), address(m)));
        CheckV3UtilsRouterScript.Expected memory e = _expected(0);
        e.admin = timelock;
        new CheckV3UtilsRouterScript().check(address(r), dpOperator, dpWithdrawer, _adaptersEnv(), e);

        // the retired admin no longer passes either script's ADMIN gate
        OverrideScript old = new OverrideScript();
        vm.expectRevert(bytes("ADMIN is not the AccessManager admin"));
        old.run();
        CheckV3UtilsRouterScript c2 = new CheckV3UtilsRouterScript();
        string memory adapters = _adaptersEnv();
        CheckV3UtilsRouterScript.Expected memory oldExp = _expected(0);
        vm.expectRevert(bytes("ADMIN does not hold ADMIN_ROLE"));
        c2.check(address(r), dpOperator, dpWithdrawer, adapters, oldExp);
    }

    function test_deploy_base_batchWiresEverything() public {
        _forkBase();
        _setEnv();
        IAccessManager m = ManagerSetup.deployCreate2(dpAdmin);
        V3UtilsRouterScript script = new V3UtilsRouterScript();
        script.run();
        (V3UtilsRouter r,,,, OrderValidator ov, PriceGuard pg) = script.deployed();

        // before the batch: nothing is wired and the operator has no access
        assertEq(r.authority(), address(m));
        assertEq(r.module(ICoreMint.swapAndMint.selector), address(0), "not wired yet");
        vm.prank(dpOperator);
        vm.expectRevert(abi.encodeWithSelector(IAccessManaged.AccessManagedUnauthorized.selector, dpOperator));
        r.executeAutomation(address(0), address(0), 0, 0, "", "", "");

        bytes memory data = _readBatchData(address(r), address(m));
        _execBatch(address(m), dpAdmin, data);
        _check(address(r));

        bytes4[6] memory sels = [
            ICoreMint.swapAndMint.selector,
            ICoreMint.swapAndIncrease.selector,
            ICoreModify.decreaseAndSwap.selector,
            ICoreModify.adjustRange.selector,
            ICoreModify.compound.selector,
            ICoreModify.harvest.selector
        ];
        for (uint256 i = 0; i < sels.length; i++) {
            assertGt(r.module(sels[i]).code.length, 0, "module has code");
        }
        assertEq(r.module(sels[0]), r.module(sels[1]));
        assertEq(r.module(sels[2]), r.module(sels[5]));
        assertTrue(r.module(sels[0]) != r.module(sels[2]));

        assertEq(r.autoSelector(uint8(AutoAction.AUTO_ADJUST)), ICoreModify.adjustRange.selector, "AUTO_ADJUST");
        assertEq(r.autoSelector(uint8(AutoAction.AUTO_EXIT)), ICoreModify.decreaseAndSwap.selector, "AUTO_EXIT");
        assertEq(r.autoSelector(uint8(AutoAction.AUTO_COMPOUND)), ICoreModify.compound.selector, "AUTO_COMPOUND");
        assertEq(r.autoSelector(uint8(AutoAction.AUTO_HARVEST)), ICoreModify.harvest.selector, "AUTO_HARVEST");
        assertEq(r.autoSelector(4), bytes4(0), "nothing else mapped");

        assertGt(r.adapter(UNI_NFPM).code.length, 0, "uni adapter");
        assertGt(r.adapter(AERO_NFPM).code.length, 0, "aero adapter");
        assertTrue(r.adapter(UNI_NFPM) != r.adapter(AERO_NFPM));
        assertGt(r.farm(AERO_NFPM).code.length, 0, "aero farm");
        assertEq(r.farm(UNI_NFPM), address(0), "no farm on uni");

        assertEq(r.maxFeeX64(FeeType.GAS_FEE), 5534023222112865280);
        assertEq(r.maxFeeX64(FeeType.PROTOCOL_FEE), 5534023222112865280);
        assertEq(r.maxFeeX64(FeeType.PERFORMANCE_FEE), 5902958103587057000);
        assertEq(r.weth(), WETH);
        assertEq(r.nativeMode(), 0);

        assertTrue(address(ov) != address(0), "validator deployed");
        assertEq(r.orderValidator(), address(ov), "validator wired");
        assertEq(ov.maxPlatformFeeX64(), 18446744073709551);
        assertTrue(address(pg) != address(0), "guard deployed");
        assertEq(r.priceGuard(), address(pg), "guard wired");
        assertEq(pg.maxDeviationTicks(), 200);
        assertEq(pg.maxSlippageX64(), 922337203685477580);
        assertEq(UniV3Adapter(r.adapter(UNI_NFPM)).observationTarget(), 40, "uni target");
        assertEq(AerodromeAdapter(r.adapter(AERO_NFPM)).observationTarget(), 40, "aero target");
        assertFalse(r.locked(), "never locked");

        // the deployer holds nothing: admin is the Safe stand-in, operator/withdrawer are mapped
        (bool isOp,) = m.hasRole(RouterAccess.V3_ROUTER_OPERATOR, dpOperator);
        (bool isW,) = m.hasRole(RouterAccess.WITHDRAWER, dpWithdrawer);
        (bool deployerAdmin,) = m.hasRole(RouterAccess.ADMIN_ROLE, vm.addr(DEPLOYER_KEY));
        assertTrue(isOp && isW);
        assertFalse(deployerAdmin, "deployer has no role");

        _assertUnknownChainNeedsObservationTarget();
        _assertBadConfigsRevert();
    }

    function test_check_beforeBatch_reverts() public {
        _forkBase();
        _setEnv();
        ManagerSetup.deployCreate2(dpAdmin);
        V3UtilsRouterScript script = new V3UtilsRouterScript();
        script.run();
        (V3UtilsRouter r,,,,,) = script.deployed();
        CheckV3UtilsRouterScript c = new CheckV3UtilsRouterScript();
        string memory adapters = _adaptersEnv();
        vm.expectRevert(bytes("executeAutomation not mapped to V3_ROUTER_OPERATOR"));
        c.check(address(r), dpOperator, dpWithdrawer, adapters, _expected(0));
    }

    function test_deploy_noManager_reverts() public {
        _forkBase();
        _setEnv();
        // a manager nobody deployed
        OverrideScript script = new OverrideScript();
        script.setOverride("MANAGER_INITIAL_ADMIN", vm.toString(makeAddr("dpOtherAdmin")));
        vm.expectRevert(bytes("AccessManager not deployed"));
        script.run();

        // a deployed manager, but ADMIN does not hold role 0 on it
        ManagerSetup.deployCreate2(dpAdmin);
        OverrideScript script2 = new OverrideScript();
        script2.setOverride("ADMIN", vm.toString(makeAddr("dpOtherAdmin")));
        vm.expectRevert(bytes("ADMIN is not the AccessManager admin"));
        script2.run();
    }

    function test_deploy_secondRouter_batchSkipsExistingGrants() public {
        _forkBase();
        _setEnv();
        IAccessManager m = ManagerSetup.deployCreate2(dpAdmin);

        V3UtilsRouterScript s1 = new V3UtilsRouterScript();
        s1.run();
        (V3UtilsRouter r1,,,,,) = s1.deployed();
        bytes memory d1 = _readBatchData(address(r1), address(m));
        bytes[] memory c1 = this.decodeMulticall(d1);
        assertEq(_countSelector(c1, IAccessManager.grantRole.selector), 2, "first batch grants both");
        _execBatch(address(m), dpAdmin, d1);

        V3UtilsRouterScript s2 = new V3UtilsRouterScript();
        s2.run();
        (V3UtilsRouter r2,,,,,) = s2.deployed();
        assertTrue(address(r2) != address(r1));
        bytes memory d2 = _readBatchData(address(r2), address(m));
        bytes[] memory c2 = this.decodeMulticall(d2);
        assertEq(_countSelector(c2, IAccessManager.grantRole.selector), 0, "grants skipped");
        assertEq(_countSelector(c2, IAccessManager.setTargetFunctionRole.selector), 2, "mapping for the new router");
        assertEq(_countSelector(c2, IAccessManager.labelRole.selector), 2);
        _execBatch(address(m), dpAdmin, d2);

        _check(address(r2));
        _check(address(r1));
    }

    function test_deploy_lockNeverInBatch() public {
        _forkBase();
        _setEnv();
        IAccessManager m = ManagerSetup.deployCreate2(dpAdmin);
        V3UtilsRouterScript script = new V3UtilsRouterScript();
        script.run();
        (V3UtilsRouter r,,,,,) = script.deployed();
        bytes[] memory calls = this.decodeMulticall(_readBatchData(address(r), address(m)));
        assertGt(calls.length, 0);
        for (uint256 i; i < calls.length; i++) {
            bytes4 outer = bytes4(calls[i]);
            assertTrue(outer != V3UtilsRouter.lock.selector, "lock at top level");
            if (outer == IAccessManager.execute.selector) {
                (address target, bytes memory inner) = this.decodeExecute(calls[i]);
                assertEq(target, address(r), "execute targets the router");
                assertTrue(bytes4(inner) != V3UtilsRouter.lock.selector, "lock inside execute");
            }
        }
        // 2 mappings + 2 labels + 2 grants + 6 modules + 4 selectors + validator + guard + 2 adapters + 1 farm
        assertEq(calls.length, 2 + 2 + 2 + 6 + 4 + 2 + 2 + 1);
    }

    function decodeExecute(bytes calldata call_) external pure returns (address target, bytes memory inner) {
        return abi.decode(call_[4:], (address, bytes));
    }

    /// @dev Chains outside the table need OBSERVATION_TARGET in 1..2000; the chain id is per-test VM state.
    function _assertUnknownChainNeedsObservationTarget() internal {
        vm.chainId(999);
        OverrideScript s0 = new OverrideScript();
        s0.setOverride("OBSERVATION_TARGET", "");
        vm.expectRevert();
        s0.run();

        OverrideScript s1 = new OverrideScript();
        s1.setOverride("OBSERVATION_TARGET", "0");
        vm.expectRevert(bytes("OBSERVATION_TARGET must be 1..2000"));
        s1.run();

        OverrideScript s2 = new OverrideScript();
        s2.setOverride("OBSERVATION_TARGET", "2001");
        vm.expectRevert(bytes("OBSERVATION_TARGET must be 1..2000"));
        s2.run();

        OverrideScript s3 = new OverrideScript();
        s3.setOverride("OBSERVATION_TARGET", "2000");
        s3.run();
        (V3UtilsRouter r2,,,,,) = s3.deployed();
        // adapters are registered by the batch; run it to read the target back
        _execBatch(r2.authority(), dpAdmin, _readBatchData(address(r2), r2.authority()));
        assertEq(UniV3Adapter(r2.adapter(UNI_NFPM)).observationTarget(), 2000);
        vm.chainId(8453);
    }

    function test_deploy_nativeModeUnset_reverts() public {
        _forkBase();
        _setEnv();
        ManagerSetup.deployCreate2(dpAdmin);
        OverrideScript s = new OverrideScript();
        s.setOverride("NATIVE_MODE", "");
        vm.expectRevert(bytes("NATIVE_MODE required"));
        s.run();
    }

    function test_deploy_aeroCompoundGarbage_reverts() public {
        _forkBase();
        _setEnv();
        ManagerSetup.deployCreate2(dpAdmin);
        OverrideScript s = new OverrideScript();
        s.setOverride("AERO_COMPOUND_ENABLED", "ture");
        vm.expectRevert();
        s.run();
    }

    function _assertBadConfigsRevert() internal {
        OverrideScript s1 = new OverrideScript();
        s1.setOverride("NATIVE_MODE", "1");
        s1.setOverride("NATIVE_WETH", vm.toString(makeAddr("noCodeView")));
        vm.expectRevert(bytes("NATIVE_WETH has no code (ENSHRINED needs the token view)"));
        s1.run();

        OverrideScript s2 = new OverrideScript();
        s2.setOverride("ADAPTERS", string.concat(vm.toString(UNI_NFPM), ":nope"));
        vm.expectRevert(bytes("unknown adapter kind: nope"));
        s2.run();
    }
}
