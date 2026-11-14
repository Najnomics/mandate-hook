// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;
import {Script, console2} from "forge-std/Script.sol";
import {stdJson} from "forge-std/StdJson.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {IUniswapV4Router04} from "hookmate/interfaces/router/IUniswapV4Router04.sol";
contract TestnetCrash is Script {
    using stdJson for string;
    function run() external {
        string memory dep = vm.readFile("deployments/1301.json");
        uint256 pk = vm.envUint("DEPLOYER_PRIVATE_KEY");
        IUniswapV4Router04 router = IUniswapV4Router04(payable(dep.readAddress(".swapRouter")));
        PoolKey memory key = PoolKey(
            Currency.wrap(dep.readAddress(".token0")),
            Currency.wrap(dep.readAddress(".token1")),
            3000, 60, IHooks(dep.readAddress(".hook"))
        );
        vm.startBroadcast(pk);
        // sell 9 mWETH (token1) → WETH price down
        router.swapExactTokensForTokens(9 ether, 0, false, key, "", vm.addr(pk), block.timestamp + 60);
        vm.stopBroadcast();
    }
}
