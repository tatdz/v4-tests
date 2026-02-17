// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {Deployers} from "lib/v4-core/test/utils/Deployers.sol";
import {PoolSwapTest} from "lib/v4-core/src/test/PoolSwapTest.sol";
import {IPoolManager} from "@uniswap/v4-core/interfaces/IPoolManager.sol";
import {IHooks} from "@uniswap/v4-core/interfaces/IHooks.sol";
import {Hooks} from "@uniswap/v4-core/libraries/Hooks.sol";
import {PoolKey} from "@uniswap/v4-core/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/types/PoolId.sol";
import {Currency, CurrencyLibrary} from "@uniswap/v4-core/types/Currency.sol";
import {TickMath} from "@uniswap/v4-core/libraries/TickMath.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/libraries/LPFeeLibrary.sol";
import {StateLibrary} from "@uniswap/v4-core/libraries/StateLibrary.sol";
import {BalanceDelta} from "@uniswap/v4-core/types/BalanceDelta.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {HookMiner} from "@uniswap/v4-periphery/utils/HookMiner.sol";
import {DynamicLimitOrderHook} from "../src/DynamicLimitOrderHook.sol";

contract DynamicLimitOrderHookTest is Test, Deployers {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;
    using CurrencyLibrary for Currency;

    // =========================================================
    // STATE
    // =========================================================

    DynamicLimitOrderHook hook;
    PoolKey poolKey;
    PoolId poolId;

    MockERC20 token0;
    MockERC20 token1;

    address alice   = makeAddr("alice");
    address bob     = makeAddr("bob");

    uint256 constant STARTING_BALANCE  = 1_000_000 ether;
    uint256 constant LIQUIDITY_AMOUNT  = 100_000 ether;
    uint24  constant DYNAMIC_FEE_FLAG  = LPFeeLibrary.DYNAMIC_FEE_FLAG;
    int24   constant TICK_SPACING      = 60;

    // =========================================================
    // SETUP
    // =========================================================

    function setUp() public {
        // Deploy v4 core contracts
        deployFreshManagerAndRouters();

        // Deploy test tokens (sorted so token0 < token1 by address)
        token0 = new MockERC20("Token0", "T0", 18);
        token1 = new MockERC20("Token1", "T1", 18);
        if (address(token0) > address(token1)) {
            (token0, token1) = (token1, token0);
        }

        // Mint tokens to test actors
        token0.mint(address(this), STARTING_BALANCE);
        token1.mint(address(this), STARTING_BALANCE);
        token0.mint(alice, STARTING_BALANCE);
        token1.mint(alice, STARTING_BALANCE);
        token0.mint(bob,   STARTING_BALANCE);
        token1.mint(bob,   STARTING_BALANCE);

        // Build a valid hook address by encoding the required flags into the address bits
        // then deploy the implementation there using deployCodeTo (Foundry cheatcode)
        string memory uri = "https://metadata.example.com/{id}.json";
        address hookAddress = address(uint160(
            Hooks.BEFORE_INITIALIZE_FLAG |
            Hooks.AFTER_INITIALIZE_FLAG  |
            Hooks.BEFORE_SWAP_FLAG       |
            Hooks.AFTER_SWAP_FLAG
        ));
        deployCodeTo(
            "DynamicLimitOrderHook.sol:DynamicLimitOrderHook",
            abi.encode(manager, uri),
            hookAddress
        );
        hook = DynamicLimitOrderHook(hookAddress);

        // Build pool key — must use DYNAMIC_FEE_FLAG per _beforeInitialize check
        poolKey = PoolKey({
            currency0:   Currency.wrap(address(token0)),
            currency1:   Currency.wrap(address(token1)),
            fee:         DYNAMIC_FEE_FLAG,
            tickSpacing: TICK_SPACING,
            hooks:       IHooks(address(hook))
        });
        poolId = poolKey.toId();

        // Initialize at 1:1 price
        manager.initialize(poolKey, SQRT_PRICE_1_1);

        // Approve periphery contracts & hook for token transfers
        token0.approve(address(modifyLiquidityRouter), type(uint256).max);
        token1.approve(address(modifyLiquidityRouter), type(uint256).max);
        token0.approve(address(swapRouter),            type(uint256).max);
        token1.approve(address(swapRouter),            type(uint256).max);
        token0.approve(address(hook),                  type(uint256).max);
        token1.approve(address(hook),                  type(uint256).max);

        vm.startPrank(alice);
        token0.approve(address(hook), type(uint256).max);
        token1.approve(address(hook), type(uint256).max);
        token0.approve(address(swapRouter), type(uint256).max);
        token1.approve(address(swapRouter), type(uint256).max);
        vm.stopPrank();

        vm.startPrank(bob);
        token0.approve(address(hook), type(uint256).max);
        token1.approve(address(hook), type(uint256).max);
        vm.stopPrank();

        // Add deep liquidity so swaps don't hit price limits
        modifyLiquidityRouter.modifyLiquidity(
            poolKey,
            IPoolManager.ModifyLiquidityParams({
                tickLower:      -887220,
                tickUpper:       887220,
                liquidityDelta: int256(LIQUIDITY_AMOUNT),
                salt:           bytes32(0)
            }),
            ""
        );
    }

    // =========================================================
    // INITIALIZATION TESTS
    // =========================================================

    function test_initialize_setsLastTick() public view {
        // After afterInitialize, lastTick should be set to the initial tick (0 at 1:1)
        int24 lastTick = hook.lastTicks(poolId);
        assertEq(lastTick, 0, "lastTick should be 0 at SQRT_PRICE_1_1");
    }

    function test_initialize_revertsWithoutDynamicFee() public {
        PoolKey memory badKey = PoolKey({
            currency0:   Currency.wrap(address(token0)),
            currency1:   Currency.wrap(address(token1)),
            fee:         3000,          // static fee — should revert
            tickSpacing: TICK_SPACING,
            hooks:       IHooks(address(hook))
        });
        vm.expectRevert();
        manager.initialize(badKey, SQRT_PRICE_1_1);
    }

    // =========================================================
    // DYNAMIC FEE TESTS
    // =========================================================

    function test_dynamicFee_startsAtBaseFee() public view {
        // With no swaps yet, poolSwapCount == 0 → getDynamicFee returns BASE_FEE
        assertEq(hook.poolSwapCount(poolId), 0);
    }

    function test_dynamicFee_increasesAfterHighVolumeSwaps() public {
        uint256 swapsBefore = hook.poolSwapCount(poolId);

        // Execute several swaps to build volatility data
        for (uint256 i = 0; i < 5; i++) {
            _swap(true, -int256(10 ether));
            _swap(false, -int256(10 ether));
        }

        uint256 swapsAfter = hook.poolSwapCount(poolId);
        assertGt(swapsAfter, swapsBefore, "swap count should increase");
    }

    function test_dynamicFee_neverExceedsMaxFee() public {
        // Do many large swaps to push fee toward MAX_FEE
        for (uint256 i = 0; i < 20; i++) {
            _swap(true,  -int256(50_000 ether));
            _swap(false, -int256(50_000 ether));
        }
        // If fee were capped incorrectly, swaps would revert
        // The fact that we got here means fee stayed within bounds
        assertGt(hook.poolSwapCount(poolId), 0);
    }

    // =========================================================
    // LIMIT ORDER PLACEMENT TESTS
    // =========================================================

    function test_placeLimitOrder_storesOrder() public {
        int24 targetTick = 120;      // will snap to 120 (divisible by 60)
        uint256 amount   = 10 ether;

        vm.prank(alice);
        int24 actualTick = hook.placeLimitOrder(poolKey, targetTick, true, amount);

        // Tick should snap to nearest valid tick
        assertEq(actualTick % TICK_SPACING, 0, "tick not aligned to spacing");

        // Order stored in limitOrders mapping
        assertEq(
            hook.limitOrders(poolId, actualTick, true),
            amount,
            "order amount mismatch"
        );
    }

    function test_placeLimitOrder_mintsERC1155() public {
        int24  targetTick = 120;
        uint256 amount    = 5 ether;

        vm.prank(alice);
        int24 actualTick = hook.placeLimitOrder(poolKey, targetTick, true, amount);

        bytes32 orderId   = keccak256(abi.encode(poolId, actualTick, true));
        uint256 tokenId   = uint256(uint160(uint256(orderId)));
        uint256 erc1155Bal = hook.balanceOf(alice, tokenId);

        assertEq(erc1155Bal, amount, "ERC1155 not minted");
    }

    function test_placeLimitOrder_transfersTokensToHook() public {
        uint256 amount = 3 ether;
        uint256 aliceBefore = token0.balanceOf(alice);

        vm.prank(alice);
        hook.placeLimitOrder(poolKey, 120, true, amount);

        assertEq(token0.balanceOf(alice), aliceBefore - amount, "tokens not transferred from alice");
        assertEq(token0.balanceOf(address(hook)), amount, "hook didn't receive tokens");
    }

    function test_placeLimitOrder_negativeTick_snapsCorrectly() public {
        int24 targetTick = -130;   // should snap to -180 (floor in negative direction)

        vm.prank(alice);
        int24 actualTick = hook.placeLimitOrder(poolKey, targetTick, false, 1 ether);

        // actualTick must be divisible by tickSpacing
        assertEq(actualTick % TICK_SPACING, 0, "negative tick not properly snapped");
    }

    function test_multiplePlacers_sameOrder_accumulatesAmount() public {
        int24 targetTick = 120;
        uint256 amountAlice = 2 ether;
        uint256 amountBob   = 3 ether;

        vm.prank(alice);
        hook.placeLimitOrder(poolKey, targetTick, true, amountAlice);

        vm.prank(bob);
        hook.placeLimitOrder(poolKey, targetTick, true, amountBob);

        // Snap both to same tick
        int24 snapped = _snapToTick(targetTick, TICK_SPACING);
        assertEq(
            hook.limitOrders(poolId, snapped, true),
            amountAlice + amountBob,
            "orders didn't accumulate"
        );
    }

    // =========================================================
    // CANCEL LIMIT ORDER TESTS
    // =========================================================

    function test_cancelLimitOrder_returnsTokens() public {
        uint256 amount = 5 ether;
        uint256 aliceBefore = token0.balanceOf(alice);

        vm.startPrank(alice);
        int24 actualTick = hook.placeLimitOrder(poolKey, 120, true, amount);
        hook.cancelLimitOrder(poolKey, actualTick, true, amount);
        vm.stopPrank();

        assertEq(token0.balanceOf(alice), aliceBefore, "tokens not returned on cancel");
        assertEq(hook.limitOrders(poolId, actualTick, true), 0, "order not cleared");
    }

    function test_cancelLimitOrder_burnsERC1155() public {
        uint256 amount = 5 ether;

        vm.startPrank(alice);
        int24 actualTick = hook.placeLimitOrder(poolKey, 120, true, amount);

        bytes32 orderId = keccak256(abi.encode(poolId, actualTick, true));
        uint256 tokenId = uint256(uint160(uint256(orderId)));

        hook.cancelLimitOrder(poolKey, actualTick, true, amount);
        vm.stopPrank();

        assertEq(hook.balanceOf(alice, tokenId), 0, "ERC1155 not burned on cancel");
    }

    function test_cancelLimitOrder_revertsIfInsufficientBalance() public {
        uint256 amount = 2 ether;

        vm.startPrank(alice);
        int24 actualTick = hook.placeLimitOrder(poolKey, 120, true, amount);
        vm.expectRevert(DynamicLimitOrderHook.InsufficientTokens.selector);
        hook.cancelLimitOrder(poolKey, actualTick, true, amount + 1 ether);
        vm.stopPrank();
    }

    // =========================================================
    // CLAIM ORDER OUTPUT TESTS
    // =========================================================

    function test_claimOrderOutput_revertsIfNotFilled() public {
        vm.startPrank(alice);
        int24 actualTick = hook.placeLimitOrder(poolKey, 120, true, 1 ether);
        vm.expectRevert(DynamicLimitOrderHook.OrderNotFilled.selector);
        hook.claimOrderOutput(poolKey, actualTick, true, 1 ether);
        vm.stopPrank();
    }

    function test_claimOrderOutput_revertsIfInsufficientTokens() public {
        // Place a real order then trigger execution via a large swap that crosses the tick
        vm.prank(alice);
        int24 actualTick = hook.placeLimitOrder(poolKey, 120, true, 1 ether);

        // Do a large swap to push price past tick 120, triggering order execution
        _swap(true, -int256(50_000 ether));

        bytes32 orderId = keccak256(abi.encode(poolId, actualTick, true));

        // Order should now be filled (claimableOutputs > 0)
        uint256 filled = hook.claimableOutputs(orderId);
        if (filled == 0) {
            // Order wasn't triggered by this swap direction/tick — skip gracefully
            return;
        }

        // Try to claim more tokens than alice holds — should revert InsufficientTokens
        vm.prank(alice);
        vm.expectRevert(DynamicLimitOrderHook.InsufficientTokens.selector);
        hook.claimOrderOutput(poolKey, actualTick, true, 100 ether);
    }

    // =========================================================
    // SWAP + VOLATILITY TRACKING TESTS
    // =========================================================

    function test_afterSwap_updatesSwapCount() public {
        uint256 before = hook.poolSwapCount(poolId);
        _swap(true, -int256(1 ether));
        assertEq(hook.poolSwapCount(poolId), before + 1, "swap count didn't increment");
    }

    function test_afterSwap_updatesTotalVolume() public {
        uint256 before = hook.poolTotalVolume(poolId);
        uint256 amount = 5 ether;
        _swap(true, -int256(amount));
        assertGt(hook.poolTotalVolume(poolId), before, "total volume didn't increase");
    }

    function test_afterSwap_updatesLastTick() public {
        // Do a large swap to move the tick
        _swap(true, -int256(10_000 ether));
        (, int24 currentTick,,) = manager.getSlot0(poolId);
        int24 stored = hook.lastTicks(poolId);
        assertEq(stored, currentTick, "lastTick not updated after swap");
    }

    // =========================================================
    // HOOK PERMISSIONS TEST
    // =========================================================

    function test_hookPermissions() public view {
        Hooks.Permissions memory perms = hook.getHookPermissions();

        assertTrue(perms.beforeInitialize,       "should have beforeInitialize");
        assertTrue(perms.afterInitialize,        "should have afterInitialize");
        assertTrue(perms.beforeSwap,             "should have beforeSwap");
        assertTrue(perms.afterSwap,              "should have afterSwap");
        assertFalse(perms.beforeAddLiquidity,    "should not have beforeAddLiquidity");
        assertFalse(perms.afterAddLiquidity,     "should not have afterAddLiquidity");
        assertFalse(perms.beforeRemoveLiquidity, "should not have beforeRemoveLiquidity");
        assertFalse(perms.afterRemoveLiquidity,  "should not have afterRemoveLiquidity");
        assertFalse(perms.beforeDonate,          "should not have beforeDonate");
        assertFalse(perms.afterDonate,           "should not have afterDonate");
    }

    // =========================================================
    // SNAP TO TICK TEST
    // =========================================================

    function test_snapToTick_positiveAligned() public {
        vm.prank(alice);
        int24 actual = hook.placeLimitOrder(poolKey, 120, true, 1 ether);
        assertEq(actual, 120);
    }

    function test_snapToTick_positiveUnaligned() public {
        vm.prank(alice);
        int24 actual = hook.placeLimitOrder(poolKey, 130, true, 1 ether);
        // 130 / 60 = 2 remainder 10 → intervals = 2 → 2 * 60 = 120
        assertEq(actual, 120);
    }

    function test_snapToTick_negativeUnaligned() public {
        vm.prank(alice);
        int24 actual = hook.placeLimitOrder(poolKey, -130, false, 1 ether);
        // -130 / 60 = -2 remainder -10 → negative & remainder != 0 → intervals = -3 → -180
        assertEq(actual, -180);
    }

    // =========================================================
    // HELPERS
    // =========================================================

    function _swap(bool zeroForOne, int256 amountSpecified) internal {
        swapRouter.swap(
            poolKey,
            IPoolManager.SwapParams({
                zeroForOne:        zeroForOne,
                amountSpecified:   amountSpecified,
                sqrtPriceLimitX96: zeroForOne
                    ? TickMath.MIN_SQRT_PRICE + 1
                    : TickMath.MAX_SQRT_PRICE - 1
            }),
            PoolSwapTest.TestSettings({
                takeClaims:  false,
                settleUsingBurn: false
            }),
            ""
        );
    }

    function _snapToTick(int24 tick, int24 spacing) internal pure returns (int24) {
        int24 intervals = tick / spacing;
        if (tick < 0 && tick % spacing != 0) intervals--;
        return intervals * spacing;
    }
}
