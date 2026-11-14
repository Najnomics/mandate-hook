// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {Script, console2} from "forge-std/Script.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {HookMiner} from "@uniswap/v4-periphery/src/utils/HookMiner.sol";

import {Deployers} from "test/utils/Deployers.sol";
import {MandateHook} from "src/MandateHook.sol";
import {MandateLib} from "src/libraries/MandateLib.sol";
import {MandateLens} from "src/MandateLens.sol";

/// @notice Deploys mock mWETH/mUSDC, mines + deploys MandateHook via CREATE2, initialises the curated pool,
///         sets the initial range and seeds liquidity. Works on anvil (deploys v4 locally) and on chains with
///         canonical v4 deployments (Unichain Sepolia 1301, Ethereum Sepolia 11155111).
contract DeployMandate is Script, Deployers {
    address constant CREATE2_DEPLOYER = 0x4e59b44847b379578588920cA78FbF26c0B4956C;
    int24 constant SPACING = 60;
    uint24 constant FEE = 3000;

    function _etch(address target, bytes memory bytecode) internal override {
        if (block.chainid == 31337) {
            vm.rpc("anvil_setCode", string.concat('["', vm.toString(target), '","', vm.toString(bytecode), '"]'));
        } else {
            revert("etch unsupported");
        }
    }

    function run() external {
        uint256 pk = vm.envUint("DEPLOYER_PRIVATE_KEY");
        address deployer = vm.addr(pk);
        address curator = vm.envOr("CURATOR_ADDRESS", deployer);

        vm.startBroadcast(pk);
        deployArtifacts();

        MockERC20 weth = new MockERC20("Mandate Mock Wrapped Ether", "mWETH", 18);
        MockERC20 usdc = new MockERC20("Mandate Mock USD Coin", "mUSDC", 18);
        weth.mint(deployer, 1_000 ether);
        usdc.mint(deployer, 3_000_000 ether);

        bool wethIs0 = address(weth) < address(usdc);
        (Currency c0, Currency c1) = wethIs0
            ? (Currency.wrap(address(weth)), Currency.wrap(address(usdc)))
            : (Currency.wrap(address(usdc)), Currency.wrap(address(weth)));
        // price token1/token0 ~= 3000 if WETH is token0, else 1/3000. ln(3000)/ln(1.0001) ~= 80067
        int24 centre = wethIs0 ? int24(80040) : int24(-80100);

        MandateLib.Mandate memory m = MandateLib.Mandate({
            bandLower: centre - 6000,
            bandUpper: centre + 6000,
            minWidth: 600,
            maxWidth: 4800,
            epochLength: 1 hours,
            maxRebalancesPerEpoch: 3,
            maxShiftPerEpoch: 3000,
            maxOracleDeviation: 300,
            maxDrawdownBps: 400,
            maxStrikes: 2,
            exitWindow: 1 hours
        });
        MandateHook.Config memory cfg = MandateHook.Config({
            owner: deployer,
            curator: curator,
            minExitWindow: 10 minutes,
            oracleWindow: 5 minutes,
            sentinelCooldown: 30 minutes,
            quoteIsToken0: address(usdc) < address(weth), // drawdown measured in USDC terms
            name: "Mandate Vault mWETH/mUSDC",
            symbol: "mvWETH"
        });

        uint160 flags = uint160(
            Hooks.BEFORE_INITIALIZE_FLAG | Hooks.AFTER_INITIALIZE_FLAG | Hooks.BEFORE_ADD_LIQUIDITY_FLAG
                | Hooks.BEFORE_REMOVE_LIQUIDITY_FLAG | Hooks.AFTER_SWAP_FLAG
        );
        bytes memory args = abi.encode(poolManager, cfg, m);
        (address predicted, bytes32 salt) =
            HookMiner.find(CREATE2_DEPLOYER, flags, type(MandateHook).creationCode, args);
        // Call the canonical CREATE2 deployer explicitly so the address matches HookMiner on every chain.
        (bool okDeploy,) = CREATE2_DEPLOYER.call(abi.encodePacked(salt, type(MandateHook).creationCode, args));
        require(okDeploy && predicted.code.length > 0, "hook deploy failed");
        MandateHook hook = MandateHook(predicted);

        PoolKey memory key = PoolKey(c0, c1, FEE, SPACING, IHooks(address(hook)));
        poolManager.initialize(key, TickMath.getSqrtPriceAtTick(centre));
        hook.setInitialRange(centre - 1200, centre + 1200);

        weth.approve(address(hook), type(uint256).max);
        usdc.approve(address(hook), type(uint256).max);
        hook.deposit(wethIs0 ? 20 ether : 60_000 ether, wethIs0 ? 60_000 ether : 20 ether, 0, deployer);

        // swap approvals for the demo router
        weth.approve(address(swapRouter), type(uint256).max);
        usdc.approve(address(swapRouter), type(uint256).max);
        MandateLens lens = new MandateLens();
        vm.stopBroadcast();

        string memory o = "deploy";
        vm.serializeUint(o, "chainId", block.chainid);
        vm.serializeAddress(o, "poolManager", address(poolManager));
        vm.serializeAddress(o, "positionManager", address(positionManager));
        vm.serializeAddress(o, "swapRouter", address(swapRouter));
        vm.serializeAddress(o, "hook", address(hook));
        vm.serializeAddress(o, "lens", address(lens));
        vm.serializeAddress(o, "token0", Currency.unwrap(c0));
        vm.serializeAddress(o, "token1", Currency.unwrap(c1));
        vm.serializeAddress(o, "weth", address(weth));
        vm.serializeAddress(o, "usdc", address(usdc));
        vm.serializeAddress(o, "owner", deployer);
        vm.serializeAddress(o, "curator", curator);
        vm.serializeInt(o, "centreTick", centre);
        vm.serializeUint(o, "fee", FEE);
        vm.serializeInt(o, "tickSpacing", SPACING);
        string memory json = vm.serializeBytes32(o, "poolId", PoolId.unwrap(key.toId()));
        vm.writeJson(json, string.concat("deployments/", vm.toString(block.chainid), ".json"));

        console2.log("MandateHook", address(hook));
        console2.log("poolId");
        console2.logBytes32(PoolId.unwrap(key.toId()));
    }
}
