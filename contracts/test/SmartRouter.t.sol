// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {Deployers} from "lib/v4-core/test/utils/Deployers.sol";
import {IPoolManager} from "@uniswap/v4-core/interfaces/IPoolManager.sol";
import {IHooks} from "@uniswap/v4-core/interfaces/IHooks.sol";
import {PoolKey} from "@uniswap/v4-core/types/PoolKey.sol";
import {Currency, CurrencyLibrary} from "@uniswap/v4-core/types/Currency.sol";
import {TickMath} from "@uniswap/v4-core/libraries/TickMath.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {SmartRouter} from "../src/SmartRouter.sol";

contract SmartRouterTest is Test, Deployers {
    using CurrencyLibrary for Currency;

    SmartRouter router;
    PoolKey poolAB;   // token0 <-> token1
    PoolKey poolBC;   // token1 <-> token2  (for multi-hop: token0 → token1 → token2)
    PoolKey poolAB2;  // second token0 <-> token1 pool (for split routing)

    MockERC20 token0;
    MockERC20 token1;
    MockERC20 token2;

    uint256 constant STARTING_BALANCE = 1_000_000 ether;

    function setUp() public {
        // Deploy core contracts (PoolManager, etc.)
        deployFreshManagerAndRouters();

        router = new SmartRouter(manager);

        // Deploy tokens
        token0 = new MockERC20("Token0", "T0", 18);
        token1 = new MockERC20("Token1", "T1", 18);
        token2 = new MockERC20("Token2", "T2", 18);

        token0.mint(address(this), STARTING_BALANCE);
        token1.mint(address(this), STARTING_BALANCE);
        token2.mint(address(this), STARTING_BALANCE);

        token0.approve(address(router), type(uint256).max);
        token1.approve(address(router), type(uint256).max);
        token2.approve(address(router), type(uint256).max);

        Currency c0 = Currency.wrap(address(token0));
        Currency c1 = Currency.wrap(address(token1));
        Currency c2 = Currency.wrap(address(token2));

        // Pool A-B (0.3% fee, tick spacing 60)
        poolAB = PoolKey({
            currency0: c0,
            currency1: c1,
            fee: 3000,
            tickSpacing: 60,
            hooks: IHooks(address(0))
        });

        // Pool B-C (0.3% fee)
        poolBC = PoolKey({
            currency0: c1,
            currency1: c2,
            fee: 3000,
            tickSpacing: 60,
            hooks: IHooks(address(0))
        });

        // Second A-B pool with different fee (1% fee) for split routing test
        poolAB2 = PoolKey({
            currency0: c0,
            currency1: c1,
            fee: 10000,
            tickSpacing: 200,
            hooks: IHooks(address(0))
        });

        // Initialize all three pools at 1:1 price
        manager.initialize(poolAB,  SQRT_PRICE_1_1);
        manager.initialize(poolBC,  SQRT_PRICE_1_1);
        manager.initialize(poolAB2, SQRT_PRICE_1_1);

        // Add deep liquidity so swaps don't hit limits
        _addLiquidity(poolAB, 887220);
        _addLiquidity(poolBC, 887220);
        _addLiquidity(poolAB2, 887200);
    }

    // =========================================================
    // EXACT INPUT SINGLE
    // =========================================================

    function test_exactInputSingle_zeroForOne() public {
        uint128 amountIn = 1 ether;
        uint256 balBefore0 = token0.balanceOf(address(this));
        uint256 balBefore1 = token1.balanceOf(address(this));

        uint256 amountOut = router.exactInputSingle(
            SmartRouter.ExactInputSingleParams({
                key: poolAB,
                zeroForOne: true,
                amountIn: amountIn,
                amountOutMinimum: 0,
                sqrtPriceLimitX96: TickMath.MIN_SQRT_PRICE + 1,
                deadline: block.timestamp + 60,
                hookData: ""
            })
        );

        assertGt(amountOut, 0, "should receive token1");
        assertEq(token0.balanceOf(address(this)), balBefore0 - amountIn, "token0 spent");
        assertEq(token1.balanceOf(address(this)), balBefore1 + amountOut, "token1 received");
    }

    function test_exactInputSingle_revertsOnSlippage() public {
        vm.expectRevert();
        router.exactInputSingle(
            SmartRouter.ExactInputSingleParams({
                key: poolAB,
                zeroForOne: true,
                amountIn: 1 ether,
                amountOutMinimum: type(uint128).max, // impossible minimum
                sqrtPriceLimitX96: TickMath.MIN_SQRT_PRICE + 1,
                deadline: block.timestamp + 60,
                hookData: ""
            })
        );
    }

    function test_exactInputSingle_revertsAfterDeadline() public {
        vm.warp(block.timestamp + 3600); // advance 1 hour
        vm.expectRevert(SmartRouter.DeadlineExpired.selector);
        router.exactInputSingle(
            SmartRouter.ExactInputSingleParams({
                key: poolAB,
                zeroForOne: true,
                amountIn: 1 ether,
                amountOutMinimum: 0,
                sqrtPriceLimitX96: TickMath.MIN_SQRT_PRICE + 1,
                deadline: block.timestamp - 1, // already expired
                hookData: ""
            })
        );
    }

    // =========================================================
    // EXACT OUTPUT SINGLE
    // =========================================================

    function test_exactOutputSingle_zeroForOne() public {
        uint128 amountOut = 0.9 ether;
        uint256 balBefore0 = token0.balanceOf(address(this));
        uint256 balBefore1 = token1.balanceOf(address(this));

        uint256 amountIn = router.exactOutputSingle(
            SmartRouter.ExactOutputSingleParams({
                key: poolAB,
                zeroForOne: true,
                amountOut: amountOut,
                amountInMaximum: 2 ether,
                sqrtPriceLimitX96: TickMath.MIN_SQRT_PRICE + 1,
                deadline: block.timestamp + 60,
                hookData: ""
            })
        );

        assertGt(amountIn, 0, "should spend token0");
        assertEq(token1.balanceOf(address(this)), balBefore1 + amountOut, "received exact token1");
        assertEq(token0.balanceOf(address(this)), balBefore0 - amountIn, "spent token0");
    }

    // =========================================================
    // MULTI-HOP
    // =========================================================

    function test_exactInputMulti_twoHops() public {
        // token0 → token1 → token2
        SmartRouter.Hop[] memory path = new SmartRouter.Hop[](2);
        path[0] = SmartRouter.Hop({
            key: poolAB,
            zeroForOne: true,
            sqrtPriceLimitX96: TickMath.MIN_SQRT_PRICE + 1,
            hookData: ""
        });
        path[1] = SmartRouter.Hop({
            key: poolBC,
            zeroForOne: true,
            sqrtPriceLimitX96: TickMath.MIN_SQRT_PRICE + 1,
            hookData: ""
        });

        uint128 amountIn = 1 ether;
        uint256 bal0Before = token0.balanceOf(address(this));
        uint256 bal2Before = token2.balanceOf(address(this));

        uint256 amountOut = router.exactInputMulti(
            SmartRouter.ExactInputMultiParams({
                path: path,
                amountIn: amountIn,
                amountOutMinimum: 0,
                deadline: block.timestamp + 60
            })
        );

        assertGt(amountOut, 0, "should receive token2");
        assertEq(token0.balanceOf(address(this)), bal0Before - amountIn, "token0 fully spent");
        assertEq(token2.balanceOf(address(this)), bal2Before + amountOut, "token2 received");
        // token1 balance should be unchanged — it was intermediate and never left the pool
        // (flash accounting: no intermediate transfer happened)
    }

    function test_exactInputMulti_revertsWithSingleHop() public {
        SmartRouter.Hop[] memory path = new SmartRouter.Hop[](1);
        path[0] = SmartRouter.Hop({
            key: poolAB,
            zeroForOne: true,
            sqrtPriceLimitX96: TickMath.MIN_SQRT_PRICE + 1,
            hookData: ""
        });

        vm.expectRevert(SmartRouter.InvalidPath.selector);
        router.exactInputMulti(
            SmartRouter.ExactInputMultiParams({
                path: path,
                amountIn: 1 ether,
                amountOutMinimum: 0,
                deadline: block.timestamp + 60
            })
        );
    }

    // =========================================================
    // SPLIT ROUTING
    // =========================================================

    function test_split_50_50() public {
        uint128 amountIn = 2 ether;
        uint256 bal0Before = token0.balanceOf(address(this));
        uint256 bal1Before = token1.balanceOf(address(this));

        uint256 amountOut = router.split(
            SmartRouter.SplitParams({
                keyA: poolAB,
                keyB: poolAB2,
                zeroForOneA: true,
                zeroForOneB: true,
                amountIn: amountIn,
                amountOutMinimum: 0,
                splitBps: 5000, // 50/50
                sqrtPriceLimitA: TickMath.MIN_SQRT_PRICE + 1,
                sqrtPriceLimitB: TickMath.MIN_SQRT_PRICE + 1,
                deadline: block.timestamp + 60,
                hookDataA: "",
                hookDataB: ""
            })
        );

        assertGt(amountOut, 0, "should receive token1");
        assertEq(token0.balanceOf(address(this)), bal0Before - amountIn, "token0 fully spent");
        assertEq(token1.balanceOf(address(this)), bal1Before + amountOut, "token1 received from both pools");
    }

    function test_split_revertsOnInvalidBps() public {
        vm.expectRevert(SmartRouter.InvalidSplitBps.selector);
        router.split(
            SmartRouter.SplitParams({
                keyA: poolAB,
                keyB: poolAB2,
                zeroForOneA: true,
                zeroForOneB: true,
                amountIn: 1 ether,
                amountOutMinimum: 0,
                splitBps: 10000, // invalid
                sqrtPriceLimitA: TickMath.MIN_SQRT_PRICE + 1,
                sqrtPriceLimitB: TickMath.MIN_SQRT_PRICE + 1,
                deadline: block.timestamp + 60,
                hookDataA: "",
                hookDataB: ""
            })
        );
    }

    // =========================================================
    // IMSGSENDER
    // =========================================================

    function test_msgSender_zeroOutsideTransaction() public view {
        // Outside a swap, transient storage is cleared — returns address(0)
        assertEq(router.msgSender(), address(0));
    }

    // =========================================================
    // HELPERS
    // =========================================================

    function _addLiquidity(PoolKey memory key, int24 tickBound) internal {
        token0.approve(address(modifyLiquidityRouter), type(uint256).max);
        token1.approve(address(modifyLiquidityRouter), type(uint256).max);
        token2.approve(address(modifyLiquidityRouter), type(uint256).max);

        modifyLiquidityRouter.modifyLiquidity(
            key,
            IPoolManager.ModifyLiquidityParams({
                tickLower: -tickBound,
                tickUpper:  tickBound,
                liquidityDelta: 100_000 ether,
                salt: bytes32(0)
            }),
            ""
        );
    }
}
