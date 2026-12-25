// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.0;

import {V3UtilsRouterScript} from "../../script/V3UtilsRouter.s.sol";
import {V3UtilsRouterConfig as Config} from "../../script/V3UtilsRouterConfig.sol";
import {V3UtilsRouter} from "../../src/router/V3UtilsRouter.sol";
import {AeroGaugeFarm} from "../../src/router/farms/AeroGaugeFarm.sol";
import {OrderValidator} from "../../src/router/validator/OrderValidator.sol";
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
        override_.ramsesVoter = c.ramsesVoter;
        override_.verifier = c.verifier;
    }

    function _config(uint256 chainId) internal view override returns (Config.Chain memory) {
        return overridden ? override_ : Config.chain(Config.load(), chainId);
    }

    function _safeBatchDir() internal pure override returns (string memory) {
        return "broadcast/v3router-safe/test/";
    }

    function parse(string memory json, uint256 chainId) external view returns (Config.Chain memory) {
        return Config.chain(json, chainId);
    }

    function routerCode(address deployer_) external pure returns (bytes memory) {
        return _routerCode(deployer_);
    }

    function verifierFlags(uint256 chainId) external view returns (string memory) {
        return _verifierFlags(Config.chain(Config.load(), chainId), chainId);
    }
}

/// @notice Runs the deploy script with its real config on forks (cancun: the Aero farm reads the gauge factory).
contract DeployTest is RouterTestBase {
    address internal constant UNI_NFPM = 0x03a520b32C04BF3bEEf7BEb72E919cf822Ed34f1;
    address internal constant PANCAKE_NFPM = 0x46A15B0b27311cedF172AB29E4f4766fbE7F4364;
    address internal constant SUSHI_NFPM = 0x80C7DD17B01855a6D2347444a0FCC36136a314de;
    address internal constant SLIPSTREAM_NFPM = 0x827922686190790b37229fd06084350E74485b72;
    uint256 internal constant BASE = 8453;

    // written out, not read from the config, so a wrong config fails
    address internal constant SAFE = 0x9A99252A76f7B40Cbf2002a8dB2977C85fA306DF;
    address internal constant FEE_TAKER = 0x8E2A9D954e7c88a00d3571EeaB3d5E733a309426;
    address internal constant OPERATOR_1 = 0x4b82847C82087ea19418beD079966810f64f39f4;
    address internal constant OPERATOR_2 = 0x9729585607568Dcbf1f5f3802AfBf5B221702932;
    address internal constant AERO_NFPM = 0x4857DB576eE0e45F10525eC59527BfD10beeC60b;
    address internal constant AERO_GAUGE_FACTORY = 0xf437f62053ACB121665b8fDBfeA8F214FB8E589d;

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
        assertTrue(r.hasRole(r.DEFAULT_ADMIN_ROLE(), SAFE));
        assertTrue(r.hasRole(r.ADMIN_ROLE(), SAFE));
        assertTrue(r.hasRole(r.WITHDRAWER_ROLE(), SAFE));
        assertFalse(r.hasRole(r.OPERATOR_ROLE(), SAFE), "the Safe does not operate");
        assertTrue(r.hasRole(r.OPERATOR_ROLE(), OPERATOR_1));
        assertTrue(r.hasRole(r.OPERATOR_ROLE(), OPERATOR_2));
        assertFalse(r.hasRole(r.ADMIN_ROLE(), OPERATOR_1));
        assertFalse(r.hasRole(r.DEFAULT_ADMIN_ROLE(), OPERATOR_1));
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

        assertGt(d.orderValidator.code.length, 0, "validator deployed");
        assertEq(r.orderValidator(), d.orderValidator, "validator wired");
        assertEq(OrderValidator(d.orderValidator).maxPlatformFeeX64(), 18446744073709551);

        address uni = r.adapter(UNI_NFPM);
        assertGt(uni.code.length, 0, "Uniswap v3");
        assertEq(r.adapter(PANCAKE_NFPM), uni, "Pancake v3 on the Uniswap adapter");
        assertEq(r.adapter(SUSHI_NFPM), uni, "Sushi v3 on the Uniswap adapter");
        address aero = r.adapter(AERO_NFPM);
        assertTrue(aero != uni && aero.code.length > 0, "Aero");
        assertEq(r.adapter(SLIPSTREAM_NFPM), aero, "legacy Slipstream on the Aerodrome adapter");

        assertEq(r.farm(UNI_NFPM), address(0), "no farm for Uniswap");
        assertEq(r.farm(AERO_NFPM), d.farm);
        assertEq(r.farm(SLIPSTREAM_NFPM), d.farm, "every Aerodrome NFPM gets the farm");
        assertEq(AeroGaugeFarm(d.farm).gaugeFactory(), AERO_GAUGE_FACTORY);
        assertTrue(AeroGaugeFarm(d.farm).compoundEnabled());

        assertEq(r.maxFeeX64(FeeType.GAS_FEE), 5534023222112865280);
        assertEq(r.maxFeeX64(FeeType.PROTOCOL_FEE), 5534023222112865280);
        assertEq(r.maxFeeX64(FeeType.PERFORMANCE_FEE), 5902958103587057000);
        assertEq(r.feeTaker(), FEE_TAKER);
        assertFalse(r.locked(), "never locked");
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
        Config.Chain memory c = _baseConfig();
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

    /// @dev Like Base: deployed and handed over with the Aero NFPM only, then the config adds NFPMs and an operator.
    function test_afterHandOver_theDeployLeavesTheChangesToASafeBatch() public {
        Config.Chain memory c = _baseConfig();
        Config.Chain memory first = _baseConfig();
        first.nfpms = new Config.Nfpm[](1);
        first.nfpms[0] = Config.Nfpm(AERO_NFPM, Config.Kind.Aerodrome);
        script.setConfig(first);
        V3UtilsRouter r = script.deploy(BASE, deployer).router;

        address newOperator = makeAddr("dpNewOperator");
        c.operators[1] = newOperator;
        script.setConfig(c);
        V3UtilsRouterScript.Deployment memory d = script.deploy(BASE, deployer);
        assertEq(r.adapter(UNI_NFPM), address(0), "the deployer changed nothing");
        assertFalse(r.hasRole(r.OPERATOR_ROLE(), newOperator));
        for (uint256 i = 0; i < d.adapters.length; i++) {
            assertGt(d.adapters[i].code.length, 0, "the deployer deployed every adapter");
        }

        string memory batch = vm.readFile("broadcast/v3router-safe/test/8453.json");
        assertEq(vm.parseJsonString(batch, ".chainId"), "8453");
        assertEq(vm.parseJsonAddress(batch, ".meta.createdFromSafeAddress"), SAFE);
        uint256 n;
        for (; vm.keyExistsJson(batch, string.concat(".transactions[", vm.toString(n), "]")); n++) {
            string memory t = string.concat(".transactions[", vm.toString(n), "]");
            assertEq(vm.parseJsonAddress(batch, string.concat(t, ".to")), address(r));
            vm.prank(SAFE);
            (bool ok,) = address(r).call(vm.parseJsonBytes(batch, string.concat(t, ".data")));
            assertTrue(ok, "a Safe call failed");
        }
        // 7 new NFPMs, 4 of them Aerodrome (adapter + farm), and the operator
        assertEq(n, 7 + 4 + 1);
        script.checkChain(BASE, deployer);
        assertTrue(r.hasRole(r.OPERATOR_ROLE(), newOperator));
    }

    function test_check_catchesADeployerRole_andDrift() public {
        V3UtilsRouter r = script.deploy(BASE, deployer).router;
        bytes32 op = r.OPERATOR_ROLE();
        vm.prank(SAFE);
        r.grantRole(op, deployer);
        vm.expectRevert(bytes("deployer has OPERATOR_ROLE"));
        script.checkChain(BASE, deployer);

        vm.startPrank(SAFE);
        r.revokeRole(op, deployer);
        r.setFarm(AERO_NFPM, address(0));
        vm.stopPrank();
        vm.expectRevert(bytes("an NFPM has the wrong farm"));
        script.checkChain(BASE, deployer);

        vm.startPrank(SAFE);
        r.setFarm(AERO_NFPM, script.predict(BASE, deployer).farm);
        r.setOrderValidator(address(0));
        vm.stopPrank();
        vm.expectRevert(bytes("the order validator differs"));
        script.checkChain(BASE, deployer);
    }

    function test_preflight_refusesABadConfig() public {
        Config.Chain memory c = _baseConfig();
        c.admin = makeAddr("dpNoSafeHere");
        _expectRefused(c, "the Safe is not deployed on this chain");

        c = _baseConfig();
        c.operators[1] = deployer;
        _expectRefused(c, "deployer must not be given a role");

        c = _baseConfig();
        c.withdrawer = deployer;
        _expectRefused(c, "deployer must not be given a role");

        c = _baseConfig();
        c.swapRouter = makeAddr("dpNoRouter");
        _expectRefused(c, "swap router has no code");

        c = _baseConfig();
        c.weth = makeAddr("dpNoWeth");
        _expectRefused(c, "weth has no code");

        c = _baseConfig();
        c.ramsesVoter = makeAddr("dpNoVoter");
        _expectRefused(c, "Ramses voter has no code");
    }

    function test_preflight_refusesTheWrongChain_andUnknownOnes() public {
        vm.expectRevert(bytes("connected to the wrong chain"));
        script.deploy(10, deployer);
        vm.expectRevert(bytes("chain 31337 is not in script/config/v3router.json"));
        script.deploy(31337, deployer);
    }

    // ---------------------------------------------------------------- the config file

    function test_config_everyChain_hasTheSafeAndTheOperators() public view {
        string memory json = Config.load();
        string[] memory ids = vm.parseJsonKeys(json, ".chains");
        assertEq(ids.length, 7);
        for (uint256 i = 0; i < ids.length; i++) {
            Config.Chain memory c = Config.chain(json, vm.parseUint(ids[i]));
            assertEq(c.admin, SAFE, c.name);
            assertEq(c.withdrawer, SAFE, c.name);
            assertEq(c.operators.length, 2, c.name);
            assertEq(c.operators[0], OPERATOR_1, c.name);
            assertEq(c.operators[1], OPERATOR_2, c.name);
            assertEq(c.nativeMode, vm.parseUint(ids[i]) == 5042 ? 1 : 0, c.name);
            assertEq(c.aeroCompound, vm.parseUint(ids[i]) == BASE, c.name);
        }
    }

    function test_config_chainValueWinsOverTheDefault() public view {
        address other = 0x2a8bE3977Fe44DC72F9e7221Efe04e50354296BD;
        string memory json = _with('"feeTaker": "0x2a8bE3977Fe44DC72F9e7221Efe04e50354296BD"');
        assertEq(script.parse(json, BASE).feeTaker, other);
        assertEq(script.parse(json, 10).feeTaker, FEE_TAKER, "other chains keep the default");
    }

    function test_config_refusesMistakes() public {
        vm.expectRevert(bytes("unknown key .chains.8453.feeTakr"));
        script.parse(_with('"feeTakr": "0x2a8bE3977Fe44DC72F9e7221Efe04e50354296BD"'), BASE);

        vm.expectRevert(bytes("wrong address checksum: 0x2a8bE3977Fe44DC72F9e7221Efe04e50354296Bd"));
        script.parse(_with('"feeTaker": "0x2a8bE3977Fe44DC72F9e7221Efe04e50354296Bd"'), BASE);

        vm.expectRevert(bytes("nativeMode must be wrapped or enshrined: 1"));
        script.parse(_with('"nativeMode": "1"'), BASE);

        vm.expectRevert(bytes("unknown NFPM kind: nope"));
        script.parse(
            vm.replace(
                Config.load(),
                '"0x03a520b32C04BF3bEEf7BEb72E919cf822Ed34f1": "uni"',
                '"0x03a520b32C04BF3bEEf7BEb72E919cf822Ed34f1": "nope"'
            ),
            BASE
        );

        vm.expectRevert(bytes("missing .chains.8453.swapRouter"));
        script.parse(vm.replace(Config.load(), '"swapRouter": "0x6fD481970744F9Bc0044a81859FD92431a2Dd67D",', ""), BASE);
    }

    /// @dev Each chain's explorer and key, whatever single-chain VERIFIER_URL .env holds.
    function test_verify_eachChainItsOwnExplorer() public {
        vm.setEnv("VERIFIER_URL", "https://elysium.kinetiq.xyz/explorer/api");
        assertEq(
            script.verifierFlags(BASE),
            string.concat(
                ' --chain 8453 --watch --verifier etherscan --verifier-url "https://api.etherscan.io/v2/api?chainid=8453"',
                ' --verifier-api-key "${VERIFIER_API_KEY_8453:-$ETHERSCAN_API_KEY}"'
            )
        );
        assertEq(
            script.verifierFlags(99901),
            string.concat(
                ' --chain 99901 --watch --verifier custom --verifier-url "https://elysium.kinetiq.xyz/explorer/api"',
                ' --verifier-api-key "${VERIFIER_API_KEY_99901:-$ETHERSCAN_API_KEY}"'
            )
        );
        assertEq(
            script.verifierFlags(4663),
            string.concat(
                ' --chain 4663 --watch --verifier blockscout --verifier-url "https://robinhoodchain.blockscout.com/api/"',
                ' --verifier-api-key ""'
            ),
            "Blockscout gets no key, not .env's VERIFIER_API_KEY"
        );
    }

    /// @dev The real config with one more entry in Base's block.
    function _with(string memory entry) internal view returns (string memory) {
        return vm.replace(Config.load(), '"name": "base",', string.concat('"name": "base", ', entry, ","));
    }

    function _baseConfig() internal view returns (Config.Chain memory) {
        return Config.chain(Config.load(), BASE);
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
