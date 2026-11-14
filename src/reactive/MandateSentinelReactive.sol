// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {AbstractReactive} from "reactive-lib/base/AbstractReactive.sol";
import {ISystemContract} from "reactive-lib/interfaces/ISystemContract.sol";
import {IReactive} from "reactive-lib/interfaces/IReactive.sol";

/// @title MandateSentinelReactive
/// @notice Reactive Network watchdog for a Mandate Hook pool. Subscribes to `PoolManager.Swap` for one PoolId (on any
///         origin chain, so it can watch a reference market elsewhere), and when the tick moves at least
///         `shockTicks` away from its anchor within `windowBlocks`, it requests a callback that freezes the curator.
///         It can optionally subscribe to a CRON topic to drive a periodic drawdown `checkpoint()`.
///         Runs independently of the curator and of any off-chain keeper.
contract MandateSentinelReactive is AbstractReactive {
    /// @dev keccak256("Swap(bytes32,address,int128,int128,uint160,uint128,int24,uint24)"); PoolId is a bytes32 UDVT.
    uint256 public constant SWAP_TOPIC0 = uint256(keccak256("Swap(bytes32,address,int128,int128,uint160,uint128,int24,uint24)"));
    address internal constant LEGACY_SYSTEM = 0x0000000000000000000000000000000000fffFfF;
    uint64 public constant CALLBACK_GAS_LIMIT = 400_000;
    uint8 public constant REASON_PRICE_SHOCK = 1;

    address public immutable owner;
    uint256 public immutable originChainId;
    address public immutable poolManager;
    bytes32 public immutable poolId;
    uint256 public immutable destinationChainId;
    uint256 public immutable cronTopic0; // 0 = disabled
    uint24 public immutable shockTicks;
    uint64 public immutable windowBlocks;

    address public recipient; // MandateSentinelCallback on the destination chain

    int24 public anchorTick;
    int24 public lastTick;
    uint256 public anchorBlock;
    uint256 public shocks;
    uint256 public heartbeats;
    uint256 public swapsSeen;

    event RecipientSet(address recipient);
    event ShockDetected(int24 anchorTick, int24 tick, uint256 blockNumber);

    error OnlyOwner();
    error RecipientAlreadySet();

    constructor(
        address owner_,
        uint256 originChainId_,
        address poolManager_,
        bytes32 poolId_,
        uint256 destinationChainId_,
        uint24 shockTicks_,
        uint64 windowBlocks_,
        uint256 cronTopic0_,
        int24 initialTick_
    ) payable {
        anchorTick = initialTick_; // seeded with the pool's price at deploy so the very first swap can be a shock
        lastTick = initialTick_;
        owner = owner_;
        originChainId = originChainId_;
        poolManager = poolManager_;
        poolId = poolId_;
        destinationChainId = destinationChainId_;
        shockTicks = shockTicks_;
        windowBlocks = windowBlocks_;
        cronTopic0 = cronTopic0_;

        SYSTEM.subscribe(originChainId_, poolManager_, SWAP_TOPIC0, uint256(poolId_), REACTIVE_IGNORE, REACTIVE_IGNORE);
        if (cronTopic0_ != 0) {
            SYSTEM.subscribe(block.chainid, LEGACY_SYSTEM, cronTopic0_, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
        }
    }

    /// @notice Deployment order: RSC → callback (needs this address) → setRecipient. One-shot.
    function setRecipient(address recipient_) external {
        if (msg.sender != owner) revert OnlyOwner();
        if (recipient != address(0)) revert RecipientAlreadySet();
        recipient = recipient_;
        emit RecipientSet(recipient_);
    }

    function coverDebt() external {
        _coverDebt();
    }

    /// @inheritdoc IReactive
    function react(LogRecord calldata log_) external onlySystem {
        if (log_.topic0 == SWAP_TOPIC0 && log_.contractAddress == poolManager && log_.topic1 == uint256(poolId)) {
            // data = (int128 amount0, int128 amount1, uint160 sqrtPriceX96, uint128 liquidity, int24 tick, uint24 fee)
            (,,,, int24 tick,) = abi.decode(log_.data, (int128, int128, uint160, uint128, int24, uint24));
            _onTick(tick, log_.blockNumber);
        } else if (cronTopic0 != 0 && log_.topic0 == cronTopic0) {
            heartbeats++;
            _callback(abi.encodeWithSignature("onHeartbeat(address)", address(0)));
        }
    }

    /// @dev Shock = |tick - anchor| >= shockTicks, where the anchor is never older than `windowBlocks`. When the
    ///      window expires the anchor rolls to the last price seen *before* this swap, so a single large move after a
    ///      quiet period is caught, while slow drift (many small moves spread over windows) is not.
    function _onTick(int24 tick, uint256 blockNumber) internal {
        swapsSeen++;
        if (blockNumber > anchorBlock + windowBlocks) {
            anchorTick = lastTick;
            anchorBlock = blockNumber;
        }
        if (_absDiff(tick, anchorTick) >= shockTicks) {
            _shock(tick, blockNumber);
            anchorTick = tick;
            anchorBlock = blockNumber;
        }
        lastTick = tick;
    }

    function _shock(int24 tick, uint256 blockNumber) internal {
        shocks++;
        emit ShockDetected(anchorTick, tick, blockNumber);
        _callback(abi.encodeWithSignature("onShock(address,int24,int24)", address(0), tick, anchorTick));
    }

    function _callback(bytes memory payload) internal {
        if (recipient == address(0)) return; // not wired yet: observe only, don't revert (reverts still bill)
        SYSTEM.requestCallbackV_1_0(
            ISystemContract.CallbackConfiguration_V_1_0({
                chainId: destinationChainId,
                recipient: recipient,
                gasLimit: CALLBACK_GAS_LIMIT,
                payload: payload
            })
        );
    }

    function _absDiff(int24 a, int24 b) internal pure returns (uint256) {
        return a >= b ? uint256(int256(a) - int256(b)) : uint256(int256(b) - int256(a));
    }
}
