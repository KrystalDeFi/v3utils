// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.0;
pragma abicoder v2;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IAdapter} from "../interfaces/IAdapter.sol";
import {IPriceGuard, GuardRequest, FlowReports} from "../interfaces/IPriceGuard.sol";
import {Position} from "../RouterTypes.sol";
import {RouterStorage} from "../RouterStorage.sol";
import {OrderV6, OrderV6Enums} from "../order/OrderV6.sol";
import {PriceMath} from "./PriceMath.sol";

/// @notice Stateless price guard (spec 2026-11-30 section 6.1 and 6.4). `snapshot` gates spot against the 60 s TWAP;
/// `check` values the whole action at the pre-run TWAP prices, in position token1, and allows the signed slippage.
contract PriceGuard is IPriceGuard {
    int24 public immutable override maxDeviationTicks;

    /// @dev Everything `check` needs, so it cannot be steered by a different order or request than `snapshot` saw.
    struct Pre {
        bytes32 reqHash;
        bytes32 orderHash;
        address token0;
        address token1;
        int24 posTwap;
        address[] refTokens;
        address[] refPairs;
        int24[] refTwaps;
        address[] tokens; // value set; address(0) is native
        uint256[] accountBal;
        uint256[] feeTakerBal;
        int24 tickLower;
        int24 tickUpper;
        uint128 liquidity0;
        uint256 tolerance;
        // exit (not withdrawOnly), range order, harvest (not keepAsPaid): the one token the account is paid in
        bool single;
        address want; // address(0) is native
        bool rebalance;
        bool compoundFees;
    }

    constructor(int24 maxDeviationTicks_) {
        maxDeviationTicks = maxDeviationTicks_;
    }

    // ------------------------------------------------------------------ snapshot

    function snapshot(GuardRequest calldata r, bytes calldata order) external view override returns (bytes memory) {
        OrderV6 memory o = abi.decode(order, (OrderV6));
        // `o.tokenId` is not compared with `r.tokenId`: a recurring rebalance's order names the chain's root, and the
        // router has already checked that the target is the root or one of its descendants (lineage)
        if (
            o.nfpmAddress != r.nfpm || o.priceRefs.length != r.refPools.length
                || o.priceRefs.length != r.refAdapters.length
        ) revert GuardMismatch();

        Pre memory p;
        p.reqHash = keccak256(abi.encode(r));
        p.orderHash = keccak256(order);
        // no cap: the signed slippage is the loss the user accepted (spec 2026-11-30 section 6.4, revised 2026-12-09)
        p.tolerance = _tolerance(o);

        Position memory pos = IAdapter(r.adapter).positionView(r.nfpm, r.tokenId);
        p.token0 = pos.key.token0;
        p.token1 = pos.key.token1;
        p.tickLower = pos.tickLower;
        p.tickUpper = pos.tickUpper;
        p.liquidity0 = pos.liquidity;
        p.posTwap = _gate(r.adapter, r.positionPool);
        _shape(o, p);

        uint256 n = o.priceRefs.length;
        p.refTokens = new address[](n);
        p.refPairs = new address[](n);
        p.refTwaps = new int24[](n);
        for (uint256 i; i < n; ++i) {
            address pair = o.priceRefs[i].pairToken;
            if (o.priceRefs[i].token == address(0)) revert InvalidPriceRef();
            if (pair != p.token0 && pair != p.token1) revert InvalidPriceRef();
            p.refTokens[i] = o.priceRefs[i].token;
            p.refPairs[i] = pair;
            p.refTwaps[i] = _gate(r.refAdapters[i], r.refPools[i]);
        }

        p.tokens = _valueSet(r.weth, p);
        p.accountBal = _balances(r, p.tokens, r.account);
        p.feeTakerBal = _balances(r, p.tokens, r.feeTaker);
        return abi.encode(p);
    }

    function _shape(OrderV6 memory o, Pre memory p) private pure {
        uint8 t = o.orderType;
        if (t == OrderV6Enums.ORDER_REBALANCE) {
            p.rebalance = true;
            p.compoundFees = o.config.rebalanceConfig.compoundFees;
        } else if (t == OrderV6Enums.ORDER_RANGE_ORDER) {
            p.single = true;
            p.want = o.config.rangeOrderConfig.condition.zeroToOne ? p.token1 : p.token0;
        } else if (t == OrderV6Enums.ORDER_AUTO_EXIT) {
            p.single = !o.config.autoExitConfig.action.withdrawOnly;
            p.want = o.config.autoExitConfig.action.tokenOutAddress;
        } else if (t == OrderV6Enums.ORDER_AUTO_HARVEST) {
            p.single = !o.config.autoHarvestConfig.action.keepAsPaid;
            p.want = o.config.autoHarvestConfig.action.tokenOutAddress;
        }
    }

    function _gate(address adapter, address pool) private view returns (int24 twap) {
        int24 spot;
        (spot, twap) = IAdapter(adapter).poolTicks(pool);
        int256 d = int256(spot) - int256(twap);
        if (d < 0) d = -d;
        if (d > int256(maxDeviationTicks)) revert PriceDeviation(pool);
    }

    function _tolerance(OrderV6 memory o) private pure returns (uint256) {
        uint8 t = o.orderType;
        if (t == OrderV6Enums.ORDER_REBALANCE) {
            return uint256(o.config.rebalanceConfig.rebalanceAction.swapSlippageX64)
                + o.config.rebalanceConfig.rebalanceAction.liquiditySlippageX64;
        }
        if (t == OrderV6Enums.ORDER_RANGE_ORDER) {
            return uint256(o.config.rangeOrderConfig.action.swapSlippageX64)
                + o.config.rangeOrderConfig.action.withdrawSlippageX64;
        }
        if (t == OrderV6Enums.ORDER_AUTO_COMPOUND) {
            return uint256(o.config.autoCompoundConfig.action.poolSlippageX64)
                + o.config.autoCompoundConfig.action.swapSlippageX64;
        }
        if (t == OrderV6Enums.ORDER_AUTO_HARVEST) {
            return uint256(o.config.autoHarvestConfig.action.swapSlippageX64)
                + o.config.autoHarvestConfig.action.liquiditySlippageX64;
        }
        return
            uint256(o.config.autoExitConfig.action.swapSlippageX64)
                + o.config.autoExitConfig.action.liquiditySlippageX64;
    }

    /// @dev token0, token1, each distinct ref token, then native when `weth` is one of them.
    function _valueSet(address weth, Pre memory p) private pure returns (address[] memory set) {
        uint256 n = p.refTokens.length;
        set = new address[](n + 3);
        uint256 len;
        set[len++] = p.token0;
        if (p.token1 != p.token0) set[len++] = p.token1;
        bool hasWeth = weth == p.token0 || weth == p.token1;
        for (uint256 i; i < n; ++i) {
            address t = p.refTokens[i];
            if (t == weth) hasWeth = true;
            if (!_in(set, len, t)) set[len++] = t;
        }
        if (hasWeth && !_in(set, len, address(0))) set[len++] = address(0);
        assembly {
            mstore(set, len)
        }
    }

    function _in(address[] memory set, uint256 len, address t) private pure returns (bool) {
        for (uint256 i; i < len; ++i) {
            if (set[i] == t) return true;
        }
        return false;
    }

    function _balances(GuardRequest calldata r, address[] memory tokens, address who)
        private
        view
        returns (uint256[] memory out)
    {
        out = new uint256[](tokens.length);
        for (uint256 i; i < tokens.length; ++i) {
            out[i] = _bal(r, tokens[i], who);
        }
    }

    /// @dev Native is `address(0)`. On an ENSHRINED chain `weth` is a view of native, so it is not read and native
    /// counts once, rescaled to `weth` units.
    function _bal(GuardRequest calldata r, address token, address who) private view returns (uint256) {
        bool enshrined = r.nativeMode == RouterStorage.NATIVE_ENSHRINED;
        if (token == address(0)) return enshrined ? who.balance / r.nativeScale : who.balance;
        if (enshrined && token == r.weth) return 0;
        return IERC20(token).balanceOf(who);
    }

    // ------------------------------------------------------------------ check

    function check(
        GuardRequest calldata r,
        bytes calldata order,
        bytes calldata pre,
        uint256 mintedTokenId,
        FlowReports calldata rep
    ) external view override returns (uint256 valueIn, uint256 valueOut) {
        Pre memory p = abi.decode(pre, (Pre));
        if (keccak256(abi.encode(r)) != p.reqHash || keccak256(order) != p.orderHash) revert GuardMismatch();
        if (
            rep.earnedTokens.length != rep.earnedAmounts.length || rep.feeTokens.length != rep.feeAmounts.length
                || rep.paidTokens.length != rep.paidAmounts.length
        ) revert GuardMismatch();

        uint256 posIn;
        uint256 minted;
        (posIn, valueOut, minted) = _positionValues(r, p, mintedTokenId);

        valueIn = posIn + _earned(r.weth, p, rep.earnedTokens, rep.earnedAmounts);
        (uint256 inB, uint256 outB) = _walletDeltas(r, p, rep);
        valueIn += inB;
        valueOut += outB;

        // a signed total of 100% or more accepts any loss
        if (valueIn == 0 || p.tolerance >= 1 << 64) return (valueIn, valueOut);
        if (valueOut << 64 < valueIn * ((1 << 64) - p.tolerance)) revert ValueLoss(valueIn, valueOut);
        if (p.rebalance && mintedTokenId != 0) _redeposited(r.weth, p, rep, posIn, minted);
        if (p.single && r.feeTaker != r.account) _converted(r, p, rep, valueIn);
    }

    /// @dev What a rebalance re-deposits is the removed liquidity, plus the collected pool fees with `compoundFees`,
    /// less the fees charged; farm rewards go to the wallet. The new position must hold that, less the signed
    /// slippage (swap plus liquidity: a swap's loss also lowers what can be minted), so the operator cannot mint dust
    /// and send the principal to the wallet.
    function _redeposited(address weth, Pre memory p, FlowReports calldata rep, uint256 posIn, uint256 minted)
        private
        pure
    {
        uint256 base = posIn;
        if (p.compoundFees) {
            for (uint256 i; i < rep.earnedTokens.length; ++i) {
                address t = rep.earnedTokens[i];
                if (t == p.token0 || t == p.token1) base += _value(weth, p, t, rep.earnedAmounts[i]);
            }
        }
        uint256 fees = _earned(weth, p, rep.feeTokens, rep.feeAmounts);
        base = base > fees ? base - fees : 0;
        if (minted << 64 < base * ((1 << 64) - p.tolerance)) revert ShortRedeposit(base, minted);
    }

    /// @dev What the account was paid in value-set tokens other than the signed output token (counted as in
    /// `_deltas`) may be at most the signed slippage share of `valueIn`. Skipped when the fee taker is the account,
    /// whose fees in other tokens are then paid to it.
    function _converted(GuardRequest calldata r, Pre memory p, FlowReports calldata rep, uint256 valueIn) private view {
        uint256 other;
        for (uint256 i; i < p.tokens.length; ++i) {
            address t = p.tokens[i];
            if (_sameToken(r.weth, t, p.want)) continue;
            uint256 b = _bal(r, t, r.account);
            if (b <= p.accountBal[i]) continue;
            uint256 gain = b - p.accountBal[i];
            uint256 allowed = _reported(r, t, rep.paidTokens, rep.paidAmounts);
            other += _value(r.weth, p, t, gain < allowed ? gain : allowed);
        }
        if (other << 64 > valueIn * p.tolerance) revert NotConverted(valueIn, other);
    }

    /// @dev Native (`address(0)`) and `weth` are one token here.
    function _sameToken(address weth, address a, address b) private pure returns (bool) {
        if (a == weth) a = address(0);
        if (b == weth) b = address(0);
        return a == b;
    }

    function _earned(address weth, Pre memory p, address[] calldata tokens, uint256[] calldata amounts)
        private
        pure
        returns (uint256 v)
    {
        for (uint256 i; i < tokens.length; ++i) {
            if (_in(p.tokens, p.tokens.length, tokens[i])) v += _value(weth, p, tokens[i], amounts[i]);
        }
    }

    /// @dev A balance gain counts only up to what the flow reported paying that wallet in that token: the account
    /// up to `paid*`, the fee taker up to `fee*`. Anything else that reaches either (a payout someone triggered
    /// mid-run, a swap paid out to the fee taker) is not credited, so a short fill cannot hide behind it. A decrease
    /// counts in full. When the fee taker is the account, it is counted once, as the account (its fees are paid to the
    /// account, so they are in `paid*`).
    ///
    /// Trust boundary (accepted, spec 2026-11-30 §3 and §6.4): `paid*` is what the router sent the account, and the
    /// router credits a flow every inflow it saw, so value that reaches the router mid-flow from the swap router's
    /// call (`swapData`) and is swept to the account counts as paid. Using that to hide a short fill needs value the
    /// operator does not own sent to the router: (1) permissionless payouts (vesting, merkle claims) pay the
    /// beneficiary, not the router, and are not credited here; (2) claims that take a recipient need the owner or an
    /// approved claimer as caller, and inside `swapData` the caller is the swap router (re-entering this router is
    /// blocked by `nonReentrant`, and the validator keeps swap `tokenIn` to config-fixed tokens); (3) value the
    /// operator sends in itself costs what it hides. What is left is a contract that lets any caller redirect a
    /// user's funds (exploitable without the router), or a swap router that pulls from an arbitrary `from` (admin
    /// chosen, frozen by `lock()`, and already a risk to users' direct approvals to it).
    function _walletDeltas(GuardRequest calldata r, Pre memory p, FlowReports calldata rep)
        private
        view
        returns (uint256 inV, uint256 outV)
    {
        (inV, outV) = _deltas(r, p, r.account, p.accountBal, rep.paidTokens, rep.paidAmounts);
        if (r.feeTaker == r.account) return (inV, outV);
        (uint256 inF, uint256 outF) = _deltas(r, p, r.feeTaker, p.feeTakerBal, rep.feeTokens, rep.feeAmounts);
        inV += inF;
        outV += outF;
    }

    /// @dev PVs at the fair price: liquidity removed from or added to `tokenId`, and the minted position (`minted`,
    /// also in `outV`).
    function _positionValues(GuardRequest calldata r, Pre memory p, uint256 mintedTokenId)
        private
        view
        returns (uint256 inV, uint256 outV, uint256 minted)
    {
        uint128 l1 = _liquidityNow(r);
        if (p.liquidity0 > l1) inV = _pv(r.weth, p, p.tickLower, p.tickUpper, p.liquidity0 - l1);
        else outV = _pv(r.weth, p, p.tickLower, p.tickUpper, l1 - p.liquidity0);
        if (mintedTokenId != 0) {
            Position memory m = IAdapter(r.adapter).positionView(r.nfpm, mintedTokenId);
            if (m.key.token0 != p.token0 || m.key.token1 != p.token1) revert GuardMismatch();
            minted = _pv(r.weth, p, m.tickLower, m.tickUpper, m.liquidity);
            outV += minted;
        }
    }

    /// @dev The position may be burned by the flow (the adapter then reverts); that is zero liquidity.
    function _liquidityNow(GuardRequest calldata r) private view returns (uint128) {
        try IAdapter(r.adapter).positionView(r.nfpm, r.tokenId) returns (Position memory pos) {
            return pos.liquidity;
        } catch {
            return 0;
        }
    }

    /// @dev `capTokens`/`capAmounts` cap, per token, how much of a balance gain counts.
    function _deltas(
        GuardRequest calldata r,
        Pre memory p,
        address who,
        uint256[] memory before,
        address[] calldata capTokens,
        uint256[] calldata capAmounts
    ) private view returns (uint256 inV, uint256 outV) {
        for (uint256 i; i < p.tokens.length; ++i) {
            uint256 b = _bal(r, p.tokens[i], who);
            if (b > before[i]) {
                uint256 gain = b - before[i];
                uint256 allowed = _reported(r, p.tokens[i], capTokens, capAmounts);
                if (gain > allowed) gain = allowed;
                outV += _value(r.weth, p, p.tokens[i], gain);
            } else if (b < before[i]) {
                inV += _value(r.weth, p, p.tokens[i], before[i] - b);
            }
        }
    }

    /// @dev Sum of the reported amounts of `token`. On an ENSHRINED chain `weth` is native, as in `_bal`, and a native
    /// amount is reported in wei, so it is rounded up to `weth` units (the most `_bal`'s gain can rise by).
    function _reported(GuardRequest calldata r, address token, address[] calldata tokens, uint256[] calldata amounts)
        private
        pure
        returns (uint256 sum)
    {
        bool enshrined = r.nativeMode == RouterStorage.NATIVE_ENSHRINED;
        if (enshrined && token == r.weth) return 0;
        for (uint256 i; i < tokens.length; ++i) {
            address t = tokens[i];
            uint256 a = amounts[i];
            if (enshrined) {
                if (t == r.weth) t = address(0);
                else if (t == address(0)) a = (a + r.nativeScale - 1) / r.nativeScale;
            }
            if (t == token) sum += a;
        }
    }

    function _pv(address weth, Pre memory p, int24 tl, int24 tu, uint128 liq) private pure returns (uint256) {
        (uint256 a0, uint256 a1) = PriceMath.amountsAt(p.posTwap, tl, tu, liq);
        return _value(weth, p, p.token0, a0) + a1;
    }

    /// @dev `amount` of `token` in position token1 at the pre-run TWAP ticks; native is priced as `weth`.
    function _value(address weth, Pre memory p, address token, uint256 amount) private pure returns (uint256 v) {
        if (token == address(0)) token = weth;
        if (token == p.token1) return amount;
        if (token == p.token0) return PriceMath.quote(p.posTwap, amount, token, p.token1);
        for (uint256 i; i < p.refTokens.length; ++i) {
            if (p.refTokens[i] != token) continue;
            v = PriceMath.quote(p.refTwaps[i], amount, token, p.refPairs[i]);
            if (p.refPairs[i] == p.token0) v = PriceMath.quote(p.posTwap, v, p.token0, p.token1);
            return v;
        }
    }
}
