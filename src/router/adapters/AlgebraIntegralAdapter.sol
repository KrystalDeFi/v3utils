// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.0;

import {INonfungiblePositionManager as INfpm} from "../../Nfpm.sol";
import {PoolKey, Position} from "../RouterTypes.sol";
import {AdapterBase} from "./AdapterBase.sol";
import {PoolStateLib} from "./PoolStateLib.sol";

interface IIntegralNfpm {
    function factory() external view returns (address);

    function positions(uint256 tokenId)
        external
        view
        returns (
            uint88 nonce,
            address operator,
            address token0,
            address token1,
            address deployer,
            int24 tickLower,
            int24 tickUpper,
            uint128 liquidity,
            uint256 feeGrowthInside0LastX128,
            uint256 feeGrowthInside1LastX128,
            uint128 tokensOwed0,
            uint128 tokensOwed1
        );
}

interface IIntegralFarmingNfpm {
    function farmingCenter() external view returns (address);

    function tokenFarmedIn(uint256 tokenId) external view returns (address);
}

struct IncentiveKey {
    address rewardToken;
    address bonusRewardToken;
    address pool;
    uint256 nonce;
}

interface IFarmingCenter {
    function deposits(uint256 tokenId) external view returns (bytes32 incentiveId);

    function incentiveKeys(bytes32 incentiveId)
        external
        view
        returns (address rewardToken, address bonusRewardToken, address pool, uint256 nonce);

    function collectRewards(IncentiveKey memory key, uint256 tokenId)
        external
        returns (uint256 reward, uint256 bonusReward);

    function eternalFarming() external view returns (address);
}

/// @dev Algebra Integral v1.2.3+ eternal farming; earlier versions have none of these.
interface IEternalFarmingBuffer {
    function defaultFarmingBuffer() external view returns (uint64);

    function poolFarmingBuffer(address pool) external view returns (uint64);

    function isBufferExempt(address owner) external view returns (bool);

    function farms(uint256 tokenId, bytes32 incentiveId)
        external
        view
        returns (
            uint128 liquidity,
            int24 tickLower,
            int24 tickUpper,
            uint64 enteredTimestamp,
            uint256 innerRewardGrowth0,
            uint256 innerRewardGrowth1
        );
}

interface IIntegralFactory {
    function poolByPair(address tokenA, address tokenB) external view returns (address);

    function customPoolByPair(address deployer, address tokenA, address tokenB) external view returns (address);
}

interface IIntegralPool {
    function tickSpacing() external view returns (int24);
}

/// @notice Adapter for Algebra Integral NFPMs: a pool is identified by its `deployer` (address(0) for the default
/// pool, otherwise a custom-pool deployer), and `positions()` slot 5 is that deployer. `PoolKey.fee` is 0 (dynamic).
/// See `AdapterBase`.
contract AlgebraIntegralAdapter is AdapterBase {
    function _position(address nfpm, uint256 tokenId) internal view override returns (Position memory p) {
        (,, address token0, address token1, address deployer, int24 tickLower, int24 tickUpper, uint128 liquidity,,,,) =
            IIntegralNfpm(nfpm).positions(tokenId);
        address pool_ = _pool(nfpm, token0, token1, deployer);
        p.key = PoolKey({
            token0: token0, token1: token1, fee: 0, tickSpacing: IIntegralPool(pool_).tickSpacing(), deployer: deployer
        });
        p.tickLower = tickLower;
        p.tickUpper = tickUpper;
        p.liquidity = liquidity;
    }

    /// @dev A liquidity change on a farmed position credits its accrued farming rewards to whoever owns the NFT then
    /// (Algebra `FarmingCenter._updatePosition`), and only that owner can claim them: during a flow, the router. So
    /// they are collected first, credited to the account; the router may call `collectRewards` as the account's
    /// approved operator. An NFPM without a farming center never credits anyone. Within a v1.2.3 farming buffer they
    /// are left alone: collecting would forfeit them, and a flow that changes no liquidity (harvest, a quiet
    /// compound) would otherwise not touch them at all. Collecting is best effort: a farming that refuses (an ended or
    /// deactivated incentive) must never block a flow, withdrawals included.
    function beforeCustody(address nfpm, uint256 tokenId) external payable override onlyDelegateCall {
        address center = _farmedIn(nfpm, tokenId);
        if (center == address(0)) return;
        (bool ok, bytes memory ret) = _view(center, abi.encodeCall(IFarmingCenter.deposits, (tokenId)), 32);
        if (!ok) return;
        bytes32 incentiveId = abi.decode(ret, (bytes32));
        if (incentiveId == bytes32(0)) return;
        (ok, ret) = _view(center, abi.encodeCall(IFarmingCenter.incentiveKeys, (incentiveId)), 128);
        if (!ok) return;
        IncentiveKey memory key;
        (key.rewardToken, key.bonusRewardToken, key.pool, key.nonce) =
            abi.decode(ret, (address, address, address, uint256));
        if (_inFarmingBuffer(nfpm, center, key.pool, incentiveId, tokenId)) return;
        try IFarmingCenter(center).collectRewards(key, tokenId) {} catch {}
    }

    function checkNotFarming(address nfpm, uint256 tokenId) external payable override onlyDelegateCall {
        if (_farmedIn(nfpm, tokenId) != address(0)) revert FarmingPosition();
    }

    /// @dev The NFPM's farming center when `tokenId` is farmed in it, else zero.
    function _farmedIn(address nfpm, uint256 tokenId) private view returns (address center) {
        (bool ok, bytes memory ret) = _view(nfpm, abi.encodeCall(IIntegralFarmingNfpm.farmingCenter, ()), 32);
        if (!ok) return address(0);
        center = abi.decode(ret, (address));
        if (center == address(0)) return address(0);
        (ok, ret) = _view(nfpm, abi.encodeCall(IIntegralFarmingNfpm.tokenFarmedIn, (tokenId)), 32);
        if (!ok || abi.decode(ret, (address)) != center) return address(0);
    }

    /// @dev A center without `eternalFarming()` or a farming without `defaultFarmingBuffer()` predates the buffer:
    /// false. Once a buffer exists, any getter that fails counts as inside it: leaving the rewards in the farming is
    /// safe, collecting might forfeit them.
    function _inFarmingBuffer(address nfpm, address center, address pool_, bytes32 incentiveId, uint256 tokenId)
        private
        view
        returns (bool)
    {
        (bool ok, bytes memory ret) = _view(center, abi.encodeCall(IFarmingCenter.eternalFarming, ()), 32);
        if (!ok) return false;
        address farming = abi.decode(ret, (address));
        (ok, ret) = _view(farming, abi.encodeCall(IEternalFarmingBuffer.defaultFarmingBuffer, ()), 32);
        if (!ok) return false;
        uint256 buffer = abi.decode(ret, (uint64));
        (ok, ret) = _view(farming, abi.encodeCall(IEternalFarmingBuffer.poolFarmingBuffer, (pool_)), 32);
        if (!ok) return true;
        if (abi.decode(ret, (uint64)) != 0) buffer = abi.decode(ret, (uint64));
        if (buffer == 0) return false;
        (ok, ret) = _view(nfpm, abi.encodeWithSignature("ownerOf(uint256)", tokenId), 32);
        if (!ok) return true;
        (ok, ret) =
            _view(farming, abi.encodeCall(IEternalFarmingBuffer.isBufferExempt, (abi.decode(ret, (address)))), 32);
        if (!ok) return true;
        if (abi.decode(ret, (bool))) return false;
        (ok, ret) = _view(farming, abi.encodeCall(IEternalFarmingBuffer.farms, (tokenId, incentiveId)), 192);
        if (!ok) return true;
        (,,, uint64 entered,,) = abi.decode(ret, (uint128, int24, int24, uint64, uint256, uint256));
        return block.timestamp < entered + buffer;
    }

    /// @dev A staticcall that fails, rather than reverting, when the call reverts or returns fewer than `minLen` bytes.
    function _view(address target, bytes memory data, uint256 minLen) private view returns (bool ok, bytes memory ret) {
        (ok, ret) = target.staticcall(data);
        ok = ok && ret.length >= minLen;
    }

    function _tokens(address nfpm, uint256 tokenId) internal view override returns (address token0, address token1) {
        (,, token0, token1,,,,,,,,) = IIntegralNfpm(nfpm).positions(tokenId);
    }

    function pool(address nfpm, PoolKey calldata key) external payable onlyDelegateCall returns (address) {
        return _pool(nfpm, key);
    }

    function _pool(address nfpm, PoolKey memory key) internal view returns (address) {
        return _pool(nfpm, key.token0, key.token1, key.deployer);
    }

    function _pool(address nfpm, address token0, address token1, address deployer) private view returns (address) {
        IIntegralFactory factory = IIntegralFactory(IIntegralNfpm(nfpm).factory());
        return deployer == address(0)
            ? factory.poolByPair(token0, token1)
            : factory.customPoolByPair(deployer, token0, token1);
    }

    function poolState(address nfpm, PoolKey calldata key)
        external
        payable
        onlyDelegateCall
        returns (uint160 sqrtPriceX96, int24 tick, int24 tickSpacing)
    {
        return PoolStateLib.read(_pool(nfpm, key), bytes4(keccak256("globalState()")));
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
                INfpm.AlgebraIntegralMintParams({
                token0: key.token0,
                token1: key.token1,
                deployer: key.deployer,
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
