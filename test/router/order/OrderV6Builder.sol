// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.0;

import "forge-std/Test.sol";
import {V3UtilsRouter} from "../../../src/router/V3UtilsRouter.sol";
import {OrderV6, OrderHashV6, OrderV6Enums, PriceRef, Condition} from "../../../src/router/order/OrderV6.sol";

/// @notice Builders for v6 test orders. Every order: chainId = block.chainid, signatureTime = block.timestamp,
/// expiration = 0, nonce = 0, no priceRefs, every other field zero unless the builder sets it.
abstract contract OrderV6Builder is Test {
    /// @dev 0.3 * 2^64
    uint64 internal constant ORDER_GAS_X64 = 5534023222112865280;
    /// @dev 0.005 * 2^64 (each type's tolerance is then 1%)
    uint64 internal constant ORDER_SLIPPAGE_X64 = 92233720368547758;

    /// @dev A condition that holds at every price: ratio limits of 1.0 on both sides (upper = tickLower - 1,
    /// lower = tickLower + 1, so every tick matches).
    function _alwaysTriggered(Condition memory c) internal pure {
        c._type = OrderV6Enums.CONDITION_RATIO;
        c.tokenRatioCondition.lteToken0RatioX64 = int256(1 << 64);
        c.tokenRatioCondition.gteToken0RatioX64 = int256(1 << 64);
    }

    function _baseOrder(address nfpm, uint256 tokenId, uint8 orderType) internal view returns (OrderV6 memory o) {
        o.chainId = int64(int256(block.chainid));
        o.nfpmAddress = nfpm;
        o.tokenId = tokenId;
        o.orderType = orderType;
        o.signatureTime = uint64(block.timestamp);
    }

    function _rebalanceOrder(address nfpm, uint256 tokenId, bool recurring) internal view returns (OrderV6 memory o) {
        o = _baseOrder(nfpm, tokenId, OrderV6Enums.ORDER_REBALANCE);
        o.config.rebalanceConfig.recurring = recurring;
        _alwaysTriggered(o.config.rebalanceConfig.rebalanceCondition);
        o.config.rebalanceConfig.rebalanceAction.maxGasProportionX64 = ORDER_GAS_X64;
        o.config.rebalanceConfig.rebalanceAction.swapSlippageX64 = ORDER_SLIPPAGE_X64;
        o.config.rebalanceConfig.rebalanceAction.liquiditySlippageX64 = ORDER_SLIPPAGE_X64;
        o.config.rebalanceConfig.rebalanceAction.gteType = OrderV6Enums.ACTION_TICK;
        o.config.rebalanceConfig.rebalanceAction.lteType = OrderV6Enums.ACTION_TICK;
        o.config.rebalanceConfig.rebalanceAction.tickOffsetGteAction.tickLowerOffset = 600;
        o.config.rebalanceConfig.rebalanceAction.tickOffsetGteAction.tickUpperOffset = 600;
        o.config.rebalanceConfig.rebalanceAction.tickOffsetLteAction.tickLowerOffset = 600;
        o.config.rebalanceConfig.rebalanceAction.tickOffsetLteAction.tickUpperOffset = 600;
    }

    function _compoundOrder(address nfpm, uint256 tokenId) internal view returns (OrderV6 memory o) {
        o = _baseOrder(nfpm, tokenId, OrderV6Enums.ORDER_AUTO_COMPOUND);
        o.config.autoCompoundConfig.action.maxGasProportionX64 = ORDER_GAS_X64;
        o.config.autoCompoundConfig.action.poolSlippageX64 = ORDER_SLIPPAGE_X64;
        o.config.autoCompoundConfig.action.swapSlippageX64 = ORDER_SLIPPAGE_X64;
    }

    function _harvestOrder(address nfpm, uint256 tokenId, address tokenOut, bool keepAsPaid)
        internal
        view
        returns (OrderV6 memory o)
    {
        o = _baseOrder(nfpm, tokenId, OrderV6Enums.ORDER_AUTO_HARVEST);
        o.config.autoHarvestConfig.action.maxGasProportionX64 = ORDER_GAS_X64;
        o.config.autoHarvestConfig.action.swapSlippageX64 = ORDER_SLIPPAGE_X64;
        o.config.autoHarvestConfig.action.liquiditySlippageX64 = ORDER_SLIPPAGE_X64;
        o.config.autoHarvestConfig.action.keepAsPaid = keepAsPaid;
        o.config.autoHarvestConfig.action.tokenOutAddress = tokenOut;
    }

    function _exitOrder(address nfpm, uint256 tokenId, address tokenOut, bool withdrawOnly)
        internal
        view
        returns (OrderV6 memory o)
    {
        o = _baseOrder(nfpm, tokenId, OrderV6Enums.ORDER_AUTO_EXIT);
        _alwaysTriggered(o.config.autoExitConfig.condition);
        o.config.autoExitConfig.action.maxGasProportionX64 = ORDER_GAS_X64;
        o.config.autoExitConfig.action.swapSlippageX64 = ORDER_SLIPPAGE_X64;
        o.config.autoExitConfig.action.liquiditySlippageX64 = ORDER_SLIPPAGE_X64;
        o.config.autoExitConfig.action.withdrawOnly = withdrawOnly;
        o.config.autoExitConfig.action.tokenOutAddress = tokenOut;
    }

    function _rangeOrder(address nfpm, uint256 tokenId, bool zeroToOne) internal view returns (OrderV6 memory o) {
        o = _baseOrder(nfpm, tokenId, OrderV6Enums.ORDER_RANGE_ORDER);
        o.config.rangeOrderConfig.condition.zeroToOne = zeroToOne;
        o.config.rangeOrderConfig.action.maxGasProportionX64 = ORDER_GAS_X64;
        o.config.rangeOrderConfig.action.swapSlippageX64 = ORDER_SLIPPAGE_X64;
        o.config.rangeOrderConfig.action.withdrawSlippageX64 = ORDER_SLIPPAGE_X64;
    }

    /// @dev Returns a copy of `o` with one more price ref appended.
    function _withPriceRef(
        OrderV6 memory o,
        address token,
        address nfpm,
        address pairToken,
        uint24 fee,
        int24 tickSpacing
    ) internal pure returns (OrderV6 memory) {
        uint256 n = o.priceRefs.length;
        PriceRef[] memory refs = new PriceRef[](n + 1);
        for (uint256 i; i < n; ++i) {
            refs[i] = o.priceRefs[i];
        }
        refs[n] = PriceRef(token, nfpm, pairToken, fee, tickSpacing);
        OrderV6 memory c = abi.decode(abi.encode(o), (OrderV6)); // deep copy: memory structs alias
        c.priceRefs = refs;
        return c;
    }

    /// @dev ABI-encodes `o` and signs its EIP-712 digest under `router`'s domain. An unset `account` becomes the
    /// signer's address.
    function _signV6(V3UtilsRouter router, uint256 key, OrderV6 memory o)
        internal
        view
        returns (bytes memory order, bytes memory sig)
    {
        if (o.account == address(0)) o.account = vm.addr(key);
        order = abi.encode(o);
        bytes32 digest = keccak256(abi.encodePacked("\x19\x01", router.DOMAIN_SEPARATOR(), OrderHashV6.hash(o)));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(key, digest);
        sig = abi.encodePacked(r, s, v);
    }
}
