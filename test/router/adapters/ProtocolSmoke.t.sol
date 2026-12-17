// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.0;

import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC721/IERC721.sol";
import {console} from "forge-std/console.sol";
import {TickMath} from "v3-core/libraries/TickMath.sol";
import {IAdapter} from "../../../src/router/interfaces/IAdapter.sol";
import {UniV3Adapter} from "../../../src/router/adapters/UniV3Adapter.sol";
import {AlgebraV1Adapter} from "../../../src/router/adapters/AlgebraV1Adapter.sol";
import {AerodromeAdapter} from "../../../src/router/adapters/AerodromeAdapter.sol";
import {RamsesV3Adapter} from "../../../src/router/adapters/RamsesV3Adapter.sol";
import {AlgebraIntegralAdapter} from "../../../src/router/adapters/AlgebraIntegralAdapter.sol";
import {PoolKey, Position} from "../../../src/router/RouterTypes.sol";
import {AdapterHarness} from "./AdapterConformance.sol";
import {RouterTestBase} from "../RouterTestBase.sol";

interface IEnumerableNfpm {
    function totalSupply() external view returns (uint256);
    function tokenByIndex(uint256 index) external view returns (uint256);
}

/// @notice Opt-in smoke sweep (`PROTOCOL_SMOKE=1`) over every v3-style NFPM lp-txn runs in production
/// (krystal-applications production/lp-txn values, 2026-12-11), each behind the adapter kind the deploy script maps
/// its type to. Per NFPM, at the LATEST block (no archive RPC needed): pick a live pool from a recent position, then
/// mint -> increase -> decrease -> collect through a real router and check the position read. Every target is logged;
/// the test fails at the end if any failed.
/// RPCs: `<CHAIN>_RPC_URL` overrides the public default; a chain with no RPC (Arc) is skipped.
contract ProtocolSmokeTest is RouterTestBase {
    uint8 constant UNI = 0;
    uint8 constant ALGEBRA_V1 = 1;
    uint8 constant AERO = 2;
    uint8 constant RAMSES = 3;
    uint8 constant INTEGRAL = 4;

    struct Target {
        string chain;
        string proto;
        address nfpm;
        uint8 kind;
    }

    Target[] internal targets;
    AdapterHarness internal harness;
    address internal adapter;
    uint256 internal failures;

    // the target under test
    Target internal t;
    PoolKey internal key;
    address internal pool;
    uint256 internal sampleId;

    function setUp() public {
        _t("eth", "uniswapv3", 0xC36442b4a4522E871399CD717aBDD847Ab11FE88, UNI);
        _t("eth", "pancakev3", 0x46A15B0b27311cedF172AB29E4f4766fbE7F4364, UNI);
        _t("eth", "sushiv3", 0x2214A42d8e2A1d20635c2cb0664422c528B6A432, UNI);
        _t("eth", "aero", 0x4857DB576eE0e45F10525eC59527BfD10beeC60b, AERO);
        _t("polygon", "uniswapv3", 0xC36442b4a4522E871399CD717aBDD847Ab11FE88, UNI);
        _t("polygon", "sushiv3", 0xb7402ee99F0A008e461098AC3A27F4957Df89a40, UNI);
        _t("polygon", "quickswapv3", 0x8eF88E4c7CfbbaC1C163f7eddd4B578792201de6, ALGEBRA_V1);
        _t("arbitrum", "uniswapv3", 0xC36442b4a4522E871399CD717aBDD847Ab11FE88, UNI);
        _t("arbitrum", "pancakev3", 0x46A15B0b27311cedF172AB29E4f4766fbE7F4364, UNI);
        _t("arbitrum", "sushiv3", 0xF0cBce1942A68BEB3d1b73F0dd86C8DCc363eF49, UNI);
        _t("arbitrum", "camelotv3", 0x00c7f3082833e796A5b3e4Bd59f6642FF44DCD15, ALGEBRA_V1);
        _t("arbitrum", "aero", 0x4857DB576eE0e45F10525eC59527BfD10beeC60b, AERO);
        _t("bsc", "uniswapv3", 0x7b8A01B39D58278b5DE7e48c8449c9f4F5170613, UNI);
        _t("bsc", "pancakev3", 0x46A15B0b27311cedF172AB29E4f4766fbE7F4364, UNI);
        _t("bsc", "sushiv3", 0xF70c086618dcf2b1A461311275e00D6B722ef914, UNI);
        _t("bsc", "thena", 0xa51ADb08Cbe6Ae398046A23bec013979816B77Ab, ALGEBRA_V1);
        _t("bsc", "thenav3", 0x643B68Bf3f855B8475C0A700b6D1020bfc21d02e, INTEGRAL);
        _t("optimism", "uniswapv3", 0xC36442b4a4522E871399CD717aBDD847Ab11FE88, UNI);
        _t("optimism", "sushiv3", 0x1af415a1EbA07a4986a52B6f2e7dE7003D82231e, UNI);
        _t("optimism", "aero", 0x4857DB576eE0e45F10525eC59527BfD10beeC60b, AERO);
        _t("base", "uniswapv3", 0x03a520b32C04BF3bEEf7BEb72E919cf822Ed34f1, UNI);
        _t("base", "pancakev3", 0x46A15B0b27311cedF172AB29E4f4766fbE7F4364, UNI);
        _t("base", "sushiv3", 0x80C7DD17B01855a6D2347444a0FCC36136a314de, UNI);
        _t("base", "aerodromecl", 0x827922686190790b37229fd06084350E74485b72, AERO);
        _t("base", "aerodromecl2", 0xa990C6a764b73BF43cee5Bb40339c3322FB9D55F, AERO);
        _t("base", "aerodromecl3", 0xe1f8cd9AC4e4A65F54f38a5CdAfCA44f6dD68b53, AERO);
        _t("base", "aero", 0x4857DB576eE0e45F10525eC59527BfD10beeC60b, AERO);
        _t("avax", "uniswapv3", 0x655C406EBFa14EE2006250925e54ec43AD184f8B, UNI);
        _t("avax", "blackholecl", 0x3fED017EC0f5517Cdf2E8a9a4156c64d74252146, INTEGRAL);
        _t("hyperevm", "projectxv3", 0xeaD19AE861c29bBb2101E834922B2FEee69B9091, UNI);
        _t("hyperevm", "hyperswapv3", 0x6eDA206207c09e5428F281761DdC0D300851fBC8, UNI);
        _t("hyperevm", "upheavalv3", 0xC8352A2EbA29F4d9BD4221c07D3461BaCc779088, UNI);
        _t("hyperevm", "ramsescl", 0xB3F77C5134D643483253D22E0Ca24627aE42ED51, RAMSES);
        _t("robinhood", "uniswapv3", 0x73991a25C818Bf1f1128dEAaB1492D45638DE0D3, UNI);
        _t("robinhood", "ramsescl", 0x2eBd7B85a4E08D5B508b04BA147976C94afE6590, RAMSES);
        _t("robinhood", "upv3", 0x07F44c47743A2f36414A82b9F558ECFCf0EEdCEf, AERO);
        _t("robinhood", "aero", 0x4857DB576eE0e45F10525eC59527BfD10beeC60b, AERO);
        _t("arc", "uniswapv3", 0x39654A85A4C05127f5Fd6ED22CAeC077A0fB1377, UNI);
        _t("arc", "aerodromecl", 0xc84bB45D43CD25D02b83B4C085eaA4e08da8f473, AERO);
        _t("arc", "aero", 0x4857DB576eE0e45F10525eC59527BfD10beeC60b, AERO);
        _t("elysium", "uniswapv3", 0xF025e0Fe9E331A0eF05c2ad3C4E9C64b625cda6f, UNI);
        _t("elysium", "ramsescl", 0x6F17dB548544a19162E82b20c67aBee99960a89a, RAMSES);
        _t("elysium", "aero", 0x4857DB576eE0e45F10525eC59527BfD10beeC60b, AERO);
    }

    function _t(string memory chain, string memory proto, address nfpm, uint8 kind) internal {
        targets.push(Target(chain, proto, nfpm, kind));
    }

    function test_protocolSmoke() public {
        if (!vm.envOr("PROTOCOL_SMOKE", false)) return;
        string memory only = vm.envOr("SMOKE_CHAIN", string(""));
        string memory proto = vm.envOr("SMOKE_PROTO", string(""));
        for (uint256 i; i < targets.length; i++) {
            if (bytes(only).length != 0 && keccak256(bytes(only)) != keccak256(bytes(targets[i].chain))) continue;
            if (bytes(proto).length != 0 && keccak256(bytes(proto)) != keccak256(bytes(targets[i].proto))) continue;
            _run(targets[i]);
        }
        assertEq(failures, 0, "protocol smoke failures (see logs)");
    }

    function _label(Target memory x) internal pure returns (string memory) {
        return string.concat(x.chain, "/", x.proto, " ", vm.toString(x.nfpm));
    }

    function _run(Target memory x) internal {
        string memory rpc = _rpc(x.chain);
        if (bytes(rpc).length == 0) {
            console.log(string.concat("SKIP ", _label(x), ": no RPC"));
            return;
        }
        vm.createSelectFork(rpc);
        t = x;
        try this.smokeOne() returns (string memory info) {
            console.log(string.concat("OK   ", _label(x), " ", info));
        } catch (bytes memory err) {
            failures++;
            console.log(string.concat("FAIL ", _label(x), ": ", _reason(err)));
        }
    }

    /// @dev External so a failing target reverts only itself.
    function smokeOne() external returns (string memory info) {
        require(msg.sender == address(this));
        adapter = _deployAdapter(t.kind);
        _deployRouter(makeAddr("rtWeth"));
        harness = new AdapterHarness();
        _register(t.nfpm, adapter, address(0));
        bytes4[7] memory sels = [
            AdapterHarness.mint.selector,
            AdapterHarness.increase.selector,
            AdapterHarness.decrease.selector,
            AdapterHarness.collect.selector,
            AdapterHarness.position.selector,
            AdapterHarness.pool.selector,
            AdapterHarness.poolState.selector
        ];
        for (uint256 i; i < sels.length; i++) {
            _registerModule(sels[i], address(harness));
        }
        string memory why = _pickPool();
        require(bytes(why).length == 0, why);
        return _exercise();
    }

    // ------------------------------------------------------------ pool pick

    /// @dev Scans recent positions for a live pool whose tokens `deal` can fund. Returns ""
    /// on success, else why nothing qualified.
    function _pickPool() internal returns (string memory) {
        uint256 supply;
        try IEnumerableNfpm(t.nfpm).totalSupply() returns (uint256 s) {
            supply = s;
        } catch {
            return "NFPM is not enumerable";
        }
        if (supply == 0) return "no positions";
        uint256 scanned;
        uint256 cap = vm.envOr("SMOKE_SCAN", uint256(150));
        uint256 n = supply < cap ? supply : cap;
        string memory last = "no candidate";
        for (uint256 i; i < n; i++) {
            uint256 id;
            try IEnumerableNfpm(t.nfpm).tokenByIndex(supply - 1 - i) returns (uint256 v) {
                id = v;
            } catch {
                return "tokenByIndex reverted";
            }
            scanned++;
            string memory why = _tryCandidate(id);
            if (bytes(why).length == 0) {
                sampleId = id;
                return "";
            }
            last = why;
        }
        return string.concat("no usable pool in ", vm.toString(scanned), " recent positions; last: ", last);
    }

    function _tryCandidate(uint256 id) internal returns (string memory) {
        Position memory p;
        try IAdapter(adapter).positionView(t.nfpm, id) returns (Position memory v) {
            p = v;
        } catch (bytes memory err) {
            return string.concat("positionView: ", _reason(err));
        }
        if (p.liquidity == 0) return "empty position";
        try router.execute(abi.encodeCall(AdapterHarness.pool, (t.nfpm, p.key))) returns (bytes memory r) {
            pool = abi.decode(r, (address));
        } catch (bytes memory err) {
            return string.concat("pool(key): ", _reason(err));
        }
        if (pool == address(0)) return "pool(key): none";
        if (!_dealable(p.key.token0) || !_dealable(p.key.token1)) return "token not dealable";
        key = p.key;
        return "";
    }

    function _dealable(address token) internal returns (bool) {
        try this.probeDeal{gas: 5_000_000}(token) {
            return false;
        } catch Error(string memory r) {
            return keccak256(bytes(r)) == keccak256("DEAL_OK");
        } catch {
            return false;
        }
    }

    function probeDeal(address token) external {
        uint256 a = _unit(token);
        deal(token, address(0xBEEF), a);
        require(IERC20(token).balanceOf(address(0xBEEF)) == a);
        revert("DEAL_OK"); // roll the probe back
    }

    // ------------------------------------------------------------ exercise

    int24 internal lo;
    int24 internal hi;
    int24 internal spacing;
    uint256 internal a0;
    uint256 internal a1;
    uint256 internal minted;

    function _exercise() internal returns (string memory info) {
        info = string.concat("pool ", vm.toString(pool), " sample #", vm.toString(sampleId));
        _range();
        _mint();
        _increaseDecreaseCollect();
        info = string.concat(info, " spacing ", vm.toString(int256(spacing)));
    }

    function _range() internal {
        (, int24 tick, int24 s) =
            abi.decode(router.execute(abi.encodeCall(AdapterHarness.poolState, (t.nfpm, key))), (uint160, int24, int24));
        spacing = s;
        int24 base = (tick / s) * s;
        if (base > tick) base -= s;
        lo = base - 50 * s;
        hi = base + 50 * s;
        if (lo < TickMath.MIN_TICK) lo = (TickMath.MIN_TICK / s) * s;
        if (hi > TickMath.MAX_TICK) hi = (TickMath.MAX_TICK / s) * s;
        a0 = _unit(key.token0);
        a1 = _unit(key.token1);
        deal(key.token0, address(router), a0 * 2);
        deal(key.token1, address(router), a1 * 2);
    }

    function _mint() internal {
        (uint256 id, uint128 liq,,) = abi.decode(
            router.execute(abi.encodeCall(AdapterHarness.mint, (t.nfpm, key, lo, hi, a0, a1))),
            (uint256, uint128, uint256, uint256)
        );
        require(liq > 0, "mint: no liquidity");
        require(IERC721(t.nfpm).ownerOf(id) == address(router), "mint: router not owner");
        minted = id;
        _checkPosition(id, lo, hi, liq);
        require(IERC20(key.token0).allowance(address(router), t.nfpm) == 0, "allowance0 left");
        require(IERC20(key.token1).allowance(address(router), t.nfpm) == 0, "allowance1 left");
    }

    function _increaseDecreaseCollect() internal {
        uint128 before = IAdapter(adapter).positionView(t.nfpm, minted).liquidity;
        (uint128 liq2,,) = abi.decode(
            router.execute(abi.encodeCall(AdapterHarness.increase, (t.nfpm, minted, a0, a1))),
            (uint128, uint256, uint256)
        );
        require(liq2 > 0, "increase: no liquidity");
        uint128 total = before + liq2;
        (uint256 d0, uint256 d1) = abi.decode(
            router.execute(abi.encodeCall(AdapterHarness.decrease, (t.nfpm, minted, total / 2))), (uint256, uint256)
        );
        (uint256 c0, uint256 c1) =
            abi.decode(router.execute(abi.encodeCall(AdapterHarness.collect, (t.nfpm, minted))), (uint256, uint256));
        require(c0 >= d0 && c1 >= d1 && c0 + c1 > 0, "collect short of decrease");
        require(
            IAdapter(adapter).positionView(t.nfpm, minted).liquidity == total - total / 2, "liquidity after decrease"
        );
    }

    function _checkPosition(uint256 id, int24 lo_, int24 hi_, uint128 liq) internal {
        Position memory viaDelegate =
            abi.decode(router.execute(abi.encodeCall(AdapterHarness.position, (t.nfpm, id))), (Position));
        Position memory viaView = IAdapter(adapter).positionView(t.nfpm, id);
        require(keccak256(abi.encode(viaView)) == keccak256(abi.encode(viaDelegate)), "positionView != position");
        require(viaView.liquidity == liq, "position liquidity");
        require(viaView.tickLower == lo_ && viaView.tickUpper == hi_, "position ticks");
        require(viaView.key.token0 == key.token0 && viaView.key.token1 == key.token1, "position tokens");
        require(viaView.key.fee == key.fee && viaView.key.tickSpacing == key.tickSpacing, "position fee/spacing");
        require(viaView.key.deployer == key.deployer, "position deployer");
    }

    // ------------------------------------------------------------ helpers

    function _deployAdapter(uint8 kind) internal returns (address) {
        if (kind == UNI) return address(new UniV3Adapter());
        if (kind == ALGEBRA_V1) return address(new AlgebraV1Adapter());
        if (kind == AERO) return address(new AerodromeAdapter());
        if (kind == RAMSES) return address(new RamsesV3Adapter(address(0)));
        return address(new AlgebraIntegralAdapter());
    }

    /// @dev 1000 whole tokens (no swaps run, so the value does not matter).
    function _unit(address token) internal view returns (uint256) {
        (bool ok, bytes memory r) = token.staticcall{gas: 100_000}(abi.encodeWithSignature("decimals()"));
        uint256 dec = ok && r.length >= 32 ? abi.decode(r, (uint8)) : 18;
        return 1000 * 10 ** dec;
    }

    function _rpc(string memory chain) internal view returns (string memory) {
        bytes32 h = keccak256(bytes(chain));
        if (h == keccak256("eth")) return vm.envOr("ETH_RPC_URL", string("https://ethereum-rpc.publicnode.com"));
        if (h == keccak256("polygon")) {
            return vm.envOr("POLYGON_RPC_URL", string("https://polygon-bor-rpc.publicnode.com"));
        }
        if (h == keccak256("arbitrum")) return vm.envOr("ARBITRUM_RPC_URL", string("https://arb1.arbitrum.io/rpc"));
        if (h == keccak256("bsc")) return vm.envOr("BSC_RPC_URL", string("https://bsc-rpc.publicnode.com"));
        if (h == keccak256("optimism")) return vm.envOr("OP_RPC_URL", string("https://mainnet.optimism.io"));
        if (h == keccak256("base")) return vm.envOr("BASE_RPC_URL", string("https://mainnet.base.org"));
        if (h == keccak256("avax")) {
            return vm.envOr("AVALANCHE_RPC_URL", string("https://api.avax.network/ext/bc/C/rpc"));
        }
        if (h == keccak256("hyperevm")) return vm.envOr("HYPEREVM_RPC_URL", string("https://rpc.hyperlend.finance"));
        if (h == keccak256("robinhood")) {
            return vm.envOr("ROBINHOOD_RPC_URL", string("https://rpc.mainnet.chain.robinhood.com"));
        }
        if (h == keccak256("elysium")) return vm.envOr("ELYSIUM_RPC_URL", string("https://rpc.elysium.kinetiq.xyz"));
        if (h == keccak256("arc")) return vm.envOr("ARC_RPC_URL", string(""));
        return "";
    }

    function _reason(bytes memory err) internal pure returns (string memory) {
        if (err.length >= 4 && bytes4(err) == 0x08c379a0) {
            bytes memory body = new bytes(err.length - 4);
            for (uint256 i; i < body.length; i++) {
                body[i] = err[i + 4];
            }
            return abi.decode(body, (string));
        }
        if (err.length >= 4) return string.concat("custom error ", vm.toString(err));
        return string.concat("raw ", vm.toString(err));
    }
}
