// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {Script, console2} from "forge-std/Script.sol";
import {stdJson} from "forge-std/StdJson.sol";
import {IPayable} from "reactive-lib/interfaces/IPayable.sol";

import {MandateHook} from "src/MandateHook.sol";
import {MandateSentinelReactive} from "src/reactive/MandateSentinelReactive.sol";
import {MandateSentinelCallback, IMandateHookSentinel} from "src/reactive/MandateSentinelCallback.sol";
import {MockReactiveSystem} from "test/mocks/MockReactiveSystem.sol";

/// @notice anvil only: stands up the *real* RSC + callback contracts against a local emulation of Reactive Network.
///   - MockReactiveSystem is etched at the Reactive system address 0x8888…8888 (records subscriptions/callback requests)
///   - a second MockReactiveSystem plays the destination callback proxy
///   - frontend/scripts/reactive-relayer.mjs watches PoolManager.Swap logs, calls RSC.react() as 0x8888 and delivers
///     requested callbacks through the proxy, which reproduces the Lasna → callback-proxy flow end to end.
contract DeployLocalReactive is Script {
    using stdJson for string;

    address constant SYSTEM = 0x8888888888888888888888888888888888888888;

    function run() external {
        require(block.chainid == 31337, "anvil only");
        uint256 pk = vm.envUint("DEPLOYER_PRIVATE_KEY");
        string memory path = "deployments/31337.json";
        string memory dep = vm.readFile(path);
        MandateHook hook = MandateHook(dep.readAddress(".hook"));

        bytes memory sysCode = vm.getDeployedCode("MockReactiveSystem.sol:MockReactiveSystem");
        vm.etch(SYSTEM, sysCode); // local simulation
        vm.rpc("anvil_setCode", string.concat('["', vm.toString(SYSTEM), '","', vm.toString(sysCode), '"]'));

        vm.startBroadcast(pk);
        MockReactiveSystem proxy = new MockReactiveSystem();
        MandateSentinelReactive rsc = new MandateSentinelReactive(
            vm.addr(pk), 31337, dep.readAddress(".poolManager"), dep.readBytes32(".poolId"), 31337, 300, 50, 0, int24(dep.readInt(".centreTick"))
        );
        MandateSentinelCallback cb =
            new MandateSentinelCallback(IPayable(payable(address(proxy))), address(rsc), IMandateHookSentinel(address(hook)));
        rsc.setRecipient(address(cb));
        hook.setSentinel(address(cb), true);
        vm.stopBroadcast();

        vm.writeJson(vm.toString(address(rsc)), path, ".rsc");
        vm.writeJson(vm.toString(address(cb)), path, ".callback");
        vm.writeJson(vm.toString(address(proxy)), path, ".callbackProxy");
        vm.writeJson(vm.toString(SYSTEM), path, ".reactiveSystem");
        console2.log("RSC", address(rsc));
        console2.log("callback", address(cb));
        console2.log("proxy", address(proxy));
    }
}
