// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {Vm} from "forge-std/Vm.sol";
import {IReactive} from "reactive-lib/interfaces/IReactive.sol";
import {ISystemContract} from "reactive-lib/interfaces/ISystemContract.sol";
import {IPayable} from "reactive-lib/interfaces/IPayable.sol";
import {AbstractPayer} from "reactive-lib/base/AbstractPayer.sol";
import {AbstractCallback} from "reactive-lib/base/AbstractCallback.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";

import {MandateTestBase} from "./utils/MandateTestBase.sol";
import {MockReactiveSystem} from "./mocks/MockReactiveSystem.sol";
import {MandateHook} from "../src/MandateHook.sol";
import {MandateSentinelReactive} from "../src/reactive/MandateSentinelReactive.sol";
import {MandateSentinelCallback, IMandateHookSentinel} from "../src/reactive/MandateSentinelCallback.sol";

contract ReactiveSentinelTest is MandateTestBase {
    address constant SYSTEM = 0x8888888888888888888888888888888888888888;
    uint256 constant ORIGIN = 1301;
    uint256 constant CRON100 = 0xb49937fb8970e19fd46d48f7e3fb00d659deac0347f79cd7cb542f0fc1503c70;

    MockReactiveSystem sys;
    MockReactiveSystem proxy;
    MandateSentinelReactive rsc;
    MandateSentinelCallback cb;

    function setUp() public override {
        super.setUp();
        deployCodeTo("MockReactiveSystem.sol:MockReactiveSystem", SYSTEM);
        sys = MockReactiveSystem(payable(SYSTEM));
        proxy = new MockReactiveSystem();
        rsc = new MandateSentinelReactive(
            address(this), ORIGIN, address(poolManager), PoolId.unwrap(pid), ORIGIN, 300, 20, CRON100, int24(0)
        );
        cb = new MandateSentinelCallback(IPayable(payable(address(proxy))), address(rsc), IMandateHookSentinel(address(hook)));
        rsc.setRecipient(address(cb));
        hook.setSentinel(address(cb), true);
        _deposit(alice, 100 ether, 100 ether);
    }

    function _swapLog(int24 tick, uint256 blockNumber) internal view returns (IReactive.LogRecord memory l) {
        l.chainId = ORIGIN;
        l.contractAddress = address(poolManager);
        l.topic0 = rsc.SWAP_TOPIC0();
        l.topic1 = uint256(PoolId.unwrap(pid));
        l.data = abi.encode(int128(-1), int128(1), uint160(1 << 96), uint128(1e18), tick, uint24(3000));
        l.blockNumber = blockNumber;
        l.opCode = 3;
    }

    function test_swapTopicMatchesPoolManagerEvent() public view {
        assertEq(rsc.SWAP_TOPIC0(), uint256(IPoolManager.Swap.selector));
    }

    function test_subscriptions() public view {
        assertEq(sys.subCount(), 2);
        (uint256 c, address a, uint256 t0, uint256 t1) = sys.subs(0);
        assertEq(c, ORIGIN);
        assertEq(a, address(poolManager));
        assertEq(t0, rsc.SWAP_TOPIC0());
        assertEq(t1, uint256(PoolId.unwrap(pid)));
        (, address cronSrc, uint256 cronTopic,) = sys.subs(1);
        assertEq(cronSrc, 0x0000000000000000000000000000000000fffFfF);
        assertEq(cronTopic, CRON100);
    }

    function test_reactOnlySystem() public {
        IReactive.LogRecord memory l = _swapLog(0, 1);
        vm.expectRevert(abi.encodeWithSelector(AbstractPayer.NotAuthorized.selector, address(this), SYSTEM));
        rsc.react(l);
    }

    function test_setRecipientOnce() public {
        vm.expectRevert(MandateSentinelReactive.RecipientAlreadySet.selector);
        rsc.setRecipient(address(1));
        vm.prank(alice);
        vm.expectRevert(MandateSentinelReactive.OnlyOwner.selector);
        rsc.setRecipient(address(1));
    }

    function test_smallMovesNoCallback() public {
        vm.startPrank(SYSTEM);
        rsc.react(_swapLog(0, 100));
        rsc.react(_swapLog(120, 101));
        rsc.react(_swapLog(-200, 105));
        vm.stopPrank();
        assertEq(sys.callbackCount(), 0);
        assertEq(rsc.swapsSeen(), 3);
    }

    function test_shockRequestsCallback() public {
        vm.startPrank(SYSTEM);
        rsc.react(_swapLog(0, 100));
        rsc.react(_swapLog(-450, 103));
        vm.stopPrank();
        assertEq(rsc.shocks(), 1);
        assertEq(sys.callbackCount(), 1);
        ISystemContract.CallbackConfiguration_V_1_0 memory c = sys.callbackAt(0);
        assertEq(c.chainId, ORIGIN);
        assertEq(c.recipient, address(cb));
        assertEq(c.gasLimit, rsc.CALLBACK_GAS_LIMIT());
        assertEq(bytes4(c.payload), MandateSentinelCallback.onShock.selector);
    }

    /// Regression: the first swap after deployment used to only set the anchor, so a single large dump was missed.
    function test_firstLargeSwapIsShock() public {
        IReactive.LogRecord memory l = _swapLog(-450, 100);
        vm.prank(SYSTEM);
        rsc.react(l);
        assertEq(rsc.shocks(), 1);
        assertEq(sys.callbackCount(), 1);
    }

    /// Regression: a big move after a long quiet period must compare against the last price, not be swallowed.
    function test_largeMoveAfterQuietPeriodIsShock() public {
        vm.startPrank(SYSTEM);
        rsc.react(_swapLog(-100, 100));
        rsc.react(_swapLog(-500, 1000)); // window long expired; anchor rolls to -100 then 400-tick move
        vm.stopPrank();
        assertEq(rsc.shocks(), 1);
    }

    function test_slowDriftOutsideWindowIsNotShock() public {
        vm.startPrank(SYSTEM);
        rsc.react(_swapLog(0, 100));
        rsc.react(_swapLog(-250, 110));
        rsc.react(_swapLog(-290, 125)); // window (20 blocks) expired: re-anchor at -290, drift 290 < 300
        rsc.react(_swapLog(-500, 140)); // within window of new anchor: |−500+290| = 210
        vm.stopPrank();
        assertEq(sys.callbackCount(), 0);
    }

    function test_otherPoolIgnored() public {
        IReactive.LogRecord memory l = _swapLog(-5000, 100);
        l.topic1 = 123;
        vm.prank(SYSTEM);
        rsc.react(l);
        assertEq(rsc.swapsSeen(), 0);
    }

    function test_cronHeartbeat() public {
        IReactive.LogRecord memory l;
        l.topic0 = CRON100;
        l.contractAddress = 0x0000000000000000000000000000000000fffFfF;
        vm.prank(SYSTEM);
        rsc.react(l);
        assertEq(rsc.heartbeats(), 1);
        assertEq(bytes4(sys.callbackAt(0).payload), MandateSentinelCallback.onHeartbeat.selector);
    }

    function test_callbackRejectsNonProxy() public {
        vm.expectRevert(abi.encodeWithSelector(AbstractPayer.NotAuthorized.selector, address(this), address(proxy)));
        cb.onShock(address(rsc), 0, 0);
    }

    function test_callbackRejectsWrongRvm() public {
        vm.prank(address(proxy));
        vm.expectRevert(abi.encodeWithSelector(AbstractCallback.CallbackNotAuthorized.selector, alice, address(rsc)));
        cb.onShock(alice, 0, 0);
    }

    /// Full path: real v4 swap → Swap log → RSC.react → callback request → proxy delivery → hook frozen.
    function test_e2e_shockFreezesCurator() public {
        vm.recordLogs();
        _swap(true, 40 ether); // big dump, tick moves well over 300
        Vm.Log[] memory logs = vm.getRecordedLogs();
        IReactive.LogRecord memory rec;
        bool found;
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].emitter == address(poolManager) && logs[i].topics[0] == IPoolManager.Swap.selector) {
                rec.chainId = ORIGIN;
                rec.contractAddress = logs[i].emitter;
                rec.topic0 = uint256(logs[i].topics[0]);
                rec.topic1 = uint256(logs[i].topics[1]);
                rec.topic2 = uint256(logs[i].topics[2]);
                rec.data = logs[i].data;
                rec.blockNumber = block.number;
                rec.opCode = 3;
                found = true;
            }
        }
        assertTrue(found);
        vm.startPrank(SYSTEM);
        rsc.react(rec); // anchor was seeded with the pool price at deploy (tick 0)
        vm.stopPrank();
        assertEq(sys.callbackCount(), 1);

        ISystemContract.CallbackConfiguration_V_1_0 memory c = sys.callbackAt(0);
        (bool ok,) = proxy.deliver(address(rsc), c.recipient, c.payload);
        assertTrue(ok);
        assertEq(cb.shocksReceived(), 1);
        assertEq(uint8(hook.freezeReason()), uint8(MandateHook.FreezeReason.Sentinel));

        // curator frozen, LP exit open
        vm.warp(block.timestamp + 10 minutes);
        MandateHook.RebalanceIntent memory it = _intent(-2400, 0);
        bytes memory sig = _sign(curatorPk, it);
        vm.expectRevert(abi.encodeWithSelector(MandateHook.Frozen.selector, MandateHook.FreezeReason.Sentinel));
        hook.executeIntent(it, sig);
        uint256 s = hook.balanceOf(alice);
        vm.prank(alice);
        hook.withdraw(s, 0, 0, alice);
    }

    function test_e2e_heartbeatCheckpoints() public {
        IReactive.LogRecord memory l;
        l.topic0 = CRON100;
        vm.prank(SYSTEM);
        rsc.react(l);
        ISystemContract.CallbackConfiguration_V_1_0 memory c = sys.callbackAt(0);
        (bool ok,) = proxy.deliver(address(rsc), c.recipient, c.payload);
        assertTrue(ok);
        assertEq(cb.heartbeatsReceived(), 1);
    }

    function test_forgedDeliveryFromOtherRscFails() public {
        bytes memory payload = abi.encodeWithSignature("onShock(address,int24,int24)", address(0), int24(0), int24(0));
        (bool ok,) = proxy.deliver(alice, address(cb), payload);
        assertFalse(ok);
        assertEq(uint8(hook.freezeReason()), 0);
    }
}
