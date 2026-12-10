// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.0;

import "forge-std/Test.sol";
import {V3UtilsRouter} from "../../../src/router/V3UtilsRouter.sol";
import {OrderV6, OrderHashV6, PriceRef} from "../../../src/router/order/OrderV6.sol";
import {OrderV6Builder} from "./OrderV6Builder.sol";

contract OrderHashV6Test is Test, OrderV6Builder {
    address constant FIXTURE_ROUTER = address(0xB0B00);
    uint256 constant FIXTURE_CHAIN_ID = 42161;

    function _fixtureDomainSeparator() internal pure returns (bytes32) {
        return keccak256(
            abi.encode(
                keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"),
                keccak256("V3UtilsRouter"),
                keccak256("1"),
                FIXTURE_CHAIN_ID,
                FIXTURE_ROUTER
            )
        );
    }

    /// @dev Same values as the `message` in fixtures/order-v6.json.
    function _fixtureOrder() internal pure returns (OrderV6 memory o) {
        o.chainId = 1001;
        o.account = address(uint160(10485761));
        o.nfpmAddress = address(uint160(10485762));
        o.tokenId = 1003;
        o.orderType = 4;
        o.config.rebalanceConfig.rebalanceCondition._type = 5;
        o.config.rebalanceConfig.rebalanceCondition.sqrtPriceX96 = 1006;
        o.config.rebalanceConfig.rebalanceCondition.timeBuffer = 1007;
        o.config.rebalanceConfig.rebalanceCondition.tickOffsetCondition.gteTickOffset = 1008;
        o.config.rebalanceConfig.rebalanceCondition.tickOffsetCondition.lteTickOffset = 1009;
        o.config.rebalanceConfig.rebalanceCondition.priceOffsetCondition.baseToken = 1010;
        o.config.rebalanceConfig.rebalanceCondition.priceOffsetCondition.gteOffsetSqrtPriceX96 = 1011;
        o.config.rebalanceConfig.rebalanceCondition.priceOffsetCondition.lteOffsetSqrtPriceX96 = 1012;
        o.config.rebalanceConfig.rebalanceCondition.tokenRatioCondition.lteToken0RatioX64 = 1013;
        o.config.rebalanceConfig.rebalanceCondition.tokenRatioCondition.gteToken0RatioX64 = 1014;
        o.config.rebalanceConfig.rebalanceAction.maxGasProportionX64 = 1015;
        o.config.rebalanceConfig.rebalanceAction.swapSlippageX64 = 1016;
        o.config.rebalanceConfig.rebalanceAction.liquiditySlippageX64 = 1017;
        o.config.rebalanceConfig.rebalanceAction.gteType = 18;
        o.config.rebalanceConfig.rebalanceAction.tickOffsetGteAction.tickLowerOffset = 1019;
        o.config.rebalanceConfig.rebalanceAction.tickOffsetGteAction.tickUpperOffset = 1020;
        o.config.rebalanceConfig.rebalanceAction.priceOffsetGteAction.baseToken = 1021;
        o.config.rebalanceConfig.rebalanceAction.priceOffsetGteAction.lowerOffsetSqrtPriceX96 = 1022;
        o.config.rebalanceConfig.rebalanceAction.priceOffsetGteAction.upperOffsetSqrtPriceX96 = 1023;
        o.config.rebalanceConfig.rebalanceAction.tokenRatioGteAction.tickWidth = 1024;
        o.config.rebalanceConfig.rebalanceAction.tokenRatioGteAction.token0RatioX64 = 1025;
        o.config.rebalanceConfig.rebalanceAction.lteType = 26;
        o.config.rebalanceConfig.rebalanceAction.tickOffsetLteAction.tickLowerOffset = 1027;
        o.config.rebalanceConfig.rebalanceAction.tickOffsetLteAction.tickUpperOffset = 1028;
        o.config.rebalanceConfig.rebalanceAction.priceOffsetLteAction.baseToken = 1029;
        o.config.rebalanceConfig.rebalanceAction.priceOffsetLteAction.lowerOffsetSqrtPriceX96 = 1030;
        o.config.rebalanceConfig.rebalanceAction.priceOffsetLteAction.upperOffsetSqrtPriceX96 = 1031;
        o.config.rebalanceConfig.rebalanceAction.tokenRatioLteAction.tickWidth = 1032;
        o.config.rebalanceConfig.rebalanceAction.tokenRatioLteAction.token0RatioX64 = 1033;
        o.config.rebalanceConfig.compoundFees = true;
        o.config.rebalanceConfig.recurring = true;
        o.config.rangeOrderConfig.condition.zeroToOne = true;
        o.config.rangeOrderConfig.action.maxGasProportionX64 = 1037;
        o.config.rangeOrderConfig.action.swapSlippageX64 = 1038;
        o.config.rangeOrderConfig.action.withdrawSlippageX64 = 1039;
        o.config.autoCompoundConfig.condition._type = 40;
        o.config.autoCompoundConfig.condition.feeBasedCondition.minFeeEarnedUsdX64 = 1041;
        o.config.autoCompoundConfig.condition.timeBasedCondition.intervalInSecond = 1042;
        o.config.autoCompoundConfig.action.maxGasProportionX64 = 1043;
        o.config.autoCompoundConfig.action.poolSlippageX64 = 1044;
        o.config.autoCompoundConfig.action.swapSlippageX64 = 1045;
        o.config.autoExitConfig.condition._type = 46;
        o.config.autoExitConfig.condition.sqrtPriceX96 = 1047;
        o.config.autoExitConfig.condition.timeBuffer = 1048;
        o.config.autoExitConfig.condition.tickOffsetCondition.gteTickOffset = 1049;
        o.config.autoExitConfig.condition.tickOffsetCondition.lteTickOffset = 1050;
        o.config.autoExitConfig.condition.priceOffsetCondition.baseToken = 1051;
        o.config.autoExitConfig.condition.priceOffsetCondition.gteOffsetSqrtPriceX96 = 1052;
        o.config.autoExitConfig.condition.priceOffsetCondition.lteOffsetSqrtPriceX96 = 1053;
        o.config.autoExitConfig.condition.tokenRatioCondition.lteToken0RatioX64 = 1054;
        o.config.autoExitConfig.condition.tokenRatioCondition.gteToken0RatioX64 = 1055;
        o.config.autoExitConfig.action.maxGasProportionX64 = 1056;
        o.config.autoExitConfig.action.swapSlippageX64 = 1057;
        o.config.autoExitConfig.action.liquiditySlippageX64 = 1058;
        o.config.autoExitConfig.action.withdrawOnly = true;
        o.config.autoExitConfig.action.tokenOutAddress = address(uint160(10485820));
        o.config.autoHarvestConfig._type = 61;
        o.config.autoHarvestConfig.condition._type = 62;
        o.config.autoHarvestConfig.condition.feeBasedCondition.minFeeEarnedUsdX64 = 1063;
        o.config.autoHarvestConfig.condition.timeBasedCondition.intervalInSecond = 1064;
        o.config.autoHarvestConfig.action.maxGasProportionX64 = 1065;
        o.config.autoHarvestConfig.action.swapSlippageX64 = 1066;
        o.config.autoHarvestConfig.action.liquiditySlippageX64 = 1067;
        o.config.autoHarvestConfig.action.keepAsPaid = true;
        o.config.autoHarvestConfig.action.tokenOutAddress = address(uint160(10485829));
        o.signatureTime = 1070;
        o.expiration = 1071;
        o.nonce = 1072;
        o.priceRefs = new PriceRef[](2);
        o.priceRefs[0].token = address(uint160(10485833));
        o.priceRefs[0].nfpm = address(uint160(10485834));
        o.priceRefs[0].pairToken = address(uint160(10485835));
        o.priceRefs[0].fee = 1076;
        o.priceRefs[0].tickSpacing = 1077;
        o.priceRefs[1].token = address(uint160(10485838));
        o.priceRefs[1].nfpm = address(uint160(10485839));
        o.priceRefs[1].pairToken = address(uint160(10485840));
        o.priceRefs[1].fee = 1081;
        o.priceRefs[1].tickSpacing = 1082;
    }

    function _digest(OrderV6 memory o) internal pure returns (bytes32) {
        return keccak256(abi.encodePacked("\x19\x01", _fixtureDomainSeparator(), OrderHashV6.hash(o)));
    }

    function test_digest_matchesTypedDataFixture() public view {
        OrderV6 memory o = _fixtureOrder();
        string memory json = vm.readFile("test/router/fixtures/order-v6.json");
        bytes32 expected = vm.eip712HashTypedData(json);
        assertEq(_digest(o), expected);
        assertEq(expected, vm.parseJsonBytes32(json, "._expectedDigest"));
    }

    /// @dev The router's own digest (domain separator included) equals the typed-data fixture.
    function test_routerDigest_matchesTypedDataFixture() public {
        vm.chainId(FIXTURE_CHAIN_ID);
        deployCodeTo("V3UtilsRouter.sol:V3UtilsRouter", FIXTURE_ROUTER);
        OrderV6 memory o = _fixtureOrder();
        string memory json = vm.readFile("test/router/fixtures/order-v6.json");
        assertEq(V3UtilsRouter(payable(FIXTURE_ROUTER)).hashOrder(abi.encode(o)), vm.eip712HashTypedData(json));
    }

    /// @dev `_fixtureOrder` at the type bounds (negative int160/int256/int64, max uint256/uint160/uint64, int64 max in a
    /// uint64) with no price refs: `order-v6-large.json`.
    function _largeOrder() internal pure returns (OrderV6 memory o) {
        o = _fixtureOrder();
        o.config.rebalanceConfig.rebalanceCondition.sqrtPriceX96 = type(int160).min + 1;
        o.config.rebalanceConfig.rebalanceCondition.timeBuffer = type(uint64).max;
        o.config.rebalanceConfig.rebalanceCondition.priceOffsetCondition.gteOffsetSqrtPriceX96 = type(uint256).max;
        o.config.rebalanceConfig.rebalanceCondition.priceOffsetCondition.lteOffsetSqrtPriceX96 = 2 ** 96;
        o.config.rebalanceConfig.rebalanceCondition.tokenRatioCondition.lteToken0RatioX64 = -2 ** 63;
        o.config.rebalanceConfig.rebalanceCondition.tokenRatioCondition.gteToken0RatioX64 = 2 ** 63;
        o.config.rebalanceConfig.rebalanceAction.maxGasProportionX64 = type(uint64).max;
        o.config.rebalanceConfig.rebalanceAction.swapSlippageX64 = uint64(type(int64).max);
        o.config.rebalanceConfig.rebalanceAction.priceOffsetGteAction.lowerOffsetSqrtPriceX96 = type(uint160).max;
        o.config.rebalanceConfig.rebalanceAction.tokenRatioGteAction.token0RatioX64 = type(int256).min;
        o.config.autoCompoundConfig.condition.feeBasedCondition.minFeeEarnedUsdX64 = -1;
        o.config.autoCompoundConfig.condition.timeBasedCondition.intervalInSecond = type(int256).max;
        o.chainId = type(int64).min;
        o.nonce = type(uint256).max;
        o.tokenId = 2 ** 96;
        o.priceRefs = new PriceRef[](0);
    }

    function test_routerDigest_largeValuesNoRefs_matchesFixture() public {
        vm.chainId(FIXTURE_CHAIN_ID);
        deployCodeTo("V3UtilsRouter.sol:V3UtilsRouter", FIXTURE_ROUTER);
        string memory json = vm.readFile("test/router/fixtures/order-v6-large.json");
        bytes32 expected = vm.eip712HashTypedData(json);
        assertEq(_digest(_largeOrder()), expected);
        assertEq(expected, vm.parseJsonBytes32(json, "._expectedDigest"));
        assertEq(V3UtilsRouter(payable(FIXTURE_ROUTER)).hashOrder(abi.encode(_largeOrder())), expected);
    }

    /// @dev One ref at the type bounds, negative tickSpacing included: `order-v6-neg.json`.
    function test_routerDigest_negativeTickSpacingRef_matchesFixture() public {
        vm.chainId(FIXTURE_CHAIN_ID);
        deployCodeTo("V3UtilsRouter.sol:V3UtilsRouter", FIXTURE_ROUTER);
        OrderV6 memory o = _largeOrder();
        o.priceRefs = new PriceRef[](1);
        o.priceRefs[0] = PriceRef({
            token: address(uint160(0xa00049)),
            nfpm: address(uint160(0xa0004a)),
            pairToken: address(uint160(0xa0004b)),
            fee: type(uint24).max,
            tickSpacing: type(int24).min
        });
        string memory json = vm.readFile("test/router/fixtures/order-v6-neg.json");
        bytes32 expected = vm.eip712HashTypedData(json);
        assertEq(_digest(o), expected);
        assertEq(expected, vm.parseJsonBytes32(json, "._expectedDigest"));
        assertEq(V3UtilsRouter(payable(FIXTURE_ROUTER)).hashOrder(abi.encode(o)), expected);
    }

    function test_hash_bindsPriceRefsOrderAndLength() public pure {
        OrderV6 memory a = _fixtureOrder();
        bytes32 base = OrderHashV6.hash(a);

        OrderV6 memory swapped = _fixtureOrder();
        (swapped.priceRefs[0], swapped.priceRefs[1]) = (swapped.priceRefs[1], swapped.priceRefs[0]);
        assertTrue(OrderHashV6.hash(swapped) != base);

        OrderV6 memory empty = _fixtureOrder();
        empty.priceRefs = new PriceRef[](0);
        assertTrue(OrderHashV6.hash(empty) != base);
    }

    function testFuzz_hash_bindsTopLevelFields(uint64 expiration, uint256 nonce, uint256 tokenId) public view {
        OrderV6 memory o = _rebalanceOrder(address(0x1234), 7, true);
        bytes32 base = OrderHashV6.hash(o);

        OrderV6 memory p = _rebalanceOrder(address(0x1234), 7, true);
        p.expiration = expiration;
        p.nonce = nonce;
        p.tokenId = tokenId;
        bool same = expiration == o.expiration && nonce == o.nonce && tokenId == o.tokenId;
        assertEq(OrderHashV6.hash(p) == base, same);

        OrderV6 memory q = _rebalanceOrder(address(0x1234), 7, true);
        q.expiration = expiration;
        assertEq(OrderHashV6.hash(q) == base, expiration == o.expiration);
        q = _rebalanceOrder(address(0x1234), 7, true);
        q.nonce = nonce;
        assertEq(OrderHashV6.hash(q) == base, nonce == o.nonce);
        q = _rebalanceOrder(address(0x1234), 7, true);
        q.tokenId = tokenId;
        assertEq(OrderHashV6.hash(q) == base, tokenId == o.tokenId);
    }

    function test_builders_defaults() public view {
        OrderV6 memory r = _rebalanceOrder(address(0xAA), 5, true);
        assertEq(r.chainId, int64(int256(block.chainid)));
        assertEq(r.nfpmAddress, address(0xAA));
        assertEq(r.tokenId, 5);
        assertEq(r.orderType, 0);
        assertEq(r.signatureTime, uint64(block.timestamp));
        assertEq(r.expiration, 0);
        assertEq(r.nonce, 0);
        assertEq(r.priceRefs.length, 0);
        assertTrue(r.config.rebalanceConfig.recurring);
        assertEq(r.config.rebalanceConfig.rebalanceAction.maxGasProportionX64, 5534023222112865280);
        assertEq(r.config.rebalanceConfig.rebalanceAction.swapSlippageX64, 92233720368547758);
        assertEq(r.config.rebalanceConfig.rebalanceAction.gteType, 0);
        assertEq(r.config.rebalanceConfig.rebalanceAction.tickOffsetGteAction.tickLowerOffset, 600);
        assertEq(r.config.rebalanceConfig.rebalanceAction.tickOffsetLteAction.tickUpperOffset, 600);

        assertEq(_compoundOrder(address(1), 1).orderType, 2);
        OrderV6 memory h = _harvestOrder(address(1), 1, address(0xBB), true);
        assertEq(h.orderType, 3);
        assertTrue(h.config.autoHarvestConfig.action.keepAsPaid);
        assertEq(h.config.autoHarvestConfig.action.tokenOutAddress, address(0xBB));
        OrderV6 memory e = _exitOrder(address(1), 1, address(0xCC), true);
        assertEq(e.orderType, 4);
        assertTrue(e.config.autoExitConfig.action.withdrawOnly);
        OrderV6 memory g = _rangeOrder(address(1), 1, true);
        assertEq(g.orderType, 1);
        assertTrue(g.config.rangeOrderConfig.condition.zeroToOne);
        assertEq(g.config.rangeOrderConfig.action.withdrawSlippageX64, 92233720368547758);

        OrderV6 memory w = _withPriceRef(r, address(1), address(2), address(3), 500, 10);
        assertEq(w.priceRefs.length, 1);
        assertEq(w.priceRefs[0].tickSpacing, 10);
        assertEq(r.priceRefs.length, 0);
    }
}
