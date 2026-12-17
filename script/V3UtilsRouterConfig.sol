// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.0;

/// @notice Every chain V3UtilsRouter can be deployed to. To add one: add a `get` branch, then `make dryrun-v3router`.
/// RPC URLs and API keys are not here; they come from the environment (`RPC_<chainId>`, see sample.env).
library V3UtilsRouterConfig {
    enum Kind {
        Uni,
        AlgebraV1,
        Aerodrome,
        Ramses,
        Integral
    }

    struct Nfpm {
        address nfpm;
        Kind kind;
    }

    struct Chain {
        string name;
        address admin; // gets DEFAULT_ADMIN_ROLE + ADMIN_ROLE; must be a Safe with code on the chain
        address withdrawer; // gets WITHDRAWER_ROLE
        address[] operators; // each gets OPERATOR_ROLE
        address feeTaker;
        address swapRouter;
        address weth;
        uint8 nativeMode; // 0 WRAPPED (WETH9-style wrapper), 1 ENSHRINED (ERC20 view of native: Arc's USDC)
        Nfpm[] nfpms;
        address aeroGaugeFactory; // zero: no farm; else the farm goes on every Aerodrome-kind NFPM
        address aeroRewardToken; // AERO on Base, the leaf voter's RECEIPT_TOKEN (xAERO) elsewhere
        bool aeroCompound; // only AERO can be swapped, so only Base compounds
        string verifier; // forge verify-contract --verifier
        string verifierUrl; // empty: forge derives it from the chain id
    }

    /// @notice The Krystal Safe, at the same address on every chain.
    address internal constant SAFE = 0x9A99252A76f7B40Cbf2002a8dB2977C85fA306DF;
    address internal constant FEE_TAKER = 0x8E2A9D954e7c88a00d3571EeaB3d5E733a309426;
    /// @dev The wallets lp-auto-txn sends from; the same two hold OPERATOR_ROLE on V3Automation.
    address internal constant OPERATOR_1 = 0x4b82847C82087ea19418beD079966810f64f39f4;
    address internal constant OPERATOR_2 = 0x9729585607568Dcbf1f5f3802AfBf5B221702932;

    // Aero (MetaDEX03) is at the same addresses on every chain it is on.
    address internal constant AERO_NFPM = 0x4857DB576eE0e45F10525eC59527BfD10beeC60b;
    address internal constant AERO_GAUGE_FACTORY = 0xf437f62053ACB121665b8fDBfeA8F214FB8E589d;

    address internal constant OP_STACK_WETH = 0x4200000000000000000000000000000000000006;

    function get(uint256 chainId) internal pure returns (Chain memory c) {
        c = _defaults();
        if (chainId == 1) {
            c.name = "ethereum";
            c.swapRouter = 0x70270C228c5B4279d1578799926873aa72446CcD;
            c.weth = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;
            c.aeroRewardToken = 0x9e148C5716b5aAdCFD3B71cEAE9EE7a9e22C29E2;
        } else if (chainId == 10) {
            c.name = "optimism";
            c.swapRouter = 0xf6f2dafa542FefAae22187632Ef30D2dAa252b4e;
            c.weth = OP_STACK_WETH;
            c.aeroRewardToken = 0xbdEaeA5205d16f34Cb40038052d91235D87B4C54;
        } else if (chainId == 8453) {
            c.name = "base";
            c.swapRouter = 0x6fD481970744F9Bc0044a81859FD92431a2Dd67D;
            c.weth = OP_STACK_WETH;
            c.aeroRewardToken = 0x3f5bF3EdAc59d650D8fDf9657a71F2f904A3a4Ee;
            c.aeroCompound = true;
        } else if (chainId == 42161) {
            c.name = "arbitrum";
            c.swapRouter = 0x864F01c5E46b0712643B956BcA607bF883e0dbC5;
            c.weth = 0x82aF49447D8a07e3bd95BD0d56f35241523fBab1;
            c.aeroRewardToken = 0x436a085B2751cB87db270FFa66f8d698F87bEC82;
        } else if (chainId == 4663) {
            c.name = "robinhood";
            c.swapRouter = 0xeC04bAb6F0Fa7068a2eCD17EC70AA99b09e814b8;
            c.weth = 0x0Bd7D308f8E1639FAb988df18A8011f41EAcAD73;
            c.aeroRewardToken = 0x9e148C5716b5aAdCFD3B71cEAE9EE7a9e22C29E2;
            c.verifier = "blockscout";
            c.verifierUrl = "https://robinhoodchain.blockscout.com/api/";
        } else if (chainId == 5042) {
            c.name = "arc";
            c.swapRouter = 0x38b8b1BdF0dBB2E53c83A4cd6397837eF05F4364;
            c.weth = 0x3600000000000000000000000000000000000000;
            c.nativeMode = 1;
            c.aeroRewardToken = 0x20077cC0d5E385A0Fe9C91bbC7DC744f51559307;
        } else if (chainId == 99901) {
            c.name = "elysium";
            c.swapRouter = 0xbb3E4dFFcfa7079d0720BaB5792FF464259A4637;
            c.weth = 0xbA876237B0F021A6c6D852d6c26E107997cC5E81;
            c.aeroRewardToken = 0x9e148C5716b5aAdCFD3B71cEAE9EE7a9e22C29E2;
            c.verifier = "custom";
            c.verifierUrl = "https://elysium.kinetiq.xyz/explorer/api";
        } else {
            revert("chain not in V3UtilsRouterConfig");
        }
    }

    /// @dev What every chain shares: the roles, the fee taker, and Aero as the only NFPM.
    function _defaults() private pure returns (Chain memory c) {
        c.admin = SAFE;
        c.withdrawer = SAFE;
        c.operators = new address[](2);
        c.operators[0] = OPERATOR_1;
        c.operators[1] = OPERATOR_2;
        c.feeTaker = FEE_TAKER;
        c.nfpms = new Nfpm[](1);
        c.nfpms[0] = Nfpm(AERO_NFPM, Kind.Aerodrome);
        c.aeroGaugeFactory = AERO_GAUGE_FACTORY;
        c.verifier = "etherscan";
    }
}
