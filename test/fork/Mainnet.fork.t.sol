// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {IERC20Minimal} from "v4-core/src/interfaces/external/IERC20Minimal.sol";
import {FixedPoint128} from "v4-core/src/libraries/FixedPoint128.sol";
import {FullMath} from "v4-core/src/libraries/FullMath.sol";
import {LPFeeLibrary} from "v4-core/src/libraries/LPFeeLibrary.sol";
import {StateLibrary} from "v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {PoolModifyLiquidityTest} from "v4-core/src/test/PoolModifyLiquidityTest.sol";
import {PoolSwapTest} from "v4-core/src/test/PoolSwapTest.sol";
import {BalanceDelta} from "v4-core/src/types/BalanceDelta.sol";
import {Currency} from "v4-core/src/types/Currency.sol";
import {PoolId, PoolIdLibrary} from "v4-core/src/types/PoolId.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {ModifyLiquidityParams, SwapParams} from "v4-core/src/types/PoolOperation.sol";

import {Deploy} from "../../script/Deploy.s.sol";
import {HookMiner} from "../../script/HookMiner.sol";
import {MevAwareFeeHook} from "../../src/MevAwareFeeHook.sol";

/// @notice Deploys the hook exactly as the deployment script does (salt mined for the deterministic
///         deployment proxy) against the live Uniswap v4 PoolManager on Ethereum, then trades through it.
///         Needs ETH_RPC_URL; skipped otherwise. Any recent state works, no archive node is required.
contract MainnetForkTest is Test {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;

    IPoolManager internal constant POOL_MANAGER = IPoolManager(0x000000000004444c5dc75cB358380D2e3dE08A90);
    address internal constant CREATE2_DEPLOYER = 0x4e59b44847b379578588920cA78FbF26c0B4956C;
    address internal constant DAI = 0x6B175474E89094C44Da98b954EedeAC495271d0F;
    uint160 internal constant SQRT_PRICE_3000 = 4339505179874779672736325173248;

    MevAwareFeeHook internal hook;
    PoolKey internal key;
    PoolId internal id;
    PoolSwapTest internal swapRouter;
    PoolModifyLiquidityTest internal liquidityRouter;

    function setUp() public {
        string memory rpc = vm.envOr("ETH_RPC_URL", string(""));
        if (bytes(rpc).length == 0) {
            vm.skip(true);
            return;
        }
        vm.createSelectFork(rpc);
        // Pin the base fee: without it the forked block's base fee is visible to this contract but reads
        // as zero inside calls, which would make every swap look like it paid a priority fee.
        vm.fee(0.5 gwei);

        Deploy script = new Deploy();
        MevAwareFeeHook.Config memory config = script.configFromEnv();
        bytes memory initCode =
            abi.encodePacked(type(MevAwareFeeHook).creationCode, abi.encode(POOL_MANAGER, config));
        (address expected, bytes32 salt) = HookMiner.find(CREATE2_DEPLOYER, _flags(), initCode);
        (bool ok,) = CREATE2_DEPLOYER.call(abi.encodePacked(salt, initCode));
        require(ok && expected.code.length > 0, "deployment through the CREATE2 proxy failed");
        hook = MevAwareFeeHook(expected);

        swapRouter = new PoolSwapTest(POOL_MANAGER);
        liquidityRouter = new PoolModifyLiquidityTest(POOL_MANAGER);
        deal(address(this), 10_000 ether);
        deal(DAI, address(this), 30_000_000 ether);
        IERC20Minimal(DAI).approve(address(swapRouter), type(uint256).max);
        IERC20Minimal(DAI).approve(address(liquidityRouter), type(uint256).max);

        key = PoolKey(
            Currency.wrap(address(0)),
            Currency.wrap(DAI),
            LPFeeLibrary.DYNAMIC_FEE_FLAG,
            60,
            IHooks(address(hook))
        );
        id = key.toId();
        POOL_MANAGER.initialize(key, SQRT_PRICE_3000);
        liquidityRouter.modifyLiquidity{value: 2000 ether}(
            key, ModifyLiquidityParams(-887220, 887220, 54_772e18, 0), ""
        );
    }

    function _flags() private pure returns (uint160) {
        return uint160(0x10c8); // afterInitialize | beforeSwap | afterSwap | beforeSwapReturnDelta
    }

    function test_fork_deployedWithMinedAddress() public view {
        assertEq(uint160(address(hook)) & uint160((1 << 14) - 1), _flags());
        assertEq(address(hook.poolManager()), address(POOL_MANAGER));
        (, int24 tick,,) = POOL_MANAGER.getSlot0(id);
        (int24 recorded,,,) = hook.observations(id);
        assertEq(recorded, tick);
    }

    function test_fork_searcherSwapPaysTaxToLiquidityProviders() public {
        uint256 priority = 2 gwei;
        vm.txGasPrice(block.basefee + priority);
        uint256 tax = hook.previewTax(priority);
        assertGt(tax, 0);

        uint128 liquidity = POOL_MANAGER.getLiquidity(id);
        (uint256 growthBefore,) = POOL_MANAGER.getFeeGrowthGlobals(id);
        BalanceDelta d = _swap(false, -30_000 ether); // sell DAI for ETH: ETH is the unspecified output
        (uint256 growthAfter,) = POOL_MANAGER.getFeeGrowthGlobals(id);

        assertEq(growthAfter - growthBefore, FullMath.mulDiv(tax, FixedPoint128.Q128, liquidity));
        assertEq(d.amount1(), -30_000 ether);
        assertGt(d.amount0(), 0);
        assertEq(address(hook).balance, 0);
    }

    function test_fork_ordinarySwapPaysNoTax() public {
        vm.txGasPrice(block.basefee); // no priority fee
        (uint256 growthBefore,) = POOL_MANAGER.getFeeGrowthGlobals(id);
        _swap(false, -30_000 ether);
        (uint256 growthAfter,) = POOL_MANAGER.getFeeGrowthGlobals(id);
        assertEq(growthAfter, growthBefore);
    }

    function test_fork_feeRespondsToVolatility() public {
        vm.txGasPrice(block.basefee);
        vm.roll(block.number + 1);
        _swap(true, -20 ether); // about -200 ticks
        vm.roll(block.number + 1);
        assertGt(hook.previewFee(id), hook.baseFee());
    }

    function _swap(bool zeroForOne, int256 amountSpecified) private returns (BalanceDelta) {
        return swapRouter.swap{value: zeroForOne ? uint256(-amountSpecified) : 0}(
            key,
            SwapParams(
                zeroForOne,
                amountSpecified,
                zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
            ),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ""
        );
    }

    receive() external payable {}
}
