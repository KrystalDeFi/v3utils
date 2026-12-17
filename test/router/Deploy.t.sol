// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.0;

import {V3UtilsRouterScript} from "../../script/V3UtilsRouter.s.sol";
import {V3UtilsRouterConfig as Config} from "../../script/V3UtilsRouterConfig.sol";
import {V3UtilsRouter} from "../../src/router/V3UtilsRouter.sol";
import {AeroGaugeFarm} from "../../src/router/farms/AeroGaugeFarm.sol";
import {ICoreMint} from "../../src/router/interfaces/ICoreMint.sol";
import {ICoreModify} from "../../src/router/interfaces/ICoreModify.sol";
import {IRouterErrors} from "../../src/router/IRouterErrors.sol";
import {FeeType, AutoAction} from "../../src/router/RouterTypes.sol";
import {RouterTestBase} from "./RouterTestBase.sol";

/// @dev The deploy script with a config the test can change.
contract ScriptHarness is V3UtilsRouterScript {
    Config.Chain internal override_;
    bool internal overridden;

    function setConfig(Config.Chain memory c) external {
        overridden = true;
        override_.name = c.name;
        override_.admin = c.admin;
        override_.withdrawer = c.withdrawer;
        override_.operators = c.operators;
        override_.feeTaker = c.feeTaker;
        override_.swapRouter = c.swapRouter;
        override_.weth = c.weth;
        override_.nativeMode = c.nativeMode;
        delete override_.nfpms;
        for (uint256 i = 0; i < c.nfpms.length; i++) {
            override_.nfpms.push(c.nfpms[i]);
        }
        override_.aeroGaugeFactory = c.aeroGaugeFactory;
        override_.aeroRewardToken = c.aeroRewardToken;
        override_.aeroCompound = c.aeroCompound;
        override_.verifier = c.verifier;
    }

    function _config(uint256 chainId) internal view override returns (Config.Chain memory) {
        return overridden ? override_ : Config.get(chainId);
    }

    function routerCode(address deployer_) external pure returns (bytes memory) {
        return _routerCode(deployer_);
    }
}

/// @notice Runs the deploy script with its real config on forks (cancun: the Aero farm reads the gauge factory).
contract DeployTest is RouterTestBase {
    address internal constant UNI_NFPM = 0x03a520b32C04BF3bEEf7BEb72E919cf822Ed34f1;
    uint256 internal constant BASE = 8453;

    address internal deployer = makeAddr("dpDeployer");
    ScriptHarness internal script;

    function setUp() public {
        _forkBase();
        _useFork();
    }

    function _useFork() internal {
        script = new ScriptHarness();
        vm.deal(deployer, 1 ether);
    }

    function _assertNoRole(V3UtilsRouter r, address who) internal view {
        assertFalse(r.hasRole(r.DEFAULT_ADMIN_ROLE(), who), "DEFAULT_ADMIN_ROLE");
        assertFalse(r.hasRole(r.ADMIN_ROLE(), who), "ADMIN_ROLE");
        assertFalse(r.hasRole(r.OPERATOR_ROLE(), who), "OPERATOR_ROLE");
        assertFalse(r.hasRole(r.WITHDRAWER_ROLE(), who), "WITHDRAWER_ROLE");
    }

    function test_deploy_roles_safeAdmin_configuredOperators_deployerNone() public {
        V3UtilsRouter r = script.deploy(BASE, deployer).router;

        _assertNoRole(r, deployer);
        _assertNoRole(r, address(script));
        assertTrue(r.hasRole(r.DEFAULT_ADMIN_ROLE(), Config.SAFE));
        assertTrue(r.hasRole(r.ADMIN_ROLE(), Config.SAFE));
        assertTrue(r.hasRole(r.WITHDRAWER_ROLE(), Config.SAFE));
        assertFalse(r.hasRole(r.OPERATOR_ROLE(), Config.SAFE), "the Safe does not operate");
        assertTrue(r.hasRole(r.OPERATOR_ROLE(), Config.OPERATOR_1));
        assertTrue(r.hasRole(r.OPERATOR_ROLE(), Config.OPERATOR_2));
        assertFalse(r.hasRole(r.ADMIN_ROLE(), Config.OPERATOR_1));
        assertFalse(r.hasRole(r.DEFAULT_ADMIN_ROLE(), Config.OPERATOR_1));
    }

    function test_deploy_registersEverything() public {
        V3UtilsRouterScript.Deployment memory d = script.deploy(BASE, deployer);
        V3UtilsRouter r = d.router;

        assertEq(r.module(ICoreMint.swapAndMint.selector), d.coreMint);
        assertEq(r.module(ICoreMint.swapAndIncrease.selector), d.coreMint);
        assertEq(r.module(ICoreModify.decreaseAndSwap.selector), d.coreModify);
        assertEq(r.module(ICoreModify.adjustRange.selector), d.coreModify);
        assertEq(r.module(ICoreModify.compound.selector), d.coreModify);
        assertEq(r.module(ICoreModify.harvest.selector), d.coreModify);
        assertTrue(d.coreMint != d.coreModify);

        assertEq(r.autoSelector(uint8(AutoAction.AUTO_ADJUST)), ICoreModify.adjustRange.selector, "AUTO_ADJUST");
        assertEq(r.autoSelector(uint8(AutoAction.AUTO_EXIT)), ICoreModify.decreaseAndSwap.selector, "AUTO_EXIT");
        assertEq(r.autoSelector(uint8(AutoAction.AUTO_COMPOUND)), ICoreModify.compound.selector, "AUTO_COMPOUND");
        assertEq(r.autoSelector(uint8(AutoAction.AUTO_HARVEST)), ICoreModify.harvest.selector, "AUTO_HARVEST");
        assertEq(r.autoSelector(4), bytes4(0), "nothing else mapped");

        assertEq(r.adapter(Config.AERO_NFPM), d.adapters[0]);
        assertEq(r.farm(Config.AERO_NFPM), d.farm);
        assertEq(AeroGaugeFarm(d.farm).gaugeFactory(), Config.AERO_GAUGE_FACTORY);
        assertTrue(AeroGaugeFarm(d.farm).compoundEnabled());

        assertEq(r.maxFeeX64(FeeType.GAS_FEE), 5534023222112865280);
        assertEq(r.maxFeeX64(FeeType.PROTOCOL_FEE), 5534023222112865280);
        assertEq(r.maxFeeX64(FeeType.PERFORMANCE_FEE), 5902958103587057000);
        assertEq(r.feeTaker(), Config.FEE_TAKER);
        assertFalse(r.locked(), "never locked");
    }

    function test_deploy_farmOnlyOnAerodromeNfpms() public {
        Config.Chain memory c = Config.get(BASE);
        Config.Nfpm memory aero = c.nfpms[0];
        c.nfpms = new Config.Nfpm[](2);
        c.nfpms[0] = Config.Nfpm(UNI_NFPM, Config.Kind.Uni);
        c.nfpms[1] = aero;
        script.setConfig(c);
        V3UtilsRouter r = script.deploy(BASE, deployer).router;
        assertEq(r.farm(UNI_NFPM), address(0));
        assertGt(r.farm(Config.AERO_NFPM).code.length, 0);
        assertTrue(r.adapter(UNI_NFPM) != r.adapter(Config.AERO_NFPM));
    }

    function test_sameRouterAddressOnEveryChain_boundToTheDeployer() public {
        address onBase = address(script.deploy(BASE, deployer).router);
        _forkOp();
        _useFork();
        V3UtilsRouterScript.Deployment memory d = script.deploy(10, deployer);
        assertEq(address(d.router), onBase);
        assertFalse(AeroGaugeFarm(d.farm).compoundEnabled(), "xAERO cannot be compounded");
        _assertNoRole(d.router, deployer);
        assertTrue(address(script.predict(10, makeAddr("otherDeployer")).router) != onBase);
    }

    function test_rerun_sendsNothing() public {
        script.deploy(BASE, deployer);
        uint64 nonce = vm.getNonce(deployer);
        assertGt(nonce, 0);
        script.deploy(BASE, deployer);
        assertEq(vm.getNonce(deployer), nonce);
    }

    /// @dev Stopped right after `initialize`, with the deployer still admin: the next run finishes it.
    function test_rerun_finishesAHalfDoneDeployment() public {
        Config.Chain memory c = Config.get(BASE);
        V3UtilsRouter r = script.predict(BASE, deployer).router;
        vm.startPrank(deployer);
        _createRouter();
        r.initialize(deployer, c.operators[0], c.withdrawer, c.swapRouter, c.feeTaker, c.weth, c.nativeMode);
        vm.stopPrank();

        vm.expectRevert(bytes("deployer still has DEFAULT_ADMIN_ROLE"));
        script.checkChain(BASE, deployer);

        script.deploy(BASE, deployer);
        script.checkChain(BASE, deployer);
        _assertNoRole(r, deployer);
    }

    /// @dev Someone replays our router deployment first: they gain nothing and the deploy still works.
    function test_copiedDeployment_isHarmless() public {
        address copycat = makeAddr("dpCopycat");
        V3UtilsRouter r = script.predict(BASE, deployer).router;
        vm.startPrank(copycat, copycat);
        _createRouter();
        vm.expectRevert(IRouterErrors.NotInitializer.selector);
        r.initialize(copycat, copycat, copycat, address(0), copycat, copycat, 0);
        vm.stopPrank();

        script.deploy(BASE, deployer);
        _assertNoRole(r, copycat);
    }

    function test_afterHandOver_aConfigChangeIsLeftToTheSafe() public {
        script.deploy(BASE, deployer);
        Config.Chain memory c = Config.get(BASE);
        c.operators[1] = makeAddr("dpNewOperator");
        script.setConfig(c);
        vm.expectRevert(bytes("already handed over: the Safe must make this change"));
        script.deploy(BASE, deployer);
    }

    function test_check_catchesADeployerRole_andDrift() public {
        V3UtilsRouter r = script.deploy(BASE, deployer).router;
        bytes32 op = r.OPERATOR_ROLE();
        vm.prank(Config.SAFE);
        r.grantRole(op, deployer);
        vm.expectRevert(bytes("deployer has OPERATOR_ROLE"));
        script.checkChain(BASE, deployer);

        vm.startPrank(Config.SAFE);
        r.revokeRole(op, deployer);
        r.setFarm(Config.AERO_NFPM, address(0));
        vm.stopPrank();
        vm.expectRevert(bytes("an NFPM has the wrong farm"));
        script.checkChain(BASE, deployer);
    }

    function test_preflight_refusesABadConfig() public {
        Config.Chain memory c = Config.get(BASE);
        c.admin = makeAddr("dpNoSafeHere");
        _expectRefused(c, "the Safe is not deployed on this chain");

        c = Config.get(BASE);
        c.operators[1] = deployer;
        _expectRefused(c, "deployer must not be given a role");

        c = Config.get(BASE);
        c.withdrawer = deployer;
        _expectRefused(c, "deployer must not be given a role");

        c = Config.get(BASE);
        c.swapRouter = makeAddr("dpNoRouter");
        _expectRefused(c, "swap router has no code");

        c = Config.get(BASE);
        c.weth = makeAddr("dpNoWeth");
        _expectRefused(c, "weth has no code");
    }

    function test_preflight_refusesTheWrongChain_andUnknownOnes() public {
        vm.expectRevert(bytes("connected to the wrong chain"));
        script.deploy(10, deployer);
        vm.expectRevert(bytes("chain not in V3UtilsRouterConfig"));
        script.deploy(31337, deployer);
    }

    function _expectRefused(Config.Chain memory c, string memory reason) internal {
        script.setConfig(c);
        vm.expectRevert(bytes(reason));
        script.deploy(BASE, deployer);
    }

    function _createRouter() internal {
        (bool ok,) = CREATE2_FACTORY.call(abi.encodePacked(script.SALT(), script.routerCode(deployer)));
        require(ok, "create2");
    }
}
