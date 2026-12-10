// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.0;

import {INonfungiblePositionManager as INfpm} from "../../Nfpm.sol";
import {PoolKey, Position} from "../RouterTypes.sol";
import {AdapterBase} from "./AdapterBase.sol";
import {PoolStateLib} from "./PoolStateLib.sol";
import {UniOracleLib} from "../price/UniOracleLib.sol";

interface IRamsesNfpm {
    /// @dev The pool deployer (the NFPM has no `factory()`).
    function deployer() external view returns (address);

    function positions(uint256 tokenId)
        external
        view
        returns (
            address token0,
            address token1,
            int24 tickSpacing,
            int24 tickLower,
            int24 tickUpper,
            uint128 liquidity,
            uint256 feeGrowthInside0LastX128,
            uint256 feeGrowthInside1LastX128,
            uint128 tokensOwed0,
            uint128 tokensOwed1
        );

    function getReward(uint256 tokenId, address[] calldata tokens) external payable;
}

interface IRamsesVoter {
    function ram() external view returns (address);
    function xRam() external view returns (address);
}

interface IRamsesDeployer {
    function RamsesV3Factory() external view returns (address);
}

interface IRamsesFactory {
    function getPool(address tokenA, address tokenB, int24 tickSpacing) external view returns (address);
}

/// @notice Adapter for Ramses V3 NFPMs: `positions()` has no nonce or operator and carries the tickSpacing; a mint
/// is keyed by `tickSpacing` (the pool must already exist). The NFPM has no `factory()`; the pool is found through
/// `deployer().RamsesV3Factory().getPool`. `PoolKey.fee` is 0. See `AdapterBase`.
contract RamsesV3Adapter is AdapterBase {
    /// @dev Oracle cardinality every pool this adapter serves is grown to (`ceil(1.25 x 60 / blockTime)` per chain).
    uint16 public immutable observationTarget;
    /// @dev The gauge reward tokens the NFPM claims; zero when the chain's NFPMs have no voter.
    address public immutable ram;
    address public immutable xRam;

    constructor(uint16 observationTarget_, address voter) {
        observationTarget = observationTarget_;
        ram = voter == address(0) ? address(0) : IRamsesVoter(voter).ram();
        xRam = voter == address(0) ? address(0) : IRamsesVoter(voter).xRam();
    }

    /// @dev `increaseLiquidity`/`decreaseLiquidity` claim the position's RAM/xRAM gauge rewards for whoever owns the
    /// NFT then: during a flow, the router. So they are claimed first, paid to the account; the router may call
    /// `getReward` as the account's approved operator. It reverts on a pool with no gauge, so it is tried.
    function beforeCustody(address nfpm, uint256 tokenId) external payable override onlyDelegateCall {
        if (ram == address(0)) return;
        address[] memory tokens = new address[](2);
        tokens[0] = ram;
        tokens[1] = xRam;
        try IRamsesNfpm(nfpm).getReward(tokenId, tokens) {} catch {}
    }

    function _position(address nfpm, uint256 tokenId) internal view override returns (Position memory p) {
        (address token0, address token1, int24 tickSpacing, int24 tickLower, int24 tickUpper, uint128 liquidity,,,,) =
            IRamsesNfpm(nfpm).positions(tokenId);
        p.key = PoolKey({token0: token0, token1: token1, fee: 0, tickSpacing: tickSpacing, deployer: address(0)});
        p.tickLower = tickLower;
        p.tickUpper = tickUpper;
        p.liquidity = liquidity;
    }

    function pool(address nfpm, PoolKey calldata key) external payable onlyDelegateCall returns (address) {
        return _pool(nfpm, key);
    }

    function _pool(address nfpm, PoolKey memory key) internal view returns (address) {
        address factory = IRamsesDeployer(IRamsesNfpm(nfpm).deployer()).RamsesV3Factory();
        return IRamsesFactory(factory).getPool(key.token0, key.token1, key.tickSpacing);
    }

    function ensureObservations(address nfpm, PoolKey calldata key)
        external
        payable
        onlyDelegateCall
        returns (address pool_, bool ready)
    {
        pool_ = _pool(nfpm, key);
        if (pool_ == address(0)) revert TwapUnavailable(address(0));
        ready = UniOracleLib.ensure(pool_, observationTarget);
    }

    function poolTicks(address pool_) external view returns (int24 spot, int24 twap) {
        return UniOracleLib.ticks(pool_);
    }

    function poolState(address nfpm, PoolKey calldata key)
        external
        payable
        onlyDelegateCall
        returns (uint160 sqrtPriceX96, int24 tick, int24 tickSpacing)
    {
        return PoolStateLib.read(_pool(nfpm, key), bytes4(keccak256("slot0()")));
    }

    function mint(
        address nfpm,
        PoolKey calldata key,
        int24 tickLower,
        int24 tickUpper,
        uint256 amount0,
        uint256 amount1,
        address recipient,
        uint256 deadline
    ) external payable onlyDelegateCall returns (uint256 tokenId, uint128 liquidity, uint256 used0, uint256 used1) {
        _approvePair(nfpm, key, amount0, amount1);
        (tokenId, liquidity, used0, used1) = INfpm(nfpm)
            .mint(
                INfpm.RamsesV3MintParams({
                token0: key.token0,
                token1: key.token1,
                tickSpacing: key.tickSpacing,
                tickLower: tickLower,
                tickUpper: tickUpper,
                amount0Desired: amount0,
                amount1Desired: amount1,
                amount0Min: 0,
                amount1Min: 0,
                recipient: recipient,
                deadline: deadline
            })
            );
        _resetApprovals(nfpm, key);
    }
}
