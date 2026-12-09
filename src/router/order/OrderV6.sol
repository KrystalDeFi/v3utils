// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.0;
pragma abicoder v2;

/// @notice Order v6: the user-signed order the router enforces. Field order is the EIP-712 encoding order.
/// v5 names and types are kept for fields the router and validator do not read; `type` is `_type`.
/// The Solidity struct `OrderV6` is the EIP-712 type `Order`.

library OrderV6Enums {
    // OrderType
    uint8 internal constant ORDER_REBALANCE = 0;
    uint8 internal constant ORDER_RANGE_ORDER = 1;
    uint8 internal constant ORDER_AUTO_COMPOUND = 2;
    uint8 internal constant ORDER_AUTO_HARVEST = 3;
    uint8 internal constant ORDER_AUTO_EXIT = 4;
    // ConditionType (v5 CONDITION_TYPE_PERCENTAGE = TICK)
    uint8 internal constant CONDITION_NONE = 0;
    uint8 internal constant CONDITION_TICK = 1;
    uint8 internal constant CONDITION_PRICE = 2;
    uint8 internal constant CONDITION_RATIO = 3;
    // ActionType (v5 ACTION_TYPE_PERCENTAGE = TICK)
    uint8 internal constant ACTION_TICK = 0;
    uint8 internal constant ACTION_PRICE = 1;
    uint8 internal constant ACTION_RATIO = 2;
    // ScheduleType (AutoCompoundCondition.type and AutoHarvestConfig.type)
    uint8 internal constant SCHEDULE_FEE_BASED = 0;
    uint8 internal constant SCHEDULE_TIME_BASED = 1;
}

bytes32 constant TickOffsetCondition_TYPEHASH =
    keccak256("TickOffsetCondition(uint32 gteTickOffset,uint32 lteTickOffset)");

bytes32 constant PriceOffsetCondition_TYPEHASH =
    keccak256("PriceOffsetCondition(uint32 baseToken,uint256 gteOffsetSqrtPriceX96,uint256 lteOffsetSqrtPriceX96)");

bytes32 constant TokenRatioCondition_TYPEHASH =
    keccak256("TokenRatioCondition(int256 lteToken0RatioX64,int256 gteToken0RatioX64)");

bytes32 constant Condition_TYPEHASH = keccak256(
    "Condition(uint8 type,int160 sqrtPriceX96,uint64 timeBuffer,TickOffsetCondition tickOffsetCondition,PriceOffsetCondition priceOffsetCondition,TokenRatioCondition tokenRatioCondition)PriceOffsetCondition(uint32 baseToken,uint256 gteOffsetSqrtPriceX96,uint256 lteOffsetSqrtPriceX96)TickOffsetCondition(uint32 gteTickOffset,uint32 lteTickOffset)TokenRatioCondition(int256 lteToken0RatioX64,int256 gteToken0RatioX64)"
);

bytes32 constant TickOffsetAction_TYPEHASH =
    keccak256("TickOffsetAction(uint32 tickLowerOffset,uint32 tickUpperOffset)");

bytes32 constant PriceOffsetAction_TYPEHASH =
    keccak256("PriceOffsetAction(uint32 baseToken,uint160 lowerOffsetSqrtPriceX96,uint160 upperOffsetSqrtPriceX96)");

bytes32 constant TokenRatioAction_TYPEHASH = keccak256("TokenRatioAction(uint32 tickWidth,int256 token0RatioX64)");

bytes32 constant RebalanceAction_TYPEHASH = keccak256(
    "RebalanceAction(uint64 maxGasProportionX64,uint64 swapSlippageX64,uint64 liquiditySlippageX64,uint8 gteType,TickOffsetAction tickOffsetGteAction,PriceOffsetAction priceOffsetGteAction,TokenRatioAction tokenRatioGteAction,uint8 lteType,TickOffsetAction tickOffsetLteAction,PriceOffsetAction priceOffsetLteAction,TokenRatioAction tokenRatioLteAction)PriceOffsetAction(uint32 baseToken,uint160 lowerOffsetSqrtPriceX96,uint160 upperOffsetSqrtPriceX96)TickOffsetAction(uint32 tickLowerOffset,uint32 tickUpperOffset)TokenRatioAction(uint32 tickWidth,int256 token0RatioX64)"
);

bytes32 constant RebalanceConfig_TYPEHASH = keccak256(
    "RebalanceConfig(Condition rebalanceCondition,RebalanceAction rebalanceAction,bool compoundFees,bool recurring)Condition(uint8 type,int160 sqrtPriceX96,uint64 timeBuffer,TickOffsetCondition tickOffsetCondition,PriceOffsetCondition priceOffsetCondition,TokenRatioCondition tokenRatioCondition)PriceOffsetAction(uint32 baseToken,uint160 lowerOffsetSqrtPriceX96,uint160 upperOffsetSqrtPriceX96)PriceOffsetCondition(uint32 baseToken,uint256 gteOffsetSqrtPriceX96,uint256 lteOffsetSqrtPriceX96)RebalanceAction(uint64 maxGasProportionX64,uint64 swapSlippageX64,uint64 liquiditySlippageX64,uint8 gteType,TickOffsetAction tickOffsetGteAction,PriceOffsetAction priceOffsetGteAction,TokenRatioAction tokenRatioGteAction,uint8 lteType,TickOffsetAction tickOffsetLteAction,PriceOffsetAction priceOffsetLteAction,TokenRatioAction tokenRatioLteAction)TickOffsetAction(uint32 tickLowerOffset,uint32 tickUpperOffset)TickOffsetCondition(uint32 gteTickOffset,uint32 lteTickOffset)TokenRatioAction(uint32 tickWidth,int256 token0RatioX64)TokenRatioCondition(int256 lteToken0RatioX64,int256 gteToken0RatioX64)"
);

bytes32 constant RangeOrderCondition_TYPEHASH = keccak256("RangeOrderCondition(bool zeroToOne)");

bytes32 constant RangeOrderAction_TYPEHASH =
    keccak256("RangeOrderAction(uint64 maxGasProportionX64,uint64 swapSlippageX64,uint64 withdrawSlippageX64)");

bytes32 constant RangeOrderConfig_TYPEHASH = keccak256(
    "RangeOrderConfig(RangeOrderCondition condition,RangeOrderAction action)RangeOrderAction(uint64 maxGasProportionX64,uint64 swapSlippageX64,uint64 withdrawSlippageX64)RangeOrderCondition(bool zeroToOne)"
);

bytes32 constant FeeBasedCondition_TYPEHASH = keccak256("FeeBasedCondition(int256 minFeeEarnedUsdX64)");

bytes32 constant TimeBasedCondition_TYPEHASH = keccak256("TimeBasedCondition(int256 intervalInSecond)");

bytes32 constant AutoCompoundCondition_TYPEHASH = keccak256(
    "AutoCompoundCondition(uint8 type,FeeBasedCondition feeBasedCondition,TimeBasedCondition timeBasedCondition)FeeBasedCondition(int256 minFeeEarnedUsdX64)TimeBasedCondition(int256 intervalInSecond)"
);

bytes32 constant AutoCompoundAction_TYPEHASH =
    keccak256("AutoCompoundAction(uint64 maxGasProportionX64,uint64 poolSlippageX64,uint64 swapSlippageX64)");

bytes32 constant AutoCompoundConfig_TYPEHASH = keccak256(
    "AutoCompoundConfig(AutoCompoundCondition condition,AutoCompoundAction action)AutoCompoundAction(uint64 maxGasProportionX64,uint64 poolSlippageX64,uint64 swapSlippageX64)AutoCompoundCondition(uint8 type,FeeBasedCondition feeBasedCondition,TimeBasedCondition timeBasedCondition)FeeBasedCondition(int256 minFeeEarnedUsdX64)TimeBasedCondition(int256 intervalInSecond)"
);

bytes32 constant AutoExitAction_TYPEHASH = keccak256(
    "AutoExitAction(uint64 maxGasProportionX64,uint64 swapSlippageX64,uint64 liquiditySlippageX64,bool withdrawOnly,address tokenOutAddress)"
);

bytes32 constant AutoExitConfig_TYPEHASH = keccak256(
    "AutoExitConfig(Condition condition,AutoExitAction action)AutoExitAction(uint64 maxGasProportionX64,uint64 swapSlippageX64,uint64 liquiditySlippageX64,bool withdrawOnly,address tokenOutAddress)Condition(uint8 type,int160 sqrtPriceX96,uint64 timeBuffer,TickOffsetCondition tickOffsetCondition,PriceOffsetCondition priceOffsetCondition,TokenRatioCondition tokenRatioCondition)PriceOffsetCondition(uint32 baseToken,uint256 gteOffsetSqrtPriceX96,uint256 lteOffsetSqrtPriceX96)TickOffsetCondition(uint32 gteTickOffset,uint32 lteTickOffset)TokenRatioCondition(int256 lteToken0RatioX64,int256 gteToken0RatioX64)"
);

bytes32 constant AutoHarvestAction_TYPEHASH = keccak256(
    "AutoHarvestAction(uint64 maxGasProportionX64,uint64 swapSlippageX64,uint64 liquiditySlippageX64,bool keepAsPaid,address tokenOutAddress)"
);

bytes32 constant AutoHarvestConfig_TYPEHASH = keccak256(
    "AutoHarvestConfig(uint8 type,AutoCompoundCondition condition,AutoHarvestAction action)AutoCompoundCondition(uint8 type,FeeBasedCondition feeBasedCondition,TimeBasedCondition timeBasedCondition)AutoHarvestAction(uint64 maxGasProportionX64,uint64 swapSlippageX64,uint64 liquiditySlippageX64,bool keepAsPaid,address tokenOutAddress)FeeBasedCondition(int256 minFeeEarnedUsdX64)TimeBasedCondition(int256 intervalInSecond)"
);

bytes32 constant OrderConfig_TYPEHASH = keccak256(
    "OrderConfig(RebalanceConfig rebalanceConfig,RangeOrderConfig rangeOrderConfig,AutoCompoundConfig autoCompoundConfig,AutoExitConfig autoExitConfig,AutoHarvestConfig autoHarvestConfig)AutoCompoundAction(uint64 maxGasProportionX64,uint64 poolSlippageX64,uint64 swapSlippageX64)AutoCompoundCondition(uint8 type,FeeBasedCondition feeBasedCondition,TimeBasedCondition timeBasedCondition)AutoCompoundConfig(AutoCompoundCondition condition,AutoCompoundAction action)AutoExitAction(uint64 maxGasProportionX64,uint64 swapSlippageX64,uint64 liquiditySlippageX64,bool withdrawOnly,address tokenOutAddress)AutoExitConfig(Condition condition,AutoExitAction action)AutoHarvestAction(uint64 maxGasProportionX64,uint64 swapSlippageX64,uint64 liquiditySlippageX64,bool keepAsPaid,address tokenOutAddress)AutoHarvestConfig(uint8 type,AutoCompoundCondition condition,AutoHarvestAction action)Condition(uint8 type,int160 sqrtPriceX96,uint64 timeBuffer,TickOffsetCondition tickOffsetCondition,PriceOffsetCondition priceOffsetCondition,TokenRatioCondition tokenRatioCondition)FeeBasedCondition(int256 minFeeEarnedUsdX64)PriceOffsetAction(uint32 baseToken,uint160 lowerOffsetSqrtPriceX96,uint160 upperOffsetSqrtPriceX96)PriceOffsetCondition(uint32 baseToken,uint256 gteOffsetSqrtPriceX96,uint256 lteOffsetSqrtPriceX96)RangeOrderAction(uint64 maxGasProportionX64,uint64 swapSlippageX64,uint64 withdrawSlippageX64)RangeOrderCondition(bool zeroToOne)RangeOrderConfig(RangeOrderCondition condition,RangeOrderAction action)RebalanceAction(uint64 maxGasProportionX64,uint64 swapSlippageX64,uint64 liquiditySlippageX64,uint8 gteType,TickOffsetAction tickOffsetGteAction,PriceOffsetAction priceOffsetGteAction,TokenRatioAction tokenRatioGteAction,uint8 lteType,TickOffsetAction tickOffsetLteAction,PriceOffsetAction priceOffsetLteAction,TokenRatioAction tokenRatioLteAction)RebalanceConfig(Condition rebalanceCondition,RebalanceAction rebalanceAction,bool compoundFees,bool recurring)TickOffsetAction(uint32 tickLowerOffset,uint32 tickUpperOffset)TickOffsetCondition(uint32 gteTickOffset,uint32 lteTickOffset)TimeBasedCondition(int256 intervalInSecond)TokenRatioAction(uint32 tickWidth,int256 token0RatioX64)TokenRatioCondition(int256 lteToken0RatioX64,int256 gteToken0RatioX64)"
);

bytes32 constant PriceRef_TYPEHASH =
    keccak256("PriceRef(address token,address nfpm,address pairToken,uint24 fee,int24 tickSpacing)");

bytes32 constant Order_TYPEHASH = keccak256(
    "Order(int64 chainId,address account,address nfpmAddress,uint256 tokenId,uint8 orderType,OrderConfig config,uint64 signatureTime,uint64 expiration,uint256 nonce,PriceRef[] priceRefs)AutoCompoundAction(uint64 maxGasProportionX64,uint64 poolSlippageX64,uint64 swapSlippageX64)AutoCompoundCondition(uint8 type,FeeBasedCondition feeBasedCondition,TimeBasedCondition timeBasedCondition)AutoCompoundConfig(AutoCompoundCondition condition,AutoCompoundAction action)AutoExitAction(uint64 maxGasProportionX64,uint64 swapSlippageX64,uint64 liquiditySlippageX64,bool withdrawOnly,address tokenOutAddress)AutoExitConfig(Condition condition,AutoExitAction action)AutoHarvestAction(uint64 maxGasProportionX64,uint64 swapSlippageX64,uint64 liquiditySlippageX64,bool keepAsPaid,address tokenOutAddress)AutoHarvestConfig(uint8 type,AutoCompoundCondition condition,AutoHarvestAction action)Condition(uint8 type,int160 sqrtPriceX96,uint64 timeBuffer,TickOffsetCondition tickOffsetCondition,PriceOffsetCondition priceOffsetCondition,TokenRatioCondition tokenRatioCondition)FeeBasedCondition(int256 minFeeEarnedUsdX64)OrderConfig(RebalanceConfig rebalanceConfig,RangeOrderConfig rangeOrderConfig,AutoCompoundConfig autoCompoundConfig,AutoExitConfig autoExitConfig,AutoHarvestConfig autoHarvestConfig)PriceOffsetAction(uint32 baseToken,uint160 lowerOffsetSqrtPriceX96,uint160 upperOffsetSqrtPriceX96)PriceOffsetCondition(uint32 baseToken,uint256 gteOffsetSqrtPriceX96,uint256 lteOffsetSqrtPriceX96)PriceRef(address token,address nfpm,address pairToken,uint24 fee,int24 tickSpacing)RangeOrderAction(uint64 maxGasProportionX64,uint64 swapSlippageX64,uint64 withdrawSlippageX64)RangeOrderCondition(bool zeroToOne)RangeOrderConfig(RangeOrderCondition condition,RangeOrderAction action)RebalanceAction(uint64 maxGasProportionX64,uint64 swapSlippageX64,uint64 liquiditySlippageX64,uint8 gteType,TickOffsetAction tickOffsetGteAction,PriceOffsetAction priceOffsetGteAction,TokenRatioAction tokenRatioGteAction,uint8 lteType,TickOffsetAction tickOffsetLteAction,PriceOffsetAction priceOffsetLteAction,TokenRatioAction tokenRatioLteAction)RebalanceConfig(Condition rebalanceCondition,RebalanceAction rebalanceAction,bool compoundFees,bool recurring)TickOffsetAction(uint32 tickLowerOffset,uint32 tickUpperOffset)TickOffsetCondition(uint32 gteTickOffset,uint32 lteTickOffset)TimeBasedCondition(int256 intervalInSecond)TokenRatioAction(uint32 tickWidth,int256 token0RatioX64)TokenRatioCondition(int256 lteToken0RatioX64,int256 gteToken0RatioX64)"
);

struct TickOffsetCondition {
    uint32 gteTickOffset;
    uint32 lteTickOffset;
}

struct PriceOffsetCondition {
    uint32 baseToken;
    uint256 gteOffsetSqrtPriceX96;
    uint256 lteOffsetSqrtPriceX96;
}

struct TokenRatioCondition {
    int256 lteToken0RatioX64;
    int256 gteToken0RatioX64;
}

struct Condition {
    uint8 _type;
    int160 sqrtPriceX96;
    uint64 timeBuffer;
    TickOffsetCondition tickOffsetCondition;
    PriceOffsetCondition priceOffsetCondition;
    TokenRatioCondition tokenRatioCondition;
}

struct TickOffsetAction {
    uint32 tickLowerOffset;
    uint32 tickUpperOffset;
}

struct PriceOffsetAction {
    uint32 baseToken;
    uint160 lowerOffsetSqrtPriceX96;
    uint160 upperOffsetSqrtPriceX96;
}

struct TokenRatioAction {
    uint32 tickWidth;
    int256 token0RatioX64;
}

struct RebalanceAction {
    uint64 maxGasProportionX64;
    uint64 swapSlippageX64;
    uint64 liquiditySlippageX64;
    uint8 gteType;
    TickOffsetAction tickOffsetGteAction;
    PriceOffsetAction priceOffsetGteAction;
    TokenRatioAction tokenRatioGteAction;
    uint8 lteType;
    TickOffsetAction tickOffsetLteAction;
    PriceOffsetAction priceOffsetLteAction;
    TokenRatioAction tokenRatioLteAction;
}

struct RebalanceConfig {
    Condition rebalanceCondition;
    RebalanceAction rebalanceAction;
    bool compoundFees;
    bool recurring;
}

struct RangeOrderCondition {
    bool zeroToOne;
}

struct RangeOrderAction {
    uint64 maxGasProportionX64;
    uint64 swapSlippageX64;
    uint64 withdrawSlippageX64;
}

struct RangeOrderConfig {
    RangeOrderCondition condition;
    RangeOrderAction action;
}

struct FeeBasedCondition {
    int256 minFeeEarnedUsdX64;
}

struct TimeBasedCondition {
    int256 intervalInSecond;
}

struct AutoCompoundCondition {
    uint8 _type;
    FeeBasedCondition feeBasedCondition;
    TimeBasedCondition timeBasedCondition;
}

struct AutoCompoundAction {
    uint64 maxGasProportionX64;
    uint64 poolSlippageX64;
    uint64 swapSlippageX64;
}

struct AutoCompoundConfig {
    AutoCompoundCondition condition;
    AutoCompoundAction action;
}

struct AutoExitAction {
    uint64 maxGasProportionX64;
    uint64 swapSlippageX64;
    uint64 liquiditySlippageX64;
    bool withdrawOnly;
    address tokenOutAddress;
}

struct AutoExitConfig {
    Condition condition;
    AutoExitAction action;
}

struct AutoHarvestAction {
    uint64 maxGasProportionX64;
    uint64 swapSlippageX64;
    uint64 liquiditySlippageX64;
    bool keepAsPaid;
    address tokenOutAddress;
}

struct AutoHarvestConfig {
    uint8 _type;
    AutoCompoundCondition condition;
    AutoHarvestAction action;
}

struct OrderConfig {
    RebalanceConfig rebalanceConfig;
    RangeOrderConfig rangeOrderConfig;
    AutoCompoundConfig autoCompoundConfig;
    AutoExitConfig autoExitConfig;
    AutoHarvestConfig autoHarvestConfig;
}

struct PriceRef {
    address token;
    address nfpm;
    address pairToken;
    uint24 fee;
    int24 tickSpacing;
}

struct OrderV6 {
    int64 chainId;
    address account;
    address nfpmAddress;
    uint256 tokenId;
    uint8 orderType;
    OrderConfig config;
    uint64 signatureTime;
    uint64 expiration;
    uint256 nonce;
    PriceRef[] priceRefs;
}

library OrderHashV6 {
    /// @dev EIP-712 array rule: keccak256 of the concatenated element hashes.
    function _hashRefs(PriceRef[] memory refs) private pure returns (bytes32) {
        bytes memory packed;
        for (uint256 i; i < refs.length; ++i) {
            packed = abi.encodePacked(packed, hash(refs[i]));
        }
        return keccak256(packed);
    }

    function hash(TickOffsetCondition memory o) internal pure returns (bytes32) {
        return keccak256(abi.encode(TickOffsetCondition_TYPEHASH, o.gteTickOffset, o.lteTickOffset));
    }

    function hash(PriceOffsetCondition memory o) internal pure returns (bytes32) {
        return keccak256(
            abi.encode(PriceOffsetCondition_TYPEHASH, o.baseToken, o.gteOffsetSqrtPriceX96, o.lteOffsetSqrtPriceX96)
        );
    }

    function hash(TokenRatioCondition memory o) internal pure returns (bytes32) {
        return keccak256(abi.encode(TokenRatioCondition_TYPEHASH, o.lteToken0RatioX64, o.gteToken0RatioX64));
    }

    function hash(Condition memory o) internal pure returns (bytes32) {
        return keccak256(
            abi.encode(
                Condition_TYPEHASH,
                o._type,
                o.sqrtPriceX96,
                o.timeBuffer,
                hash(o.tickOffsetCondition),
                hash(o.priceOffsetCondition),
                hash(o.tokenRatioCondition)
            )
        );
    }

    function hash(TickOffsetAction memory o) internal pure returns (bytes32) {
        return keccak256(abi.encode(TickOffsetAction_TYPEHASH, o.tickLowerOffset, o.tickUpperOffset));
    }

    function hash(PriceOffsetAction memory o) internal pure returns (bytes32) {
        return keccak256(
            abi.encode(PriceOffsetAction_TYPEHASH, o.baseToken, o.lowerOffsetSqrtPriceX96, o.upperOffsetSqrtPriceX96)
        );
    }

    function hash(TokenRatioAction memory o) internal pure returns (bytes32) {
        return keccak256(abi.encode(TokenRatioAction_TYPEHASH, o.tickWidth, o.token0RatioX64));
    }

    function hash(RebalanceAction memory o) internal pure returns (bytes32) {
        return keccak256(
            abi.encode(
                RebalanceAction_TYPEHASH,
                o.maxGasProportionX64,
                o.swapSlippageX64,
                o.liquiditySlippageX64,
                o.gteType,
                hash(o.tickOffsetGteAction),
                hash(o.priceOffsetGteAction),
                hash(o.tokenRatioGteAction),
                o.lteType,
                hash(o.tickOffsetLteAction),
                hash(o.priceOffsetLteAction),
                hash(o.tokenRatioLteAction)
            )
        );
    }

    function hash(RebalanceConfig memory o) internal pure returns (bytes32) {
        return keccak256(
            abi.encode(
                RebalanceConfig_TYPEHASH,
                hash(o.rebalanceCondition),
                hash(o.rebalanceAction),
                o.compoundFees,
                o.recurring
            )
        );
    }

    function hash(RangeOrderCondition memory o) internal pure returns (bytes32) {
        return keccak256(abi.encode(RangeOrderCondition_TYPEHASH, o.zeroToOne));
    }

    function hash(RangeOrderAction memory o) internal pure returns (bytes32) {
        return keccak256(
            abi.encode(RangeOrderAction_TYPEHASH, o.maxGasProportionX64, o.swapSlippageX64, o.withdrawSlippageX64)
        );
    }

    function hash(RangeOrderConfig memory o) internal pure returns (bytes32) {
        return keccak256(abi.encode(RangeOrderConfig_TYPEHASH, hash(o.condition), hash(o.action)));
    }

    function hash(FeeBasedCondition memory o) internal pure returns (bytes32) {
        return keccak256(abi.encode(FeeBasedCondition_TYPEHASH, o.minFeeEarnedUsdX64));
    }

    function hash(TimeBasedCondition memory o) internal pure returns (bytes32) {
        return keccak256(abi.encode(TimeBasedCondition_TYPEHASH, o.intervalInSecond));
    }

    function hash(AutoCompoundCondition memory o) internal pure returns (bytes32) {
        return keccak256(
            abi.encode(AutoCompoundCondition_TYPEHASH, o._type, hash(o.feeBasedCondition), hash(o.timeBasedCondition))
        );
    }

    function hash(AutoCompoundAction memory o) internal pure returns (bytes32) {
        return
            keccak256(
                abi.encode(AutoCompoundAction_TYPEHASH, o.maxGasProportionX64, o.poolSlippageX64, o.swapSlippageX64)
            );
    }

    function hash(AutoCompoundConfig memory o) internal pure returns (bytes32) {
        return keccak256(abi.encode(AutoCompoundConfig_TYPEHASH, hash(o.condition), hash(o.action)));
    }

    function hash(AutoExitAction memory o) internal pure returns (bytes32) {
        return keccak256(
            abi.encode(
                AutoExitAction_TYPEHASH,
                o.maxGasProportionX64,
                o.swapSlippageX64,
                o.liquiditySlippageX64,
                o.withdrawOnly,
                o.tokenOutAddress
            )
        );
    }

    function hash(AutoExitConfig memory o) internal pure returns (bytes32) {
        return keccak256(abi.encode(AutoExitConfig_TYPEHASH, hash(o.condition), hash(o.action)));
    }

    function hash(AutoHarvestAction memory o) internal pure returns (bytes32) {
        return keccak256(
            abi.encode(
                AutoHarvestAction_TYPEHASH,
                o.maxGasProportionX64,
                o.swapSlippageX64,
                o.liquiditySlippageX64,
                o.keepAsPaid,
                o.tokenOutAddress
            )
        );
    }

    function hash(AutoHarvestConfig memory o) internal pure returns (bytes32) {
        return keccak256(abi.encode(AutoHarvestConfig_TYPEHASH, o._type, hash(o.condition), hash(o.action)));
    }

    function hash(OrderConfig memory o) internal pure returns (bytes32) {
        return keccak256(
            abi.encode(
                OrderConfig_TYPEHASH,
                hash(o.rebalanceConfig),
                hash(o.rangeOrderConfig),
                hash(o.autoCompoundConfig),
                hash(o.autoExitConfig),
                hash(o.autoHarvestConfig)
            )
        );
    }

    function hash(PriceRef memory o) internal pure returns (bytes32) {
        return keccak256(abi.encode(PriceRef_TYPEHASH, o.token, o.nfpm, o.pairToken, o.fee, o.tickSpacing));
    }

    function hash(OrderV6 memory o) internal pure returns (bytes32) {
        return keccak256(
            abi.encode(
                Order_TYPEHASH,
                o.chainId,
                o.account,
                o.nfpmAddress,
                o.tokenId,
                o.orderType,
                hash(o.config),
                o.signatureTime,
                o.expiration,
                o.nonce,
                _hashRefs(o.priceRefs)
            )
        );
    }
}
