// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.0;

import {AlgebraIntegralAdapter} from "../../../src/router/adapters/AlgebraIntegralAdapter.sol";
import {IRouterErrors} from "../../../src/router/IRouterErrors.sol";
import {PoolKey} from "../../../src/router/RouterTypes.sol";
import {AdapterConformance, AdapterHarness} from "./AdapterConformance.sol";

/// @dev An Algebra Integral pool with a plugin that serves (or refuses) `getTimepoints([60, 0])`.
contract MockIntegralPlugin {
    int56 public c0;
    int56 public c1;
    bool public served;

    function set(bool served_, int56 c0_, int56 c1_) external {
        served = served_;
        c0 = c0_;
        c1 = c1_;
    }

    function getTimepoints(uint32[] calldata) external view returns (int56[] memory t, uint88[] memory v) {
        require(served, "no history");
        t = new int56[](2);
        v = new uint88[](2);
        t[0] = c0;
        t[1] = c1;
    }
}

contract MockIntegralPool {
    address public plugin;
    int24 public tick;
    /// @dev THENA V3's live pools report 195 (before/after swap, after init, dynamic fee).
    uint8 public pluginConfig = 195;

    constructor(address plugin_, int24 tick_) {
        plugin = plugin_;
        tick = tick_;
    }

    function setPluginConfig(uint8 c) external {
        pluginConfig = c;
    }

    function globalState() external view returns (uint160, int24, uint16, uint8, uint16, bool) {
        return (1 << 96, tick, 100, pluginConfig, 0, true);
    }

    function tickSpacing() external pure returns (int24) {
        return 1;
    }
}

interface IIntegralFactoryLike {
    function factory() external view returns (address);

    function poolByPair(address a, address b) external view returns (address);
}

/// @dev Algebra Integral NFPM on Avalanche (chain 43114), found by enumerating the deployed V3Utils whitelist:
/// 0x3fed017ec0f5517cdf2e8a9a4156c64d74252146 ("Algebra Positions NFT-V2", `positions()` has a `deployer` field).
/// The only live pool found there is a custom-deployer pool (no default-deployer WAVAX/USDC pool exists), so the
/// fixture runs the `customPoolByPair` path: sAVAX/WAVAX under deployer 0xdcfc..5d29, tickSpacing 1.
/// Archive state at the pin is served by api.avax.network (other public Avalanche RPCs are pruned).
contract AlgebraIntegralAdapterTest is AdapterConformance {
    address internal constant CUSTOM_DEPLOYER = 0xDcFccf2e8c4EfBba9127B80eAc76c5A122125d29;

    function _setUpFixture() internal override returns (Fixture memory x) {
        _forkAvalanche();
        x.nfpm = 0x3fED017EC0f5517Cdf2E8a9a4156c64d74252146;
        address[] memory trusted = new address[](1);
        trusted[0] = CUSTOM_DEPLOYER;
        x.adapter = address(new AlgebraIntegralAdapter(trusted));
        x.key = PoolKey({
            token0: 0x2b2C81e08f1Af8835a78Bb2A90AE924ACE0eA4bE, // sAVAX
            token1: 0xB31f66AA3C1e785363F0875A1B74E27b85FD66c7, // WAVAX
            fee: 0,
            tickSpacing: 1,
            deployer: CUSTOM_DEPLOYER
        });
        // pool tick is 2565 at the pinned block
        x.tickLower = 2300;
        x.tickUpper = 2800;
        x.amount0 = 1 ether;
        x.amount1 = 1.3 ether;
        x.expectedPool = 0xeE2Ceda742bfb2ef566aB57642D47aBA1909B653;
    }

    /// @dev No live default-deployer Integral pool is reachable (see the file header; every one of ~22 sampled
    /// positions, spread over the whole NFPM, has a custom deployer, and `poolByPair` is empty for the major pairs
    /// on this chain). So the `deployer == 0` branch is pinned to the factory's live `poolByPair` answer, and it
    /// must differ from the custom-deployer lookup for the same pair.
    function test_poolLookup_defaultDeployerUsesPoolByPair() public {
        PoolKey memory key = f.key;
        key.deployer = address(0);
        address viaAdapter = abi.decode(_exec(abi.encodeCall(AdapterHarness.pool, (f.nfpm, key))), (address));
        address viaFactory =
            IIntegralFactoryLike(IIntegralFactoryLike(f.nfpm).factory()).poolByPair(key.token0, key.token1);
        assertEq(viaAdapter, viaFactory, "deployer 0 -> poolByPair");
        assertTrue(viaAdapter != f.expectedPool, "default lookup is not the custom pool");
    }

    function test_directCall_reverts() public {
        vm.expectRevert(IRouterErrors.NotDelegateCall.selector);
        AlgebraIntegralAdapter(f.adapter).collect(f.nfpm, 1);
    }

    /// @dev The fixture pool's plugin is not an oracle (no `getTimepoints`), so it has no TWAP: fail closed.
    function test_conformance_poolTicks() public view override {
        try AlgebraIntegralAdapter(f.adapter).poolTicks(f.expectedPool) returns (int24, int24) {
            revert("expected TwapUnavailable");
        } catch (bytes memory err) {
            assertEq(bytes4(err), IRouterErrors.TwapUnavailable.selector);
        }
    }

    function test_ensureObservations_noOraclePlugin_reverts() public {
        vm.expectRevert(abi.encodeWithSelector(IRouterErrors.TwapUnavailable.selector, f.expectedPool));
        _exec(abi.encodeCall(AdapterHarness.ensureObservations, (f.nfpm, f.key)));
    }

    /// A custom pool's deployer picks its oracle plugin, so without the deployer on the allowlist automation
    /// pricing is refused before the plugin is read.
    function test_ensureObservations_untrustedDeployer_reverts() public {
        _register(f.nfpm, address(new AlgebraIntegralAdapter(new address[](0))), address(0));
        vm.expectRevert(abi.encodeWithSelector(IRouterErrors.UntrustedOracle.selector, f.expectedPool));
        _exec(abi.encodeCall(AdapterHarness.ensureObservations, (f.nfpm, f.key)));
    }

    function test_constructor_atMostFourDeployers() public {
        vm.expectRevert(bytes("at most 4 trusted deployers"));
        new AlgebraIntegralAdapter(new address[](5));
    }

    function test_poolTicks_oraclePlugin_serves() public {
        MockIntegralPlugin plugin = new MockIntegralPlugin();
        MockIntegralPool mp = new MockIntegralPool(address(plugin), 123);
        plugin.set(true, 1000, 550); // -450 / 60 = -7.5 -> -8
        (int24 spot, int24 twap) = AlgebraIntegralAdapter(f.adapter).poolTicks(address(mp));
        assertEq(spot, 123);
        assertEq(twap, -8);
        plugin.set(false, 0, 0);
        vm.expectRevert(abi.encodeWithSelector(IRouterErrors.TwapUnavailable.selector, address(mp)));
        AlgebraIntegralAdapter(f.adapter).poolTicks(address(mp));
    }

    /// @dev R8: a plugin the pool does not call before swaps writes no timepoints, so its "TWAP" extrapolates at
    /// spot. Without `BEFORE_SWAP_FLAG` the pool has no usable oracle, even though `getTimepoints` answers.
    function test_poolTicks_pluginNotFed_reverts() public {
        MockIntegralPlugin plugin = new MockIntegralPlugin();
        MockIntegralPool mp = new MockIntegralPool(address(plugin), 123);
        plugin.set(true, 1000, 550);
        mp.setPluginConfig(195 & ~uint8(1)); // everything but BEFORE_SWAP_FLAG
        vm.expectRevert(abi.encodeWithSelector(IRouterErrors.TwapUnavailable.selector, address(mp)));
        AlgebraIntegralAdapter(f.adapter).poolTicks(address(mp));
    }
}
