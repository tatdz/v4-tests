// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {BaseHook} from "@uniswap/v4-periphery/utils/BaseHook.sol";
import {ERC1155} from "@openzeppelin/contracts/token/ERC1155/ERC1155.sol";
import {IPoolManager} from "@uniswap/v4-core/interfaces/IPoolManager.sol";
import {Hooks} from "@uniswap/v4-core/libraries/Hooks.sol";
import {PoolKey} from "@uniswap/v4-core/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/types/PoolId.sol";
import {Currency, CurrencyLibrary} from "@uniswap/v4-core/types/Currency.sol";
import {BalanceDelta} from "@uniswap/v4-core/types/BalanceDelta.sol";
import {BeforeSwapDelta, BeforeSwapDeltaLibrary} from "@uniswap/v4-core/types/BeforeSwapDelta.sol";
import {ModifyLiquidityParams} from "@uniswap/v4-core/types/PoolOperation.sol";
import {StateLibrary} from "@uniswap/v4-core/libraries/StateLibrary.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/libraries/LPFeeLibrary.sol";
import {TickMath} from "@uniswap/v4-core/libraries/TickMath.sol";

interface IERC20Minimal {
    function balanceOf(address account) external view returns (uint256);
    function transfer(address recipient, uint256 amount) external returns (bool);
    function approve(address spender, uint256 amount) external returns (bool);
    function transferFrom(address from, address to, uint256 amount) external returns (bool);
}

contract DynamicLimitOrderHook is BaseHook, ERC1155 {
    using StateLibrary for IPoolManager;
    using LPFeeLibrary for uint24;
    using PoolIdLibrary for PoolKey;
    using CurrencyLibrary for Currency;

    // === DYNAMIC FEES ===
    uint256 public constant BASE_FEE = 3000;
    uint256 public constant MAX_FEE = 10000;
    uint256 public constant VOLATILITY_WINDOW = 20;

    mapping(PoolId => uint256) public poolSwapCount;
    mapping(PoolId => uint256) public poolTotalVolume;
    mapping(PoolId => uint256[VOLATILITY_WINDOW]) public priceImpacts;
    mapping(PoolId => uint256) public priceImpactIndex;

    // === LIMIT ORDERS ===
    mapping(PoolId => int24) public lastTicks;
    mapping(PoolId => mapping(int24 => mapping(bool => uint256))) public limitOrders;
    mapping(bytes32 => uint256) public claimableOutputs;
    mapping(bytes32 => uint256) public totalClaimTokens;

    error InvalidPool();
    error OrderNotFilled();
    error InsufficientTokens();

    constructor(IPoolManager _poolManager, string memory uri)
        BaseHook(_poolManager)
        ERC1155(uri)
    {}

    // =========================================================
    // HOOK PERMISSIONS
    // =========================================================

    function getHookPermissions() public pure override returns (Hooks.Permissions memory) {
        return Hooks.Permissions({
            beforeInitialize: true,
            afterInitialize: true,
            beforeSwap: true,
            afterSwap: true,
            beforeAddLiquidity: false,
            afterAddLiquidity: false,
            beforeRemoveLiquidity: false,
            afterRemoveLiquidity: false,
            beforeDonate: false,
            afterDonate: false,
            beforeSwapReturnDelta: false,
            afterSwapReturnDelta: false,
            afterAddLiquidityReturnDelta: false,
            afterRemoveLiquidityReturnDelta: false
        });
    }

    // =========================================================
    // INTERNAL HOOK OVERRIDES
    // =========================================================

    function _beforeInitialize(address, PoolKey calldata key, uint160)
        internal
        override
        returns (bytes4)
    {
        if (!key.fee.isDynamicFee()) revert InvalidPool();
        return BaseHook.beforeInitialize.selector;
    }

    function _afterInitialize(address, PoolKey calldata key, uint160, int24 tick)
        internal
        override
        returns (bytes4)
    {
        lastTicks[key.toId()] = tick;
        return BaseHook.afterInitialize.selector;
    }

    function _beforeSwap(
        address,
        PoolKey calldata key,
        IPoolManager.SwapParams calldata,
        bytes calldata
    ) internal override returns (bytes4, BeforeSwapDelta, uint24) {
        PoolId poolId = key.toId();
        uint24 fee = getDynamicFee(poolId);
        if (uint256(fee) > MAX_FEE) fee = uint24(MAX_FEE);
        uint24 feeFlag = fee | LPFeeLibrary.OVERRIDE_FEE_FLAG;
        return (BaseHook.beforeSwap.selector, BeforeSwapDeltaLibrary.ZERO_DELTA, feeFlag);
    }

    function _afterSwap(
        address,
        PoolKey calldata key,
        IPoolManager.SwapParams calldata params,
        BalanceDelta,
        bytes calldata
    ) internal override returns (bytes4, int128) {
        PoolId poolId = key.toId();
        (, int24 currentTick,,) = poolManager.getSlot0(poolId);
        lastTicks[poolId] = currentTick;

        bool shouldContinue;
        (shouldContinue,) = tryExecutingOrders(key, true);
        while (shouldContinue) {
            (, currentTick,,) = poolManager.getSlot0(poolId);
            lastTicks[poolId] = currentTick;
            (shouldContinue,) = tryExecutingOrders(key, true);
        }

        (shouldContinue,) = tryExecutingOrders(key, false);
        while (shouldContinue) {
            (, currentTick,,) = poolManager.getSlot0(poolId);
            lastTicks[poolId] = currentTick;
            (shouldContinue,) = tryExecutingOrders(key, false);
        }

        updateVolatilityData(poolId, params);
        return (BaseHook.afterSwap.selector, int128(0));
    }

    // =========================================================
    // DYNAMIC FEE LOGIC
    // =========================================================

    function getDynamicFee(PoolId poolId) internal view returns (uint24) {
        uint256 count = poolSwapCount[poolId];
        if (count == 0) return uint24(BASE_FEE);

        uint256 totalImpact = 0;
        uint256 window = count > VOLATILITY_WINDOW ? VOLATILITY_WINDOW : count;
        for (uint256 i = 0; i < window; i++) {
            totalImpact += priceImpacts[poolId][i];
        }
        uint256 avgImpact = totalImpact / window;
        uint256 feeAdjustment = (avgImpact * BASE_FEE) / 1000;
        uint256 fee = BASE_FEE + feeAdjustment;
        return fee > MAX_FEE ? uint24(MAX_FEE) : uint24(fee);
    }

    function updateVolatilityData(PoolId poolId, IPoolManager.SwapParams calldata params) internal {
        uint256 volume = uint256(
            params.amountSpecified < 0 ? -params.amountSpecified : params.amountSpecified
        );
        poolTotalVolume[poolId] += volume;
        poolSwapCount[poolId]++;
        uint256 impact = (volume * 100) / (poolTotalVolume[poolId] + 1);
        uint256 idx = priceImpactIndex[poolId] % VOLATILITY_WINDOW;
        priceImpacts[poolId][idx] = impact;
        priceImpactIndex[poolId]++;
    }

    // =========================================================
    // LIMIT ORDER EXECUTION
    // =========================================================

    function tryExecutingOrders(PoolKey calldata key, bool executeZeroForOne)
        internal
        returns (bool tryMore, int24 newTick)
    {
        (, int24 currentTick,,) = poolManager.getSlot0(key.toId());
        int24 lastTick = lastTicks[key.toId()];
        PoolId poolId = key.toId();

        if (currentTick > lastTick) {
            for (int24 tick = lastTick; tick < currentTick; tick += key.tickSpacing) {
                uint256 inputAmount = limitOrders[poolId][tick][true];
                if (inputAmount > 0) {
                    executeOrder(key, tick, true, inputAmount);
                    return (true, currentTick);
                }
            }
        } else if (currentTick < lastTick) {
            for (int24 tick = lastTick; tick > currentTick; tick -= key.tickSpacing) {
                uint256 inputAmount = limitOrders[poolId][tick][false];
                if (inputAmount > 0) {
                    executeOrder(key, tick, false, inputAmount);
                    return (true, currentTick);
                }
            }
        }
        return (false, currentTick);
    }

    function executeOrder(PoolKey calldata key, int24 tick, bool zeroForOne, uint256 amount)
        internal
    {
        PoolId poolId = key.toId();
        bytes32 orderId = keccak256(abi.encode(poolId, tick, zeroForOne));

        IPoolManager.SwapParams memory params = IPoolManager.SwapParams({
            zeroForOne: zeroForOne,
            amountSpecified: -int256(amount),
            sqrtPriceLimitX96: TickMath.getSqrtPriceAtTick(tick)
        });

        BalanceDelta delta = poolManager.swap(key, params, "");

        if (delta.amount0() < 0) _settle(key.currency0, uint128(-delta.amount0()));
        if (delta.amount1() < 0) _settle(key.currency1, uint128(-delta.amount1()));
        if (delta.amount0() > 0) _take(key.currency0, uint128(delta.amount0()));
        if (delta.amount1() > 0) _take(key.currency1, uint128(delta.amount1()));

        uint256 outputAmount = zeroForOne
            ? uint256(int256(delta.amount1()))
            : uint256(int256(delta.amount0()));
        claimableOutputs[orderId] += outputAmount;
        limitOrders[poolId][tick][zeroForOne] -= amount;
    }

    // =========================================================
    // USER FUNCTIONS
    // =========================================================

    function placeLimitOrder(
        PoolKey calldata key,
        int24 targetTick,
        bool zeroForOne,
        uint256 amount
    ) external returns (int24 actualTick) {
        actualTick = snapToTick(targetTick, key.tickSpacing);
        PoolId poolId = key.toId();
        bytes32 orderId = keccak256(abi.encode(poolId, actualTick, zeroForOne));
        totalClaimTokens[orderId] += amount;
        _mint(msg.sender, uint256(uint160(uint256(orderId))), amount, "");
        Currency inputToken = zeroForOne ? key.currency0 : key.currency1;
        IERC20Minimal(Currency.unwrap(inputToken)).transferFrom(msg.sender, address(this), amount);
        limitOrders[poolId][actualTick][zeroForOne] += amount;
    }

    function cancelLimitOrder(
        PoolKey calldata key,
        int24 targetTick,
        bool zeroForOne,
        uint256 amount
    ) external {
        int24 actualTick = snapToTick(targetTick, key.tickSpacing);
        bytes32 orderId = keccak256(abi.encode(key.toId(), actualTick, zeroForOne));
        uint256 userBalance = balanceOf(msg.sender, uint256(uint160(uint256(orderId))));
        if (userBalance < amount) revert InsufficientTokens();
        limitOrders[key.toId()][actualTick][zeroForOne] -= amount;
        totalClaimTokens[orderId] -= amount;
        _burn(msg.sender, uint256(uint160(uint256(orderId))), amount);
        Currency inputToken = zeroForOne ? key.currency0 : key.currency1;
        IERC20Minimal(Currency.unwrap(inputToken)).transfer(msg.sender, amount);
    }

    function claimOrderOutput(
        PoolKey calldata key,
        int24 targetTick,
        bool zeroForOne,
        uint256 claimAmount
    ) external {
        int24 actualTick = snapToTick(targetTick, key.tickSpacing);
        bytes32 orderId = keccak256(abi.encode(key.toId(), actualTick, zeroForOne));
        uint256 totalOutput = claimableOutputs[orderId];
        if (totalOutput == 0) revert OrderNotFilled();
        uint256 userTokens = balanceOf(msg.sender, uint256(uint160(uint256(orderId))));
        if (userTokens < claimAmount) revert InsufficientTokens();
        uint256 userShare = (claimAmount * totalOutput) / totalClaimTokens[orderId];
        claimableOutputs[orderId] -= userShare;
        totalClaimTokens[orderId] -= claimAmount;
        _burn(msg.sender, uint256(uint160(uint256(orderId))), claimAmount);
        Currency outputToken = zeroForOne ? key.currency1 : key.currency0;
        IERC20Minimal(Currency.unwrap(outputToken)).transfer(msg.sender, userShare);
    }

    // =========================================================
    // HELPERS
    // =========================================================

    function snapToTick(int24 tick, int24 tickSpacing) internal pure returns (int24) {
        int24 intervals = tick / tickSpacing;
        if (tick < 0 && tick % tickSpacing != 0) intervals--;
        return intervals * tickSpacing;
    }

    function _settle(Currency currency, uint128 amount) internal {
        poolManager.sync(currency);
        currency.transfer(address(poolManager), amount);
        poolManager.settle();
    }

    function _take(Currency currency, uint128 amount) internal {
        poolManager.take(currency, address(this), amount);
    }
}
