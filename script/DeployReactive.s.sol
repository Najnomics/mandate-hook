// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {Script, console2} from "forge-std/Script.sol";
import {stdJson} from "forge-std/StdJson.sol";
import {IPayable} from "reactive-lib/interfaces/IPayable.sol";

import {MandateHook} from "src/MandateHook.sol";
import {MandateSentinelReactive} from "src/reactive/MandateSentinelReactive.sol";
import {MandateSentinelCallback, IMandateHookSentinel} from "src/reactive/MandateSentinelCallback.sol";

/// @notice Step A (run on Reactive Lasna, chain 5318007): deploy the RSC watching the Unichain Sepolia pool.
///   ORIGIN_CHAIN_ID=1301 forge script script/DeployReactive.s.sol:DeployRSC --rpc-url $LASNA_RPC --broadcast
contract DeployRSC is Script {
    using stdJson for string;

    uint256 constant CRON1000 = 0xe20b31294d84c3661ddc8f423abb9c70310d0cf172aa2714ead78029b325e3f4;

    function run() external {
        uint256 pk = vm.envUint("DEPLOYER_PRIVATE_KEY");
        uint256 origin = vm.envOr("ORIGIN_CHAIN_ID", uint256(1301));
        uint256 dest = vm.envOr("DEST_CHAIN_ID", uint256(1301));
        string memory dep = vm.readFile(string.concat("deployments/", vm.toString(origin), ".json"));
        uint256 fund = vm.envOr("RSC_FUNDING_WEI", uint256(0.5 ether));
        bool cron = vm.envOr("ENABLE_CRON", false);

        vm.startBroadcast(pk);
        MandateSentinelReactive rsc = new MandateSentinelReactive{value: fund}(
            vm.addr(pk),
            origin,
            dep.readAddress(".poolManager"),
            dep.readBytes32(".poolId"),
            dest,
            uint24(vm.envOr("SHOCK_TICKS", uint256(300))),
            uint64(vm.envOr("WINDOW_BLOCKS", uint256(50))),
            cron ? CRON1000 : 0,
            int24(dep.readInt(".centreTick"))
        );
        vm.stopBroadcast();
        console2.log("MandateSentinelReactive (Lasna)", address(rsc));
        vm.writeFile(string.concat("deployments/rsc-", vm.toString(origin), ".txt"), vm.toString(address(rsc)));
    }
}

/// @notice Step B (run on the destination, e.g. Unichain Sepolia): deploy the callback contract, register it as a
///         hook sentinel. Then Step C: `cast send $RSC "setRecipient(address)" $CALLBACK` on Lasna.
contract DeployCallback is Script {
    using stdJson for string;

    function run() external {
        uint256 pk = vm.envUint("DEPLOYER_PRIVATE_KEY");
        string memory dep = vm.readFile(string.concat("deployments/", vm.toString(block.chainid), ".json"));
        address rsc = vm.envAddress("RSC_ADDRESS");
        address proxy = vm.envAddress("CALLBACK_PROXY"); // Unichain Sepolia: 0x775c9B990ADe401060B78D0e98684eEf8d2466C1
        MandateHook hook = MandateHook(dep.readAddress(".hook"));

        vm.startBroadcast(pk);
        MandateSentinelCallback cb = new MandateSentinelCallback{value: vm.envOr("CALLBACK_FUNDING_WEI", uint256(0.01 ether))}(
            IPayable(payable(proxy)), rsc, IMandateHookSentinel(address(hook))
        );
        hook.setSentinel(address(cb), true);
        vm.stopBroadcast();
        console2.log("MandateSentinelCallback", address(cb));
        vm.writeFile(string.concat("deployments/callback-", vm.toString(block.chainid), ".txt"), vm.toString(address(cb)));
    }
}
