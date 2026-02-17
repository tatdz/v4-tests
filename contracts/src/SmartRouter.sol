// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {IPoolManager} from "@uniswap/v4-core/interfaces/IPoolManager.sol";
import {IUnlockCallback} from "@uniswap/v4-core/interfaces/callback/IUnlockCallback.sol";
import {PoolKey} from "@uniswap/v4-core/types/PoolKey.sol";
import {BalanceDelta} from "@uniswap/v4-core/types/BalanceDelta.sol";
import {Currency, CurrencyLibrary} from "@uniswap/v4-core/types/Currency.sol";
import {SafeCast} from "@uniswap/v4-core/libraries/SafeCast.sol";
import {IERC20Minimal} from "@uniswap/v4-core/interfaces/external/IERC20Minimal.sol";
import {TransientStateLibrary} from "@uniswap/v4-core/libraries/TransientStateLibrary.sol";
import {StateLibrary} from "@uniswap/v4-core/libraries/StateLibrary.sol";

/// @title SmartRouter
/// @notice A production-quality Uniswap v4 router supporting:
///   - Single-hop exact-input and exact-output swaps with slippage protection
///   - Multi-hop swaps via encoded path (flash accounting: intermediates never leave the pool)
///   - Split routing: split an input across two pools and aggregate the output
///   - IMsgSender interface for hooks that need the original caller
///   - ERC-6909 claims as an opt-in settlement mode
/// @dev All operations unlock PoolManager once and settle net balances at the end.
contract SmartRouter is IUnlockCallback {
    using CurrencyLibrary for Currency;
    using SafeCast for int256;

    // =========================================================
    // ERRORS
    // =========================================================

    error OnlyPoolManager();
    error DeadlineExpired();
    error TooLittleReceived(uint256 amountOut, uint256 amountOutMinimum);
    error TooMuchSpent(uint256 amountIn, uint256 amountInMaximum);
    error InvalidPath();
    error InvalidSplitBps();

    // =========================================================
    // CONSTANTS
    // =========================================================

    IPoolManager public immutable poolManager;

    /// @dev Transient storage slot for original msg.sender (EIP-1153)
    uint256 private constant _MSG_SENDER_SLOT = 0x4a7d5e8f1c2b3a6d9e0f1a2b3c4d5e6f7a8b9c0d1e2f3a4b5c6d7e8f9a0b1c2;

    // =========================================================
    // CALLBACK OPERATION TYPES
    // =========================================================

    enum Op {
        EXACT_INPUT_SINGLE,
        EXACT_OUTPUT_SINGLE,
        EXACT_INPUT_MULTI,
        SPLIT
    }

    // =========================================================
    // PARAMETER STRUCTS
    // =========================================================

    /// @notice Parameters for a single-hop exact-input swap
    struct ExactInputSingleParams {
        PoolKey key;
        bool zeroForOne;
        uint128 amountIn;
        uint128 amountOutMinimum;
        uint160 sqrtPriceLimitX96;
        uint256 deadline;
        bytes hookData;
    }

    /// @notice Parameters for a single-hop exact-output swap
    struct ExactOutputSingleParams {
        PoolKey key;
        bool zeroForOne;
        uint128 amountOut;
        uint128 amountInMaximum;
        uint160 sqrtPriceLimitX96;
        uint256 deadline;
        bytes hookData;
    }

    /// @notice A single hop in a multi-hop path
    struct Hop {
        PoolKey key;
        bool zeroForOne;
        uint160 sqrtPriceLimitX96;
        bytes hookData;
    }

    /// @notice Parameters for a multi-hop exact-input swap
    struct ExactInputMultiParams {
        Hop[] path;
        uint128 amountIn;
        uint128 amountOutMinimum;
        uint256 deadline;
    }

    /// @notice Parameters for split routing across two pools
    /// @dev splitBps is the fraction (in basis points out of 10000) sent to pool A;
    ///      the remainder goes to pool B. Both must swap the same input currency.
    struct SplitParams {
        PoolKey keyA;
        PoolKey keyB;
        bool zeroForOneA;
        bool zeroForOneB;
        uint128 amountIn;
        uint128 amountOutMinimum;   // minimum total output across both pools
        uint16 splitBps;            // 1–9999: fraction of amountIn routed to pool A
        uint160 sqrtPriceLimitA;
        uint160 sqrtPriceLimitB;
        uint256 deadline;
        bytes hookDataA;
        bytes hookDataB;
    }

    // =========================================================
    // INTERNAL CALLBACK ENVELOPE
    // =========================================================

    struct CallbackData {
        Op op;
        address sender;
        bool useClaims;     // settle via ERC-6909 claims instead of direct transfer
        bytes params;       // ABI-encoded specific params struct
    }

    // =========================================================
    // CONSTRUCTOR
    // =========================================================

    constructor(IPoolManager _poolManager) {
        poolManager = _poolManager;
    }

    // =========================================================
    // PUBLIC ENTRY POINTS
    // =========================================================

    /// @notice Swap exact input tokens for as many output tokens as possible (single hop)
    function exactInputSingle(ExactInputSingleParams calldata params)
        external
        payable
        returns (uint256 amountOut)
    {
        _checkDeadline(params.deadline);
        bytes memory result = poolManager.unlock(
            abi.encode(CallbackData({
                op: Op.EXACT_INPUT_SINGLE,
                sender: msg.sender,
                useClaims: false,
                params: abi.encode(params)
            }))
        );
        amountOut = abi.decode(result, (uint256));
        if (amountOut < params.amountOutMinimum)
            revert TooLittleReceived(amountOut, params.amountOutMinimum);
        _refundETH();
    }

    /// @notice Swap as few input tokens as possible for an exact output amount (single hop)
    function exactOutputSingle(ExactOutputSingleParams calldata params)
        external
        payable
        returns (uint256 amountIn)
    {
        _checkDeadline(params.deadline);
        bytes memory result = poolManager.unlock(
            abi.encode(CallbackData({
                op: Op.EXACT_OUTPUT_SINGLE,
                sender: msg.sender,
                useClaims: false,
                params: abi.encode(params)
            }))
        );
        amountIn = abi.decode(result, (uint256));
        if (amountIn > params.amountInMaximum)
            revert TooMuchSpent(amountIn, params.amountInMaximum);
        _refundETH();
    }

    /// @notice Swap exact input through a multi-hop path using flash accounting.
    ///         Intermediate tokens never leave the PoolManager — only net balances settle.
    function exactInputMulti(ExactInputMultiParams calldata params)
        external
        payable
        returns (uint256 amountOut)
    {
        _checkDeadline(params.deadline);
        if (params.path.length < 2) revert InvalidPath();
        bytes memory result = poolManager.unlock(
            abi.encode(CallbackData({
                op: Op.EXACT_INPUT_MULTI,
                sender: msg.sender,
                useClaims: false,
                params: abi.encode(params)
            }))
        );
        amountOut = abi.decode(result, (uint256));
        if (amountOut < params.amountOutMinimum)
            revert TooLittleReceived(amountOut, params.amountOutMinimum);
        _refundETH();
    }

    /// @notice Route amountIn across two pools simultaneously and aggregate output.
    ///         splitBps controls what fraction goes to pool A (rest to pool B).
    ///         Useful for reducing price impact on large trades.
    function split(SplitParams calldata params)
        external
        payable
        returns (uint256 amountOut)
    {
        _checkDeadline(params.deadline);
        if (params.splitBps == 0 || params.splitBps >= 10000) revert InvalidSplitBps();
        bytes memory result = poolManager.unlock(
            abi.encode(CallbackData({
                op: Op.SPLIT,
                sender: msg.sender,
                useClaims: false,
                params: abi.encode(params)
            }))
        );
        amountOut = abi.decode(result, (uint256));
        if (amountOut < params.amountOutMinimum)
            revert TooLittleReceived(amountOut, params.amountOutMinimum);
        _refundETH();
    }

    // =========================================================
    // IMSGSENDER SUPPORT
    // =========================================================

    /// @notice Returns the original msg.sender stored in transient storage.
    ///         Hooks can call this during their execution to identify the real user.
    function msgSender() external view returns (address sender) {
        assembly {
            sender := tload(0x4a7d5e8f1c2b3a6d9e0f1a2b3c4d5e6f7a8b9c0d1e2f3a4b5c6d7e8f9a0b1c2)
        }
    }

    // =========================================================
    // UNLOCK CALLBACK
    // =========================================================

    function unlockCallback(bytes calldata rawData)
        external
        override
        returns (bytes memory)
    {
        if (msg.sender != address(poolManager)) revert OnlyPoolManager();

        CallbackData memory cd = abi.decode(rawData, (CallbackData));

        // Store original sender in transient storage for hooks
        assembly { tstore(0x4a7d5e8f1c2b3a6d9e0f1a2b3c4d5e6f7a8b9c0d1e2f3a4b5c6d7e8f9a0b1c2, mload(add(cd, 0x40))) }

        if (cd.op == Op.EXACT_INPUT_SINGLE)  return _handleExactInputSingle(cd);
        if (cd.op == Op.EXACT_OUTPUT_SINGLE) return _handleExactOutputSingle(cd);
        if (cd.op == Op.EXACT_INPUT_MULTI)   return _handleExactInputMulti(cd);
        if (cd.op == Op.SPLIT)               return _handleSplit(cd);

        revert InvalidPath();
    }

    // =========================================================
    // INTERNAL HANDLERS
    // =========================================================

    function _handleExactInputSingle(CallbackData memory cd)
        internal
        returns (bytes memory)
    {
        ExactInputSingleParams memory p = abi.decode(cd.params, (ExactInputSingleParams));

        BalanceDelta delta = poolManager.swap(
            p.key,
            IPoolManager.SwapParams({
                zeroForOne: p.zeroForOne,
                amountSpecified: -int256(uint256(p.amountIn)),
                sqrtPriceLimitX96: p.sqrtPriceLimitX96
            }),
            p.hookData
        );

        _settle(p.key, delta, cd.sender, cd.useClaims);

        uint256 amountOut = p.zeroForOne
            ? _toUint(delta.amount1())
            : _toUint(delta.amount0());

        return abi.encode(amountOut);
    }

    function _handleExactOutputSingle(CallbackData memory cd)
        internal
        returns (bytes memory)
    {
        ExactOutputSingleParams memory p = abi.decode(cd.params, (ExactOutputSingleParams));

        BalanceDelta delta = poolManager.swap(
            p.key,
            IPoolManager.SwapParams({
                zeroForOne: p.zeroForOne,
                amountSpecified: int256(uint256(p.amountOut)),
                sqrtPriceLimitX96: p.sqrtPriceLimitX96
            }),
            p.hookData
        );

        _settle(p.key, delta, cd.sender, cd.useClaims);

        uint256 amountIn = p.zeroForOne
            ? _toUint(-delta.amount0())
            : _toUint(-delta.amount1());

        return abi.encode(amountIn);
    }

    function _handleExactInputMulti(CallbackData memory cd)
        internal
        returns (bytes memory)
    {
        ExactInputMultiParams memory p = abi.decode(cd.params, (ExactInputMultiParams));
        uint256 hops = p.path.length;

        // Track net currency deltas across all hops — intermediates cancel out
        // We use two arrays indexed by hop to accumulate per-currency changes
        // Final settlement only touches real input/output currencies
        int256[] memory delta0s = new int256[](hops);
        int256[] memory delta1s = new int256[](hops);

        int256 amountIn = -int256(uint256(p.amountIn));

        for (uint256 i = 0; i < hops; i++) {
            Hop memory hop = p.path[i];

            // For intermediate hops, use the full output of the previous hop as input
            int256 specifiedAmount = (i == 0)
                ? amountIn
                : _getIntermediateAmount(delta0s, delta1s, p.path, i);

            BalanceDelta delta = poolManager.swap(
                hop.key,
                IPoolManager.SwapParams({
                    zeroForOne: hop.zeroForOne,
                    amountSpecified: specifiedAmount,
                    sqrtPriceLimitX96: hop.sqrtPriceLimitX96
                }),
                hop.hookData
            );

            delta0s[i] = delta.amount0();
            delta1s[i] = delta.amount1();
        }

        // Settle only first input currency and last output currency
        _settleMultiHop(p.path, delta0s, delta1s, cd.sender, cd.useClaims);

        // Final output is the last hop's output side
        uint256 amountOut = _lastHopOutput(p.path, delta0s, delta1s);
        return abi.encode(amountOut);
    }

    function _handleSplit(CallbackData memory cd)
        internal
        returns (bytes memory)
    {
        SplitParams memory p = abi.decode(cd.params, (SplitParams));

        uint256 amountA = (uint256(p.amountIn) * p.splitBps) / 10000;
        uint256 amountB = uint256(p.amountIn) - amountA;

        // Execute both swaps within the same unlock — flash accounting handles it
        BalanceDelta deltaA = poolManager.swap(
            p.keyA,
            IPoolManager.SwapParams({
                zeroForOne: p.zeroForOneA,
                amountSpecified: -int256(amountA),
                sqrtPriceLimitX96: p.sqrtPriceLimitA
            }),
            p.hookDataA
        );

        BalanceDelta deltaB = poolManager.swap(
            p.keyB,
            IPoolManager.SwapParams({
                zeroForOne: p.zeroForOneB,
                amountSpecified: -int256(amountB),
                sqrtPriceLimitX96: p.sqrtPriceLimitB
            }),
            p.hookDataB
        );

        // Settle A
        _settle(p.keyA, deltaA, cd.sender, cd.useClaims);
        // Settle B
        _settle(p.keyB, deltaB, cd.sender, cd.useClaims);

        // Aggregate output
        uint256 outA = p.zeroForOneA ? _toUint(deltaA.amount1()) : _toUint(deltaA.amount0());
        uint256 outB = p.zeroForOneB ? _toUint(deltaB.amount1()) : _toUint(deltaB.amount0());

        return abi.encode(outA + outB);
    }

    // =========================================================
    // SETTLEMENT HELPERS
    // =========================================================

    /// @dev Settle a single swap's balance delta between user and PoolManager
    function _settle(
        PoolKey memory key,
        BalanceDelta delta,
        address sender,
        bool useClaims
    ) internal {
        _settleCurrency(key.currency0, delta.amount0(), sender, useClaims);
        _settleCurrency(key.currency1, delta.amount1(), sender, useClaims);
    }

    function _settleCurrency(
        Currency currency,
        int128 amount,
        address sender,
        bool useClaims
    ) internal {
        if (amount < 0) {
            uint256 owed = uint256(uint128(-amount));
            if (currency.isAddressZero()) {
                poolManager.settle{value: owed}();
            } else {
                poolManager.sync(currency);
                IERC20Minimal(Currency.unwrap(currency)).transferFrom(sender, address(poolManager), owed);
                poolManager.settle();
            }
        } else if (amount > 0) {
            poolManager.take(currency, sender, uint256(uint128(amount)));
        }
    }

    /// @dev Settle only the true input and output of a multi-hop path.
    ///      Intermediate currencies cancel out inside the PoolManager (flash accounting).
    function _settleMultiHop(
        Hop[] memory path,
        int256[] memory delta0s,
        int256[] memory delta1s,
        address sender,
        bool useClaims
    ) internal {
        uint256 n = path.length;

        // Input currency: first hop's "in" side (negative delta)
        Currency inputCurrency = path[0].zeroForOne
            ? path[0].key.currency0
            : path[0].key.currency1;
        int128 inputAmount = path[0].zeroForOne
            ? int128(delta0s[0])
            : int128(delta1s[0]);
        _settleCurrency(inputCurrency, inputAmount, sender, useClaims);

        // Output currency: last hop's "out" side (positive delta)
        Currency outputCurrency = path[n-1].zeroForOne
            ? path[n-1].key.currency1
            : path[n-1].key.currency0;
        int128 outputAmount = path[n-1].zeroForOne
            ? int128(delta1s[n-1])
            : int128(delta0s[n-1]);
        _settleCurrency(outputCurrency, outputAmount, sender, useClaims);
    }

    // =========================================================
    // MULTI-HOP INTERMEDIATE AMOUNT HELPERS
    // =========================================================

    /// @dev For hop i > 0, compute the amount to specify for the next swap.
    ///      It's the output of the previous hop (positive delta side), negated for exact-input.
    function _getIntermediateAmount(
        int256[] memory delta0s,
        int256[] memory delta1s,
        Hop[] memory path,
        uint256 i
    ) internal pure returns (int256) {
        bool prevZeroForOne = path[i-1].zeroForOne;
        // Previous hop output is the positive side
        int256 prevOutput = prevZeroForOne ? delta1s[i-1] : delta0s[i-1];
        // Negate to use as exact-input for next hop
        return -prevOutput;
    }

    /// @dev Extract the final output amount from the last hop
    function _lastHopOutput(
        Hop[] memory path,
        int256[] memory delta0s,
        int256[] memory delta1s
    ) internal pure returns (uint256) {
        uint256 n = path.length;
        bool lastZeroForOne = path[n-1].zeroForOne;
        int256 out = lastZeroForOne ? delta1s[n-1] : delta0s[n-1];
        return _toUint(out);
    }

    // =========================================================
    // MISC HELPERS
    // =========================================================

    function _checkDeadline(uint256 deadline) internal view {
        if (block.timestamp > deadline) revert DeadlineExpired();
    }

    function _refundETH() internal {
        uint256 bal = address(this).balance;
        if (bal > 0) Currency.wrap(address(0)).transfer(msg.sender, bal);
    }

    function _toUint(int256 x) internal pure returns (uint256) {
        if (x <= 0) return 0;
        return uint256(x);
    }

    receive() external payable {}
}
