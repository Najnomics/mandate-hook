// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {AbstractCallback} from "reactive-lib/base/AbstractCallback.sol";
import {IPayable} from "reactive-lib/interfaces/IPayable.sol";

interface IMandateHookSentinel {
    function sentinelTrip(uint8 code) external;
    function checkpoint() external returns (uint256);
}

/// @title MandateSentinelCallback
/// @notice Destination-side Reactive callback contract. Authenticates (1) the chain's callback proxy and (2) the
///         injected RSC address, then forwards to the hook, where this contract is a registered sentinel.
///         A sentinel can only freeze the curator for a bounded cooldown; it can never move funds.
contract MandateSentinelCallback is AbstractCallback {
    IMandateHookSentinel public immutable hook;
    uint256 public shocksReceived;
    uint256 public heartbeatsReceived;

    event ShockForwarded(int24 tick, int24 anchorTick);
    event HeartbeatForwarded(uint256 navPerShare);

    constructor(IPayable callbackProxy_, address reactiveSentinel_, IMandateHookSentinel hook_)
        payable
        AbstractCallback(callbackProxy_, reactiveSentinel_)
    {
        hook = hook_;
    }

    function onShock(address rvm, int24 tick, int24 anchorTick)
        external
        onlyServiceProvider
        onlyCallbackSender(rvm)
    {
        shocksReceived++;
        hook.sentinelTrip(1);
        emit ShockForwarded(tick, anchorTick);
    }

    function onHeartbeat(address rvm) external onlyServiceProvider onlyCallbackSender(rvm) {
        heartbeatsReceived++;
        uint256 nav = hook.checkpoint();
        emit HeartbeatForwarded(nav);
    }

    function coverDebt() external {
        _coverDebt();
    }
}
