// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.0;

import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {IUniswapV3Pool} from "v3-core/interfaces/IUniswapV3Pool.sol";

/// @dev Swap router stand-in. Pays `amountOut` of `tokenOut` to the caller from a balance the test dealt it.
/// Native `tokenIn` (address(0)) is paid by `msg.value`.
contract MockSwapRouter {
    using SafeERC20 for IERC20;

    error Rejected();

    /// @dev Pulls the caller's full allowance of `tokenIn`.
    function swap(address tokenIn, address tokenOut, uint256 amountOut) external payable {
        if (tokenIn != address(0)) {
            uint256 amountIn = IERC20(tokenIn).allowance(msg.sender, address(this));
            IERC20(tokenIn).safeTransferFrom(msg.sender, address(this), amountIn);
        }
        IERC20(tokenOut).safeTransfer(msg.sender, amountOut);
    }

    /// @dev Pulls the caller's full allowance of `tokenIn` and pays `amountIn * num / den` of `tokenOut`: a swap at a
    /// fixed price, for tests that need an honest or a short fill of whatever amount the flow holds.
    function swapAt(address tokenIn, address tokenOut, uint256 num, uint256 den) external payable {
        uint256 amountIn = IERC20(tokenIn).allowance(msg.sender, address(this));
        IERC20(tokenIn).safeTransferFrom(msg.sender, address(this), amountIn);
        IERC20(tokenOut).safeTransfer(msg.sender, amountIn * num / den);
    }

    /// @dev `swapAt`, then calls `target` with `data` before returning: operator-chosen code running mid-flow (R1).
    function swapAtAndCall(
        address tokenIn,
        address tokenOut,
        uint256 num,
        uint256 den,
        address target,
        bytes calldata data
    ) external payable {
        uint256 amountIn = IERC20(tokenIn).allowance(msg.sender, address(this));
        IERC20(tokenIn).safeTransferFrom(msg.sender, address(this), amountIn);
        IERC20(tokenOut).safeTransfer(msg.sender, amountIn * num / den);
        (bool ok, bytes memory ret) = target.call(data);
        if (!ok) {
            assembly {
                revert(add(ret, 32), mload(ret))
            }
        }
    }

    /// @dev Pulls only `amountIn` of `tokenIn`, leaving any extra allowance in place.
    function swapExact(address tokenIn, uint256 amountIn, address tokenOut, uint256 amountOut) external payable {
        IERC20(tokenIn).safeTransferFrom(msg.sender, address(this), amountIn);
        IERC20(tokenOut).safeTransfer(msg.sender, amountOut);
    }

    /// @dev Pulls more than the caller approved (and so fails), to show the approval is exact.
    function swapGreedy(address tokenIn, uint256 amountIn) external {
        IERC20(tokenIn).safeTransferFrom(msg.sender, address(this), amountIn);
    }

    /// @dev Pulls the caller's full allowance of `tokenIn` and pays `amountOut` of native back, as an aggregator
    /// route ending in native does (from a native balance the test dealt it).
    function swapToNative(address tokenIn, uint256 amountOut) external {
        uint256 amountIn = IERC20(tokenIn).allowance(msg.sender, address(this));
        IERC20(tokenIn).safeTransferFrom(msg.sender, address(this), amountIn);
        (bool ok, bytes memory ret) = msg.sender.call{value: amountOut}("");
        if (!ok) {
            assembly {
                revert(add(ret, 32), mload(ret))
            }
        }
    }

    /// @dev A swap that is also a sandwich: pulls exactly `amountIn` of `tokenIn`, pays `amountOut` of `tokenOut`
    /// (an honest fill), then moves `pool` to `limit` with a real swap from its own balance, in the middle of the
    /// caller's flow. For tests of a move too small for the spot gate that still has to be caught by the value check.
    function swapAndPush(
        address tokenIn,
        uint256 amountIn,
        address tokenOut,
        uint256 amountOut,
        address pool,
        bool zeroForOne,
        uint160 limit
    ) external payable {
        IERC20(tokenIn).safeTransferFrom(msg.sender, address(this), amountIn);
        IERC20(tokenOut).safeTransfer(msg.sender, amountOut);
        IUniswapV3Pool(pool).swap(address(this), zeroForOne, int256(1e30), limit, abi.encode(pool));
    }

    function uniswapV3SwapCallback(int256 d0, int256 d1, bytes calldata data) external {
        address pool = abi.decode(data, (address));
        require(msg.sender == pool, "pool");
        if (d0 > 0) IERC20(IUniswapV3Pool(pool).token0()).safeTransfer(msg.sender, uint256(d0));
        if (d1 > 0) IERC20(IUniswapV3Pool(pool).token1()).safeTransfer(msg.sender, uint256(d1));
    }

    function fail() external pure {
        revert Rejected();
    }
}
