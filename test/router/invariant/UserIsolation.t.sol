// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.0;

import {console} from "forge-std/console.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC721/IERC721.sol";
import {V3UtilsRouter} from "../../../src/router/V3UtilsRouter.sol";
import {RouterStorage} from "../../../src/router/RouterStorage.sol";
import {ICoreMint} from "../../../src/router/interfaces/ICoreMint.sol";
import {ICoreModify} from "../../../src/router/interfaces/ICoreModify.sol";
import {OrderValidator} from "../../../src/router/validator/OrderValidator.sol";
import {OrderV6} from "../../../src/router/order/OrderV6.sol";
import {
    AutoAction,
    PoolKey,
    MintParams,
    IncreaseParams,
    DecreaseParams,
    InputTokenParams,
    SwapParams,
    SwapAndMintParams,
    SwapAndIncreaseParams,
    DecreaseAndSwapParams,
    AdjustRangeParams,
    CompoundParams,
    HarvestParams
} from "../../../src/router/RouterTypes.sol";
import {AeroFarmBase, ITestGauge, ITestPool, ITestAeroNfpm} from "../farms/AeroFarmBase.sol";
import {OrderV6Builder} from "../order/OrderV6Builder.sol";
import {MockSwapRouter} from "../mocks/MockSwapRouter.sol";

/// @dev An ERC20 the attacker brings into a flow: real balances, plus an armed call it makes (ignoring the result) on
/// every `approve`, `transfer` and `transferFrom`, so attacker-chosen code runs inside the router's flow.
contract HookToken {
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;
    uint8 public constant decimals = 18;
    address public target;
    bytes public data;

    function arm(address target_, bytes calldata data_) external {
        target = target_;
        data = data_;
    }

    function mint(address to, uint256 amount) external {
        balanceOf[to] += amount;
    }

    /// @dev Makes `data` call on `target`, ignoring the result: a mid-flow call that must not abort the flow.
    function poke(address target_, bytes calldata data_) external {
        (bool ok,) = target_.call(data_);
        ok;
    }

    function approve(address spender, uint256 amount) external returns (bool) {
        allowance[msg.sender][spender] = amount;
        _hook();
        return true;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        _move(msg.sender, to, amount);
        _hook();
        return true;
    }

    function transferFrom(address from, address to, uint256 amount) external returns (bool) {
        uint256 a = allowance[from][msg.sender];
        require(a >= amount, "allowance");
        if (a != type(uint256).max) allowance[from][msg.sender] = a - amount;
        _move(from, to, amount);
        _hook();
        return true;
    }

    function _move(address from, address to, uint256 amount) private {
        require(balanceOf[from] >= amount, "balance");
        balanceOf[from] -= amount;
        balanceOf[to] += amount;
    }

    function _hook() private {
        if (target == address(0)) return;
        (bool ok,) = target.call(data);
        ok;
    }
}

interface ITestSafeTransfer {
    function safeTransferFrom(address from, address to, uint256 tokenId, bytes calldata data) external;
}

/// @dev The fuzzed actors. An attacker calls every public path of the router with arbitrary params, and controls the
/// swap router (`MockSwapRouter`, whose `swapAtAndCall` makes a call of the attacker's choice mid-flow) and a hook
/// token. An honest operator runs signed orders for the automation victim. Every call snapshots the users it must
/// not touch and counts a violation when any of their balances, positions, farm earnings or order state got worse.
contract IsolationHandler is OrderV6Builder {
    struct PosSnap {
        uint256 id;
        uint8 loc; // 0 gone, 1 wallet, 2 staked
        uint128 liq;
        uint128 owed0;
        uint128 owed1;
        uint256 earned;
        uint256 root;
        uint32 seq;
    }

    struct Snap {
        address who;
        uint256[4] bal; // WETH, USDC, AERO, native
        uint256 minNonce;
        PosSnap[] pos;
    }

    V3UtilsRouter internal immutable router;
    MockSwapRouter internal immutable swapper;
    HookToken internal immutable hook;
    address internal immutable nfpm;
    address internal immutable gauge;
    address internal immutable pool;
    int24 internal immutable ts;
    address internal immutable weth;
    address internal immutable usdc;
    address internal immutable aero;
    address internal immutable operator;

    address internal immutable attacker;
    address internal immutable walletVictim;
    address internal immutable autoVictim;
    uint256 internal immutable autoKey;

    uint256[] internal walletIds;
    uint256[] internal autoIds;
    uint256[] internal attackerIds;

    uint256 public violations;
    string public lastViolation;
    uint256 internal nonce;
    mapping(string => uint256) public tries;
    mapping(string => uint256) public wins;
    string[] internal names;

    constructor(
        V3UtilsRouter router_,
        MockSwapRouter swapper_,
        HookToken hook_,
        address[10] memory a, // nfpm, gauge, pool, weth, usdc, aero, operator, attacker, walletVictim, autoVictim
        int24 ts_,
        uint256 autoKey_,
        uint256[] memory walletIds_,
        uint256[] memory autoIds_,
        uint256[] memory attackerIds_
    ) {
        router = router_;
        swapper = swapper_;
        hook = hook_;
        (nfpm, gauge, pool, weth, usdc, aero, operator) = (a[0], a[1], a[2], a[3], a[4], a[5], a[6]);
        (attacker, walletVictim, autoVictim) = (a[7], a[8], a[9]);
        ts = ts_;
        autoKey = autoKey_;
        walletIds = walletIds_;
        autoIds = autoIds_;
        attackerIds = attackerIds_;
        string[11] memory n = [
            "decrease",
            "adjust",
            "compound",
            "harvest",
            "increase",
            "mint",
            "raw",
            "direct",
            "operator",
            "transfer",
            "victimTransfer"
        ];
        for (uint256 i; i < 11; ++i) {
            names.push(n[i]);
        }
    }

    // ------------------------------------------------------------------ attacker: execute flows

    function attackDecrease(uint256 idSeed, uint128 liq, uint256 swapSeed, uint8 destSeed, uint64 fee) external {
        DecreaseAndSwapParams memory p;
        p.nfpm = nfpm;
        p.tokenId = _pickId(idSeed);
        p.decrease = DecreaseParams({
            liquidity: liq % 2 == 0 ? type(uint128).max : liq, amount0Min: 0, amount1Min: 0, deadline: block.timestamp
        });
        p.swaps = _steps(swapSeed);
        p.destToken = _token(destSeed);
        p.protocolFeeX64 = fee % 4 == 0 ? fee % (1 << 62) : 0;
        _attack("decrease", abi.encodeCall(ICoreModify.decreaseAndSwap, (p)), 0);
    }

    function attackAdjust(uint256 idSeed, uint8 half, bool compoundFees, uint256 swapSeed) external {
        AdjustRangeParams memory p;
        p.nfpm = nfpm;
        p.tokenId = _pickId(idSeed);
        p.swaps = _steps(swapSeed);
        (int24 lower, int24 upper) = _range(int24(uint24(half % 12) + 1));
        p.mint = MintParams({tickLower: lower, tickUpper: upper, minLiquidity: 0, deadline: block.timestamp});
        p.compoundFees = compoundFees;
        bytes memory ret = _attack("adjust", abi.encodeCall(ICoreModify.adjustRange, (p)), 0);
        if (ret.length != 0) attackerIds.push(abi.decode(ret, (uint256)));
    }

    function attackCompound(uint256 idSeed, uint256 swapSeed) external {
        CompoundParams memory p;
        p.nfpm = nfpm;
        p.tokenId = _pickId(idSeed);
        p.swaps = _steps(swapSeed);
        p.increase = IncreaseParams({minLiquidity: 0, deadline: block.timestamp});
        _attack("compound", abi.encodeCall(ICoreModify.compound, (p)), 0);
    }

    function attackHarvest(uint256 idSeed, uint8 destSeed, uint256 swapSeed) external {
        HarvestParams memory p;
        p.nfpm = nfpm;
        p.tokenId = _pickId(idSeed);
        p.swaps = _steps(swapSeed);
        p.destToken = _token(destSeed);
        _attack("harvest", abi.encodeCall(ICoreModify.harvest, (p)), 0);
    }

    function attackIncrease(uint256 idSeed, uint256 a0, uint256 a1, bool useHook, uint256 menuSeed, uint256 swapSeed)
        external
    {
        SwapAndIncreaseParams memory p;
        p.nfpm = nfpm;
        p.tokenId = _pickId(idSeed);
        p.increase = IncreaseParams({minLiquidity: 0, deadline: block.timestamp});
        p.inputTokens = _inputs(a0, a1, useHook, menuSeed);
        p.swaps = _steps(swapSeed);
        _attack("increase", abi.encodeCall(ICoreMint.swapAndIncrease, (p)), 0);
    }

    function attackMint(
        bool stake,
        uint256 a0,
        uint256 a1,
        bool useHook,
        uint256 menuSeed,
        uint256 swapSeed,
        uint256 value
    ) external {
        SwapAndMintParams memory p;
        p.nfpm = nfpm;
        p.key = PoolKey({token0: weth, token1: usdc, fee: 0, tickSpacing: ts, deployer: address(0)});
        (int24 lower, int24 upper) = _range(10);
        p.mint = MintParams({tickLower: lower, tickUpper: upper, minLiquidity: 0, deadline: block.timestamp});
        p.inputTokens = _inputs(a0, a1, useHook, menuSeed);
        p.swaps = _steps(swapSeed);
        p.stake = stake;
        bytes memory ret =
            _attack("mint", abi.encodeCall(ICoreMint.swapAndMint, (p)), value % 4 == 0 ? value % 0.1 ether : 0);
        if (ret.length != 0) attackerIds.push(abi.decode(ret, (uint256)));
    }

    /// @dev The attacker sends one of its NFTs to the router with a flow that names it or any other position.
    function attackTransfer(uint256 idSeed, uint256 otherSeed, bool other, uint8 kind, uint256 swapSeed) external {
        uint256 id = attackerIds[uint256(keccak256(abi.encode(idSeed))) % attackerIds.length];
        bytes memory data = _transferData(other ? _pickId(otherSeed) : id, kind, _steps(swapSeed));
        Snap[] memory before = _snapAll();
        tries["transfer"]++;
        vm.prank(attacker);
        try ITestSafeTransfer(nfpm).safeTransferFrom(attacker, address(router), id, data) {
            wins["transfer"]++;
        } catch {}
        _compareAll("transfer", before);
    }

    /// @dev The wallet victim sends its own NFT, swapping through the attacker's swap router: it gets the NFT back and
    /// nobody else loses.
    function victimTransfer(uint256 idSeed, uint8 kind, uint256 swapSeed) external {
        uint256 id = walletIds[idSeed % walletIds.length];
        // harvest or compound: the victim keeps its liquidity for later calls
        bytes memory data = _transferData(id, 2 + kind % 2, _steps(swapSeed));
        Snap[] memory before = new Snap[](2);
        before[0] = _snap(autoVictim, autoIds);
        before[1] = _snap(attacker, attackerIds);
        tries["victimTransfer"]++;
        vm.prank(walletVictim);
        try ITestSafeTransfer(nfpm).safeTransferFrom(walletVictim, address(router), id, data) {
            wins["victimTransfer"]++;
        } catch {}
        if (IERC721(nfpm).ownerOf(id) != walletVictim) _violation("victimTransfer", "position", walletVictim, id);
        // the attacker may only gain; its own mid-flow calls can cost it nothing here
        _compareAll("victimTransfer", before);
    }

    function _transferData(uint256 id, uint8 kind, SwapParams[] memory swaps) internal view returns (bytes memory) {
        kind %= 4;
        if (kind == 0) {
            DecreaseAndSwapParams memory p;
            p.nfpm = nfpm;
            p.tokenId = id;
            p.decrease = DecreaseParams(1e6, 0, 0, block.timestamp);
            p.swaps = swaps;
            p.destToken = weth;
            return abi.encodeCall(ICoreModify.decreaseAndSwap, (p));
        }
        if (kind == 1) {
            AdjustRangeParams memory p;
            p.nfpm = nfpm;
            p.tokenId = id;
            p.swaps = swaps;
            (int24 lower, int24 upper) = _range(8);
            p.mint = MintParams(lower, upper, 0, block.timestamp);
            return abi.encodeCall(ICoreModify.adjustRange, (p));
        }
        if (kind == 2) {
            HarvestParams memory p;
            p.nfpm = nfpm;
            p.tokenId = id;
            p.swaps = swaps;
            return abi.encodeCall(ICoreModify.harvest, (p));
        }
        CompoundParams memory c;
        c.nfpm = nfpm;
        c.tokenId = id;
        c.swaps = swaps;
        c.increase = IncreaseParams(0, block.timestamp);
        return abi.encodeCall(ICoreModify.compound, (c));
    }

    /// @dev A registered (or random) selector with arbitrary calldata.
    function attackRaw(uint8 selSeed, bytes calldata junk) external {
        bytes4[7] memory sels = [
            ICoreModify.decreaseAndSwap.selector,
            ICoreModify.adjustRange.selector,
            ICoreModify.compound.selector,
            ICoreModify.harvest.selector,
            ICoreMint.swapAndMint.selector,
            ICoreMint.swapAndIncrease.selector,
            bytes4(keccak256(junk))
        ];
        _attack("raw", abi.encodePacked(sels[selSeed % 7], junk), 0);
    }

    /// @dev The router's other public functions, called by the attacker directly.
    function attackDirect(uint8 kind, uint256 seed) external {
        address target = address(router);
        bytes memory data;
        kind %= 7;
        if (kind == 0) {
            target = nfpm;
            data = abi.encodeWithSignature(
                "safeTransferFrom(address,address,uint256)", attacker, address(router), attackerIds[0]
            );
        } else if (kind == 1) {
            data = abi.encodeCall(
                V3UtilsRouter.executeAutomation, (autoVictim, nfpm, autoIds[0], uint8(seed % 4), "", "", "")
            );
        } else if (kind == 2) {
            data = abi.encodeCall(V3UtilsRouter.cancelOrder, (bytes32(seed), ""));
        } else if (kind == 3) {
            data = abi.encodeWithSignature("invalidateNonces(uint256)", seed);
        } else if (kind == 4) {
            data = abi.encodeCall(V3UtilsRouter.onERC721Received, (attacker, walletVictim, walletIds[0], ""));
        } else if (kind == 5) {
            data = abi.encodeCall(V3UtilsRouter.withdrawERC20, (IERC20(usdc), attacker));
        } else {
            (target, data) = _menu(seed);
        }
        Snap[] memory before = _snapAll();
        tries["direct"]++;
        vm.prank(attacker);
        (bool ok,) = target.call(data);
        if (ok) wins["direct"]++;
        _compareAll("direct", before);
    }

    // ------------------------------------------------------------------ operator: honest signed runs

    /// @dev The operator runs a signed order of the automation victim on one of its positions; nobody else may lose.
    function operatorRun(uint8 kindSeed, uint256 posSeed) external {
        uint256 id = autoIds[posSeed % autoIds.length];
        uint8 kind = kindSeed % 4;
        bytes memory data;
        AutoAction action;
        OrderV6 memory o;
        if (kind == 0) {
            DecreaseAndSwapParams memory p;
            p.nfpm = nfpm;
            p.tokenId = id;
            p.decrease = DecreaseParams(type(uint128).max, 0, 0, block.timestamp);
            p.destToken = weth;
            (action, data, o) = (AutoAction.AUTO_EXIT, abi.encode(p), _exitOrder(nfpm, id, weth, true));
        } else if (kind == 1) {
            CompoundParams memory p;
            p.nfpm = nfpm;
            p.tokenId = id;
            p.increase = IncreaseParams(0, block.timestamp);
            (action, data, o) = (AutoAction.AUTO_COMPOUND, abi.encode(p), _compoundOrder(nfpm, id));
        } else if (kind == 2) {
            HarvestParams memory p;
            p.nfpm = nfpm;
            p.tokenId = id;
            p.destToken = aero;
            (action, data, o) = (AutoAction.AUTO_HARVEST, abi.encode(p), _harvestOrder(nfpm, id, aero, true));
        } else {
            AdjustRangeParams memory p;
            p.nfpm = nfpm;
            p.tokenId = id;
            (int24 lower, int24 upper) = _range(5);
            p.mint = MintParams(lower, upper, 0, block.timestamp);
            o = _rebalanceOrder(nfpm, id, true);
            uint32 width = uint32(uint24(upper - lower));
            o.config.rebalanceConfig.rebalanceAction.tickOffsetGteAction.tickLowerOffset = width / 2;
            o.config.rebalanceConfig.rebalanceAction.tickOffsetGteAction.tickUpperOffset = width - width / 2;
            o.config.rebalanceConfig.rebalanceAction.tickOffsetLteAction.tickLowerOffset = width / 2;
            o.config.rebalanceConfig.rebalanceAction.tickOffsetLteAction.tickUpperOffset = width - width / 2;
            (action, data) = (AutoAction.AUTO_ADJUST, abi.encode(p));
        }
        o.nonce = ++nonce;
        (bytes memory order, bytes memory sig) = _signV6(router, autoKey, o);

        Snap[] memory before = new Snap[](2);
        before[0] = _snap(walletVictim, walletIds);
        before[1] = _snap(attacker, attackerIds);
        tries["operator"]++;
        vm.prank(operator);
        try router.executeAutomation(autoVictim, nfpm, id, uint8(action), data, order, sig) returns (bytes memory ret) {
            wins["operator"]++;
            if (action == AutoAction.AUTO_ADJUST) autoIds.push(abi.decode(ret, (uint256)));
        } catch {}
        _compareAll("operator", before);
    }

    // ------------------------------------------------------------------ reporting

    function summary() external view returns (string memory s) {
        for (uint256 i; i < names.length; ++i) {
            s = string.concat(
                s,
                names[i],
                " ",
                vm.toString(wins[names[i]]),
                "/",
                vm.toString(tries[names[i]]),
                i + 1 < names.length ? ", " : ""
            );
        }
    }

    // ------------------------------------------------------------------ internals

    function _attack(string memory what, bytes memory data, uint256 value) internal returns (bytes memory out) {
        Snap[] memory before = _snapAll();
        tries[what]++;
        vm.prank(attacker);
        try router.execute{value: value}(data) returns (bytes memory ret) {
            wins[what]++;
            out = ret;
        } catch {}
        _compareAll(what, before);
    }

    /// @dev A victim's position, the attacker's own (so flows run deep and mid-flow calls fire), or a random id.
    function _pickId(uint256 seed) internal view returns (uint256) {
        // Hashed: the fuzzer's dictionary seeds (ids, addresses, edge values) are far from uniform.
        seed = uint256(keccak256(abi.encode(seed)));
        uint256 k = seed % 10;
        seed /= 10;
        if (k < 2) return walletIds[seed % walletIds.length];
        if (k < 4) return autoIds[seed % autoIds.length];
        if (k < 9) return attackerIds[seed % attackerIds.length];
        return seed;
    }

    /// @dev Mostly the pool's tokens, sometimes the reward token, native or the hook token.
    function _token(uint256 seed) internal view returns (address) {
        address[8] memory t =
            [weth, weth, weth, usdc, usdc, usdc, aero, (seed >> 3) % 2 == 0 ? address(0) : address(hook)];
        return t[seed % 8];
    }

    function _inputs(uint256 a0, uint256 a1, bool useHook, uint256 menuSeed)
        internal
        returns (InputTokenParams[] memory inputs)
    {
        if (useHook) {
            (address t, bytes memory d) = _menu(menuSeed);
            hook.arm(t, d);
            inputs = new InputTokenParams[](2);
            inputs[0] = InputTokenParams(address(hook), a0 % 1e24);
            inputs[1] = InputTokenParams(usdc, 1e6 + a1 % 2_000e6);
        } else {
            hook.arm(address(0), "");
            inputs = new InputTokenParams[](2);
            inputs[0] = InputTokenParams(weth, 1e12 + a0 % 1 ether);
            inputs[1] = InputTokenParams(usdc, 1e6 + a1 % 2_000e6);
        }
    }

    function _steps(uint256 seed) internal view returns (SwapParams[] memory s) {
        s = new SwapParams[](seed % 3);
        for (uint256 i; i < s.length; ++i) {
            s[i] = _step(uint256(keccak256(abi.encode(seed, i))));
        }
    }

    function _step(uint256 r) internal view returns (SwapParams memory p) {
        p.tokenIn = _token(r);
        p.tokenOut = _token(r >> 8);
        if (p.tokenOut == p.tokenIn) p.tokenOut = p.tokenIn == weth ? usdc : weth;
        uint256[4] memory amounts = [uint256(0), 0, 1, 1e6];
        p.amountIn = amounts[(r >> 16) % 4];
        uint256 kind = (r >> 24) % 8;
        (uint256 num, uint256 den) = _price(p.tokenIn, p.tokenOut);
        if (kind < 3) {
            // A fill between half and the full price.
            p.swapData =
                abi.encodeCall(MockSwapRouter.swapAt, (p.tokenIn, p.tokenOut, num * (2 + (r >> 32) % 3), den * 4));
        } else if (kind < 6) {
            (address t, bytes memory d) = _menu(r >> 48);
            // Through the hook the mid-flow call's failure is ignored, so the flow goes on after it.
            if (kind != 3) (t, d) = (address(hook), abi.encodeCall(HookToken.poke, (t, d)));
            p.swapData = abi.encodeCall(MockSwapRouter.swapAtAndCall, (p.tokenIn, p.tokenOut, num, den, t, d));
        } else if (kind == 7) {
            p.swapData = abi.encodeCall(MockSwapRouter.fail, ());
        }
    }

    /// @dev Rough `tokenOut` per `tokenIn` in base units, so a swap's output fits what the swapper holds.
    function _price(address tokenIn, address tokenOut) internal view returns (uint256 num, uint256 den) {
        (num, den) = (_usdPerUnit(tokenIn), _usdPerUnit(tokenOut));
    }

    /// @dev USD per base unit, scaled by 1e18: WETH ~3000, AERO ~1, USDC 1 (6 decimals).
    function _usdPerUnit(address token) internal view returns (uint256) {
        if (token == weth) return 3000;
        if (token == usdc) return 1e12;
        return 1;
    }

    /// @dev A call the attacker's code makes mid-flow (as the swap router or the hook token) against the victims.
    function _menu(uint256 r) internal view returns (address target, bytes memory data) {
        uint256 w = walletIds[r % walletIds.length];
        uint256 s = autoIds[(r >> 8) % autoIds.length];
        uint256[] memory ids = new uint256[](1);
        ids[0] = s;
        uint256 k = (r >> 16) % 10;
        if (k == 0) return (nfpm, abi.encodeCall(IERC721.transferFrom, (walletVictim, attacker, w)));
        if (k == 1) {
            return (nfpm, abi.encodeWithSignature("safeTransferFrom(address,address,uint256)", walletVictim, router, w));
        }
        if (k == 2) {
            DecreaseAndSwapParams memory p;
            p.nfpm = nfpm;
            p.tokenId = w;
            p.decrease = DecreaseParams(type(uint128).max, 0, 0, block.timestamp);
            p.destToken = weth;
            return (
                address(router),
                abi.encodeCall(V3UtilsRouter.execute, (abi.encodeCall(ICoreModify.decreaseAndSwap, (p))))
            );
        }
        if (k == 3) return (gauge, abi.encodeCall(ITestGauge.withdraw, (s)));
        if (k == 4) return (gauge, abi.encodeCall(ITestGauge.withdrawFrom, (s, autoVictim)));
        if (k == 5) return (gauge, abi.encodeCall(ITestGauge.claimEmissions, (autoVictim, attacker, ids)));
        if (k == 6) return (usdc, abi.encodeCall(IERC20.transferFrom, (walletVictim, attacker, 1e6)));
        if (k == 9) {
            // the attacker's own NFT, sent mid-flow with a flow on the victim's
            bytes memory d = _transferData(w, uint8(r >> 24), new SwapParams[](0));
            return
                (
                    nfpm,
                    abi.encodeCall(ITestSafeTransfer.safeTransferFrom, (attacker, address(router), attackerIds[0], d))
                );
        }
        if (k == 7) return (address(router), abi.encodeCall(V3UtilsRouter.withdrawERC20, (IERC20(weth), attacker)));
        return (address(router), abi.encodeCall(V3UtilsRouter.executeAutomation, (autoVictim, nfpm, s, 1, "", "", "")));
    }

    function _range(int24 half) internal view returns (int24 lower, int24 upper) {
        (, int24 tick,,,,) = ITestPool(pool).slot0();
        int24 base = (tick / ts) * ts;
        (lower, upper) = (base - half * ts, base + half * ts);
    }

    // ------------------------------------------------------------------ snapshots

    function _snapAll() internal view returns (Snap[] memory s) {
        s = new Snap[](2);
        s[0] = _snap(walletVictim, walletIds);
        s[1] = _snap(autoVictim, autoIds);
    }

    function _snap(address who, uint256[] storage ids) internal view returns (Snap memory s) {
        s.who = who;
        s.bal = [IERC20(weth).balanceOf(who), IERC20(usdc).balanceOf(who), IERC20(aero).balanceOf(who), who.balance];
        s.minNonce = router.minNonce(who);
        s.pos = new PosSnap[](ids.length);
        for (uint256 i; i < ids.length; ++i) {
            s.pos[i] = _posSnap(who, ids[i]);
        }
    }

    function _posSnap(address who, uint256 id) internal view returns (PosSnap memory p) {
        p.id = id;
        try IERC721(nfpm).ownerOf(id) returns (address owner) {
            if (owner == who) p.loc = 1;
            else if (owner == gauge && ITestGauge(gauge).stakedContains(who, id)) p.loc = 2;
        } catch {}
        (bool ok, bytes memory r) = nfpm.staticcall(abi.encodeCall(ITestAeroNfpm.positions, (id)));
        if (ok && r.length >= 384) {
            uint256[12] memory w = abi.decode(r, (uint256[12]));
            (p.liq, p.owed0, p.owed1) = (uint128(w[7]), uint128(w[10]), uint128(w[11]));
        }
        if (p.loc == 2) {
            uint256[] memory one = new uint256[](1);
            one[0] = id;
            p.earned = ITestGauge(gauge).earned(who, one);
        }
        (p.root, p.seq) = router.lineage(who, nfpm, id);
    }

    function _compareAll(string memory what, Snap[] memory before) internal {
        for (uint256 i; i < before.length; ++i) {
            Snap memory b = before[i];
            address who = b.who;
            Snap memory a = _snap(who, who == walletVictim ? walletIds : who == autoVictim ? autoIds : attackerIds);
            string[4] memory tok = ["WETH", "USDC", "AERO", "native"];
            for (uint256 j; j < 4; ++j) {
                if (a.bal[j] < b.bal[j]) _violation(what, string.concat(tok[j], " balance"), who, 0);
            }
            if (a.minNonce != b.minNonce) _violation(what, "minNonce", who, 0);
            for (uint256 j; j < b.pos.length; ++j) {
                PosSnap memory x = b.pos[j];
                PosSnap memory y = a.pos[j];
                if (y.loc != x.loc) _violation(what, "position moved", who, x.id);
                if (y.liq < x.liq) _violation(what, "liquidity", who, x.id);
                if (y.owed0 < x.owed0 || y.owed1 < x.owed1) _violation(what, "tokensOwed", who, x.id);
                if (y.earned < x.earned) _violation(what, "farm earnings", who, x.id);
                if (y.root != x.root || y.seq != x.seq) _violation(what, "lineage", who, x.id);
            }
        }
    }

    function _violation(string memory what, string memory field, address who, uint256 id) internal {
        violations++;
        lastViolation = string.concat(what, ": ", field, " of ", vm.toString(who), " position ", vm.toString(id));
    }
}

/// @notice Invariant suite: no caller of the router's public paths, and no honest operator run, can reduce what
/// another user holds (tokens, positions, liquidity, owed fees, farm earnings, order state), even with the attacker in
/// control of the swap router and a token that runs code mid-flow; and every call leaves the router's per-call state
/// cleared and the router holding nothing. Base fork (new Aero, gauge A); run with `FOUNDRY_EVM_VERSION=cancun`.
contract UserIsolationInvariantTest is AeroFarmBase {
    IsolationHandler internal handler;
    HookToken internal hook;

    address internal walletVictim = makeAddr("isoWalletVictim");
    address internal autoVictim;
    uint256 internal autoKey;
    address internal isoAttacker = makeAddr("isoAttacker");

    function setUp() public {
        _setUpAero(false);
        (autoVictim, autoKey) = makeAddrAndKey("isoAutoVictim");
        address validator = address(new OrderValidator(18446744073709551));
        vm.prank(routerAdmin);
        router.setOrderValidator(validator);
        hook = new HookToken();

        address[3] memory actors = [walletVictim, autoVictim, isoAttacker];
        for (uint256 i; i < 3; ++i) {
            _grantAll(actors[i]);
        }
        uint256[] memory walletIds = new uint256[](1);
        walletIds[0] = _mintFor(walletVictim, false);
        uint256[] memory autoIds = new uint256[](2);
        autoIds[0] = _mintFor(autoVictim, true);
        autoIds[1] = _mintFor(autoVictim, false);
        uint256[] memory attackerIds = new uint256[](2);
        attackerIds[0] = _mintFor(isoAttacker, false);
        attackerIds[1] = _mintFor(isoAttacker, true);
        _pastPenalty(GAUGE_A);

        for (uint256 i; i < 3; ++i) {
            deal(WETH, actors[i], 50 ether);
            deal(USDC_BASE, actors[i], 100_000e6);
            deal(AERO, actors[i], 10_000e18);
            vm.deal(actors[i], 10 ether);
        }
        hook.mint(isoAttacker, 1e30);
        vm.prank(isoAttacker);
        hook.approve(address(router), type(uint256).max);
        // the attacker's mid-flow code may send its NFTs
        vm.startPrank(isoAttacker);
        IERC721(NFPM).setApprovalForAll(address(swapper), true);
        IERC721(NFPM).setApprovalForAll(address(hook), true);
        vm.stopPrank();
        deal(WETH, address(swapper), 10_000 ether);
        deal(USDC_BASE, address(swapper), 10_000_000e6);
        deal(AERO, address(swapper), 10_000_000e18);

        handler = new IsolationHandler(
            router,
            swapper,
            hook,
            [NFPM, GAUGE_A, POOL_A, WETH, USDC_BASE, AERO, routerOperator, isoAttacker, walletVictim, autoVictim],
            TS_A,
            autoKey,
            walletIds,
            autoIds,
            attackerIds
        );
        vm.deal(address(handler), 10 ether);

        bytes4[] memory sels = new bytes4[](11);
        sels[0] = IsolationHandler.attackDecrease.selector;
        sels[1] = IsolationHandler.attackAdjust.selector;
        sels[2] = IsolationHandler.attackCompound.selector;
        sels[3] = IsolationHandler.attackHarvest.selector;
        sels[4] = IsolationHandler.attackIncrease.selector;
        sels[5] = IsolationHandler.attackMint.selector;
        sels[6] = IsolationHandler.attackRaw.selector;
        sels[7] = IsolationHandler.attackDirect.selector;
        sels[8] = IsolationHandler.operatorRun.selector;
        sels[9] = IsolationHandler.attackTransfer.selector;
        sels[10] = IsolationHandler.victimTransfer.selector;
        targetSelector(FuzzSelector({addr: address(handler), selectors: sels}));
        targetContract(address(handler));
    }

    /// @dev Every standing approval a user of both manual and automated flows grants the router.
    function _grantAll(address who) internal {
        vm.startPrank(who);
        IERC721(NFPM).setApprovalForAll(address(router), true);
        ITestGauge(GAUGE_A).setApprovalForAll(address(router), true);
        ITestGauge(GAUGE_A).approveForClaim(address(router), true);
        IERC20(WETH).approve(address(router), type(uint256).max);
        IERC20(USDC_BASE).approve(address(router), type(uint256).max);
        IERC20(AERO).approve(address(router), type(uint256).max);
        vm.stopPrank();
    }

    function _mintFor(address who, bool stake) internal returns (uint256 tokenId) {
        deal(WETH, who, 1 ether);
        deal(USDC_BASE, who, 2_500e6);
        SwapAndMintParams memory p;
        p.nfpm = NFPM;
        p.key = _key(WETH, USDC_BASE, TS_A);
        (int24 lower, int24 upper) = _range(POOL_A, TS_A, 10);
        p.mint = MintParams({tickLower: lower, tickUpper: upper, minLiquidity: 0, deadline: block.timestamp});
        p.inputTokens = new InputTokenParams[](2);
        p.inputTokens[0] = InputTokenParams(WETH, 1 ether);
        p.inputTokens[1] = InputTokenParams(USDC_BASE, 2_500e6);
        p.stake = stake;
        tokenId = _mint(who, p);
    }

    /// forge-config: default.invariant.runs = 16
    /// forge-config: default.invariant.depth = 40
    function invariant_userIsolation() public view {
        assertEq(handler.violations(), 0, handler.lastViolation());

        // per-call flow state (RouterStorage offsets as `forge inspect` lays them out)
        uint256 base = uint256(RouterStorage.SLOT);
        assertEq(uint256(vm.load(address(router), bytes32(base + 8))) >> 8, 0, "automationAccount");
        assertEq(vm.load(address(router), bytes32(base + 9)), bytes32(0), "automationTarget");
        assertEq(vm.load(address(router), bytes32(base + 10)), bytes32(0), "expectedNft");
        assertEq(vm.load(address(router), bytes32(base + 12)), bytes32(0), "mintedTokenId");
        assertEq(vm.load(address(router), bytes32(base + 14)), bytes32(0), "mintedFromNfpm");
        assertEq(vm.load(address(router), bytes32(base + 15)), bytes32(0), "mintedFromTokenId");
        assertEq(vm.load(address(router), bytes32(base + 16)), bytes32(0), "delivered");

        // the router holds nothing and leaves no allowance behind
        address[4] memory tokens = [WETH, USDC_BASE, AERO, address(hook)];
        for (uint256 i; i < 4; ++i) {
            assertEq(IERC20(tokens[i]).balanceOf(address(router)), 0, "router token balance");
            assertEq(IERC20(tokens[i]).allowance(address(router), address(swapper)), 0, "swap router allowance");
            assertEq(IERC20(tokens[i]).allowance(address(router), NFPM), 0, "nfpm allowance");
        }
        assertEq(address(router).balance, 0, "router native");
        assertEq(IERC721(NFPM).balanceOf(address(router)), 0, "router NFTs");
    }

    function afterInvariant() public view {
        console.log("successful/attempted calls:", handler.summary());
    }
}
