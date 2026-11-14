// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {BaseHook} from "@openzeppelin/uniswap-hooks/src/base/BaseHook.sol";
import {CurrencySettler} from "@openzeppelin/uniswap-hooks/src/utils/CurrencySettler.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Ownable, Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {EIP712} from "@openzeppelin/contracts/utils/cryptography/EIP712.sol";
import {SignatureChecker} from "@openzeppelin/contracts/utils/cryptography/SignatureChecker.sol";
import {ECDSA} from "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";

import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IUnlockCallback} from "@uniswap/v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {SwapParams, ModifyLiquidityParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {SqrtPriceMath} from "@uniswap/v4-core/src/libraries/SqrtPriceMath.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import {LiquidityAmounts} from "@uniswap/v4-periphery/src/libraries/LiquidityAmounts.sol";

import {MandateLib} from "./libraries/MandateLib.sol";

/// @title MandateHook
/// @author Najnomics
/// @notice A Uniswap v4 hook that is also the vault for exactly one curated pool. The curator can only *sign*
///         rebalance intents, and every intent is enforced against an on-chain investment mandate (band, width,
///         turnover budget, oracle deviation). Off-mandate signed intents become strikes, and enough strikes
///         quarantine the key. A drawdown breaker and Reactive Network sentinels freeze active management.
///         Withdrawals are never blocked.
contract MandateHook is BaseHook, ERC20, Ownable2Step, EIP712, ReentrancyGuardTransient, IUnlockCallback {
    using StateLibrary for IPoolManager;
    using CurrencySettler for Currency;
    using SafeERC20 for IERC20;
    using MandateLib for MandateLib.Mandate;

    // ------------------------------------------------------------------ types
    struct Config {
        address owner;
        address curator;
        uint32 minExitWindow; // floor for any mandate's exitWindow
        uint32 oracleWindow; // EMA window (seconds)
        uint32 sentinelCooldown; // freeze length on sentinel trip (seconds)
        bool quoteIsToken0; // NAV / drawdown numeraire (e.g. the stablecoin side)
        string name;
        string symbol;
    }

    struct RebalanceIntent {
        int24 tickLower;
        int24 tickUpper;
        uint256 nonce;
        uint256 deadline;
    }

    enum Action {
        Deposit,
        Withdraw,
        Rebalance
    }

    enum FreezeReason {
        None,
        Sentinel,
        Drawdown,
        Quarantine
    }

    // -------------------------------------------------------------- constants
    bytes32 public constant INTENT_TYPEHASH =
        keccak256("RebalanceIntent(int24 tickLower,int24 tickUpper,uint256 nonce,uint256 deadline)");
    uint256 public constant MIN_SHARES = 1_000;
    address internal constant DEAD = address(0xdEaD);
    int256 internal constant EMA_SCALE = 1e6;

    uint32 public immutable minExitWindow;
    uint32 public immutable oracleWindow;
    uint32 public immutable sentinelCooldown;
    bool public immutable quoteIsToken0;

    // ------------------------------------------------------------------ state
    PoolKey public poolKey;
    PoolId public poolId;
    bool public poolBound;

    MandateLib.Mandate internal _mandate;
    MandateLib.Mandate internal _pendingMandate;
    bool public hasPendingMandate;
    uint64 public pendingMandateEta;

    address public curator;
    address public pendingCurator;
    uint64 public pendingCuratorEta;
    uint256 public intentNonce;
    uint16 public strikes;
    bool public quarantined;

    int24 public tickLower;
    int24 public tickUpper;
    bool public rangeSet;
    uint128 public positionLiquidity;
    uint256 public idle0;
    uint256 public idle1;

    uint64 public epochStart;
    uint16 public epochRebalances;
    uint32 public epochShift;

    // EMA oracle (packed)
    int56 internal _emaTickScaled;
    int24 internal _lastTick;
    uint64 internal _lastObsTs;

    uint256 public hwmNavPerShare;
    bool public drawdownTripped;
    uint64 public frozenUntil;
    mapping(address => bool) public isSentinel;

    uint256 public totalRebalances;
    uint256 public totalViolations;

    // ----------------------------------------------------------------- events
    event PoolBound(PoolId indexed poolId, int24 tickSpacing);
    event InitialRangeSet(int24 tickLower, int24 tickUpper);
    event Deposited(address indexed sender, address indexed receiver, uint256 shares, uint256 amount0, uint256 amount1);
    event Withdrawn(address indexed owner, address indexed receiver, uint256 shares, uint256 amount0, uint256 amount1);
    event Rebalanced(
        uint256 indexed nonce,
        address indexed relayer,
        int24 oldLower,
        int24 oldUpper,
        int24 newLower,
        int24 newUpper,
        uint128 newLiquidity
    );
    event MandateViolation(
        uint256 indexed nonce, address indexed curator, MandateLib.Violation reason, int24 tickLower, int24 tickUpper
    );
    event CuratorQuarantined(address indexed curator, uint16 strikes);
    event CuratorRevoked(address indexed curator);
    event CuratorProposed(address indexed curator, uint64 eta);
    event CuratorAccepted(address indexed curator);
    event MandateQueued(uint64 eta, MandateLib.Mandate mandate);
    event MandateUpdated(bool immediate, MandateLib.Mandate mandate);
    event MandateCancelled();
    event BreakerTripped(FreezeReason indexed reason, uint256 value);
    event BreakerReset(uint256 newHwm);
    event SentinelSet(address indexed sentinel, bool enabled);
    event Checkpoint(uint256 navPerShare, uint256 hwm);
    event FeesCollected(uint256 amount0, uint256 amount1);

    // ----------------------------------------------------------------- errors
    error ExternalLiquidityNotAllowed();
    error PoolAlreadyBound();
    error PoolNotBound();
    error NotPoolOwner();
    error NativeCurrencyUnsupported();
    error DynamicFeeUnsupported();
    error RangeAlreadyFixed();
    error RangeNotSet();
    error RangeOffMandate(MandateLib.Violation v);
    error InvalidSignature();
    error BadNonce(uint256 expected, uint256 got);
    error Expired();
    error NoCurator();
    error CuratorIsQuarantined();
    error Frozen(FreezeReason reason);
    error MarketUnstable(int24 spot, int24 referenceTick);
    error Slippage();
    error ZeroShares();
    error TimelockActive(uint64 eta);
    error NothingPending();
    error NotSentinel();
    error InvalidAddress();

    // ------------------------------------------------------------ constructor
    constructor(IPoolManager _manager, Config memory cfg, MandateLib.Mandate memory initialMandate)
        BaseHook(_manager)
        ERC20(cfg.name, cfg.symbol)
        Ownable(cfg.owner)
        EIP712("MandateHook", "1")
    {
        if (initialMandate.exitWindow < cfg.minExitWindow) revert MandateLib.InvalidMandate(8);
        if (cfg.oracleWindow == 0) revert MandateLib.InvalidMandate(9);
        minExitWindow = cfg.minExitWindow;
        oracleWindow = cfg.oracleWindow;
        sentinelCooldown = cfg.sentinelCooldown;
        quoteIsToken0 = cfg.quoteIsToken0;
        curator = cfg.curator;
        _mandate = initialMandate;
    }

    modifier onlySentinel() {
        if (!isSentinel[msg.sender]) revert NotSentinel();
        _;
    }

    // ------------------------------------------------------------ permissions
    function getHookPermissions() public pure override returns (Hooks.Permissions memory) {
        return Hooks.Permissions({
            beforeInitialize: true,
            afterInitialize: true,
            beforeAddLiquidity: true,
            afterAddLiquidity: false,
            beforeRemoveLiquidity: true,
            afterRemoveLiquidity: false,
            beforeSwap: false,
            afterSwap: true,
            beforeDonate: false,
            afterDonate: false,
            beforeSwapReturnDelta: false,
            afterSwapReturnDelta: false,
            afterAddLiquidityReturnDelta: false,
            afterRemoveLiquidityReturnDelta: false
        });
    }

    // ------------------------------------------------------------ hook logic
    function _beforeInitialize(address sender, PoolKey calldata key, uint160) internal override returns (bytes4) {
        if (poolBound) revert PoolAlreadyBound();
        if (sender != owner()) revert NotPoolOwner();
        if (key.currency0.isAddressZero()) revert NativeCurrencyUnsupported();
        if (LPFeeLibrary.isDynamicFee(key.fee)) revert DynamicFeeUnsupported();
        MandateLib.validate(_mandate, key.tickSpacing, minExitWindow);
        poolKey = key;
        poolId = key.toId();
        poolBound = true;
        emit PoolBound(poolId, key.tickSpacing);
        return BaseHook.beforeInitialize.selector;
    }

    function _afterInitialize(address, PoolKey calldata, uint160, int24 tick) internal override returns (bytes4) {
        _emaTickScaled = int56(int256(tick) * EMA_SCALE);
        _lastTick = tick;
        _lastObsTs = uint64(block.timestamp);
        epochStart = uint64(block.timestamp);
        return BaseHook.afterInitialize.selector;
    }

    /// @dev v4 does not call a hook for liquidity changes the hook itself makes, so this only fires for outsiders.
    function _beforeAddLiquidity(address, PoolKey calldata, ModifyLiquidityParams calldata, bytes calldata)
        internal
        pure
        override
        returns (bytes4)
    {
        revert ExternalLiquidityNotAllowed();
    }

    function _beforeRemoveLiquidity(address, PoolKey calldata, ModifyLiquidityParams calldata, bytes calldata)
        internal
        pure
        override
        returns (bytes4)
    {
        revert ExternalLiquidityNotAllowed();
    }

    function _afterSwap(address, PoolKey calldata, SwapParams calldata, BalanceDelta, bytes calldata)
        internal
        override
        returns (bytes4, int128)
    {
        (, int24 tick,,) = poolManager.getSlot0(poolId);
        _emaTickScaled = int56(_foldEma(block.timestamp));
        _lastTick = tick;
        _lastObsTs = uint64(block.timestamp);
        return (BaseHook.afterSwap.selector, 0);
    }

    // ------------------------------------------------------------- LP actions
    /// @notice Deposit up to `max0`/`max1` (pro-rata to the vault's current composition). Requires approvals to this hook.
    function deposit(uint256 max0, uint256 max1, uint256 minShares, address receiver)
        external
        nonReentrant
        returns (uint256 shares, uint256 amount0, uint256 amount1)
    {
        if (!rangeSet) revert RangeNotSet();
        FreezeReason fr = _freezeReason();
        if (fr != FreezeReason.None) revert Frozen(fr);
        (shares, amount0, amount1) = abi.decode(
            poolManager.unlock(abi.encode(Action.Deposit, abi.encode(msg.sender, receiver, max0, max1))),
            (uint256, uint256, uint256)
        );
        if (shares < minShares) revert Slippage();
        emit Deposited(msg.sender, receiver, shares, amount0, amount1);
    }

    /// @notice Burn `shares` for the pro-rata position + idle balances. Never blocked by any breaker.
    function withdraw(uint256 shares, uint256 min0, uint256 min1, address receiver)
        external
        nonReentrant
        returns (uint256 amount0, uint256 amount1)
    {
        if (shares == 0) revert ZeroShares();
        (amount0, amount1) = abi.decode(
            poolManager.unlock(abi.encode(Action.Withdraw, abi.encode(msg.sender, receiver, shares))),
            (uint256, uint256)
        );
        if (amount0 < min0 || amount1 < min1) revert Slippage();
        emit Withdrawn(msg.sender, receiver, shares, amount0, amount1);
    }

    // -------------------------------------------------------- curator actions
    /// @notice Relay a curator-signed rebalance intent. Anyone may call. An empty signature is accepted only from
    ///         the curator itself. Off-mandate intents return (false, reason), record a strike and may quarantine.
    function executeIntent(RebalanceIntent calldata intent, bytes calldata signature)
        external
        nonReentrant
        returns (bool executed, MandateLib.Violation violation)
    {
        address cur = curator;
        if (cur == address(0)) revert NoCurator();
        if (block.timestamp > intent.deadline) revert Expired();
        if (intent.nonce != intentNonce) revert BadNonce(intentNonce, intent.nonce);
        if (!(signature.length == 0 && msg.sender == cur)) {
            // ECDSA first (works for EIP-7702-delegated EOAs that have code), then ERC-1271 for contract curators.
            bytes32 digest = intentDigest(intent);
            (address rec, ECDSA.RecoverError err,) = ECDSA.tryRecover(digest, signature);
            if (!(err == ECDSA.RecoverError.NoError && rec == cur)) {
                if (!SignatureChecker.isValidERC1271SignatureNow(cur, digest, signature)) revert InvalidSignature();
            }
        }
        if (quarantined) revert CuratorIsQuarantined();
        FreezeReason fr = _freezeReason();
        if (fr != FreezeReason.None) revert Frozen(fr);
        if (!rangeSet) revert RangeNotSet();

        // market sanity: spot must agree with the time-weighted reference (not the curator's fault => revert, no strike)
        (, int24 spot,,) = poolManager.getSlot0(poolId);
        int24 ref = referenceTick();
        if (_absDiff(spot, ref) > _mandate.maxOracleDeviation) revert MarketUnstable(spot, ref);

        _rollEpoch();
        unchecked {
            intentNonce = intent.nonce + 1; // consumed even on violation => no replayed strikes
        }

        violation = _mandate.check(
            poolKey.tickSpacing,
            intent.tickLower,
            intent.tickUpper,
            tickLower,
            tickUpper,
            epochRebalances,
            epochShift
        );

        if (violation != MandateLib.Violation.None) {
            totalViolations++;
            uint16 s = ++strikes;
            emit MandateViolation(intent.nonce, cur, violation, intent.tickLower, intent.tickUpper);
            if (s >= _mandate.maxStrikes) {
                quarantined = true;
                emit CuratorQuarantined(cur, s);
                emit BreakerTripped(FreezeReason.Quarantine, s);
            }
            return (false, violation);
        }

        uint256 shift = MandateLib.centreShift(intent.tickLower, intent.tickUpper, tickLower, tickUpper);
        epochRebalances += 1;
        epochShift += uint32(shift);
        totalRebalances++;

        int24 oldLower = tickLower;
        int24 oldUpper = tickUpper;
        uint128 newL = abi.decode(
            poolManager.unlock(abi.encode(Action.Rebalance, abi.encode(intent.tickLower, intent.tickUpper))), (uint128)
        );
        emit Rebalanced(intent.nonce, msg.sender, oldLower, oldUpper, intent.tickLower, intent.tickUpper, newL);
        _checkpoint();
        return (true, MandateLib.Violation.None);
    }

    // ------------------------------------------------------------- breaker
    /// @notice Permissionless drawdown check (also run by the Reactive heartbeat and after every rebalance).
    function checkpoint() external returns (uint256 nav) {
        nav = _checkpoint();
    }

    function sentinelTrip(uint8 code) external onlySentinel {
        uint64 until = uint64(block.timestamp) + sentinelCooldown;
        if (until > frozenUntil) frozenUntil = until;
        emit BreakerTripped(FreezeReason.Sentinel, code);
    }

    // ------------------------------------------------------------- governance
    /// @notice First range, before any deposit. Must satisfy the mandate.
    function setInitialRange(int24 lower, int24 upper) external onlyOwner {
        if (!poolBound) revert PoolNotBound();
        if (totalSupply() != 0) revert RangeAlreadyFixed();
        MandateLib.Violation v = _mandate.check(poolKey.tickSpacing, lower, upper, lower, upper, 0, 0);
        if (v != MandateLib.Violation.None) revert RangeOffMandate(v);
        tickLower = lower;
        tickUpper = upper;
        rangeSet = true;
        emit InitialRangeSet(lower, upper);
    }

    /// @notice Tighter mandates apply instantly, looser ones wait out the *current* exit window.
    function proposeMandate(MandateLib.Mandate calldata m) external onlyOwner {
        if (!poolBound) revert PoolNotBound();
        MandateLib.validate(m, poolKey.tickSpacing, minExitWindow);
        if (m.isTighter(_mandate)) {
            _mandate = m;
            if (strikes >= m.maxStrikes && !quarantined && curator != address(0)) {
                quarantined = true;
                emit CuratorQuarantined(curator, strikes);
            }
            emit MandateUpdated(true, m);
        } else {
            _pendingMandate = m;
            hasPendingMandate = true;
            pendingMandateEta = uint64(block.timestamp) + _mandate.exitWindow;
            emit MandateQueued(pendingMandateEta, m);
        }
    }

    function executeMandate() external {
        if (!hasPendingMandate) revert NothingPending();
        if (block.timestamp < pendingMandateEta) revert TimelockActive(pendingMandateEta);
        _mandate = _pendingMandate;
        hasPendingMandate = false;
        emit MandateUpdated(false, _mandate);
    }

    function cancelMandate() external onlyOwner {
        if (!hasPendingMandate) revert NothingPending();
        hasPendingMandate = false;
        emit MandateCancelled();
    }

    /// @notice Instant: drop to passive mode (no curator). Tightening, so no delay.
    function revokeCurator() external onlyOwner {
        emit CuratorRevoked(curator);
        curator = address(0);
    }

    /// @notice New curator keys wait out the exit window (a fresh key is a looser trust assumption).
    function proposeCurator(address newCurator) external onlyOwner {
        if (newCurator == address(0)) revert InvalidAddress();
        pendingCurator = newCurator;
        pendingCuratorEta = uint64(block.timestamp) + _mandate.exitWindow;
        emit CuratorProposed(newCurator, pendingCuratorEta);
    }

    function acceptCurator() external {
        address pc = pendingCurator;
        if (pc == address(0)) revert NothingPending();
        if (block.timestamp < pendingCuratorEta) revert TimelockActive(pendingCuratorEta);
        curator = pc;
        pendingCurator = address(0);
        strikes = 0;
        quarantined = false;
        emit CuratorAccepted(pc);
    }

    function cancelCurator() external onlyOwner {
        if (pendingCurator == address(0)) revert NothingPending();
        pendingCurator = address(0);
    }

    function setSentinel(address s, bool enabled) external onlyOwner {
        isSentinel[s] = enabled;
        emit SentinelSet(s, enabled);
    }

    /// @notice Re-arm after a drawdown or sentinel freeze. The HWM is re-based to the current NAV.
    function resetBreaker() external onlyOwner {
        drawdownTripped = false;
        frozenUntil = 0;
        uint256 nav = navPerShare();
        hwmNavPerShare = nav;
        emit BreakerReset(nav);
    }

    // -------------------------------------------------------- unlock callback
    function unlockCallback(bytes calldata data) external onlyPoolManager returns (bytes memory) {
        (Action action, bytes memory payload) = abi.decode(data, (Action, bytes));
        if (action == Action.Deposit) {
            (address payer, address receiver, uint256 max0, uint256 max1) =
                abi.decode(payload, (address, address, uint256, uint256));
            return abi.encode(_unlockedDeposit(payer, receiver, max0, max1));
        } else if (action == Action.Withdraw) {
            (address owner_, address receiver, uint256 shares) = abi.decode(payload, (address, address, uint256));
            (uint256 a0, uint256 a1) = _unlockedWithdraw(owner_, receiver, shares);
            return abi.encode(a0, a1);
        } else {
            (int24 lo, int24 hi) = abi.decode(payload, (int24, int24));
            return abi.encode(_unlockedRebalance(lo, hi));
        }
    }

    struct DepositResult {
        uint256 shares;
        uint256 amount0;
        uint256 amount1;
    }

    function _unlockedDeposit(address payer, address receiver, uint256 max0, uint256 max1)
        internal
        returns (DepositResult memory r)
    {
        _pokeFees();
        (uint160 sqrtP,,,) = poolManager.getSlot0(poolId);
        uint256 supply = totalSupply();
        uint128 liq;
        uint256 in0;
        uint256 in1;
        bool first = supply == 0;
        if (first) {
            liq = LiquidityAmounts.getLiquidityForAmounts(
                sqrtP,
                TickMath.getSqrtPriceAtTick(tickLower),
                TickMath.getSqrtPriceAtTick(tickUpper),
                _sub(max0, 2),
                _sub(max1, 2)
            );
            if (liq <= MIN_SHARES) revert ZeroShares();
            r.shares = uint256(liq) - MIN_SHARES;
        } else {
            (uint256 p0, uint256 p1) = _amountsForLiquidity(sqrtP, positionLiquidity, false);
            uint256 t0 = p0 + idle0;
            uint256 t1 = p1 + idle1;
            uint256 s = type(uint256).max;
            if (t0 > 0) s = FullMath.mulDiv(_sub(max0, 2), supply, t0);
            if (t1 > 0) {
                uint256 s1 = FullMath.mulDiv(_sub(max1, 2), supply, t1);
                if (s1 < s) s = s1;
            }
            if (s == type(uint256).max || s == 0) revert ZeroShares();
            r.shares = s;
            liq = uint128(FullMath.mulDiv(positionLiquidity, s, supply));
            in0 = FullMath.mulDivRoundingUp(idle0, s, supply);
            in1 = FullMath.mulDivRoundingUp(idle1, s, supply);
        }

        // effects before interactions
        positionLiquidity += liq;
        idle0 += in0;
        idle1 += in1;
        if (first) {
            hwmNavPerShare = 0; // set after mint below
            _mint(DEAD, MIN_SHARES);
        }
        _mint(receiver, r.shares);

        if (liq > 0) {
            BalanceDelta d = _modify(tickLower, tickUpper, int256(uint256(liq)));
            r.amount0 = _settleOrTake(poolKey.currency0, d.amount0(), payer, address(this));
            r.amount1 = _settleOrTake(poolKey.currency1, d.amount1(), payer, address(this));
        }
        if (in0 > 0) IERC20(Currency.unwrap(poolKey.currency0)).safeTransferFrom(payer, address(this), in0);
        if (in1 > 0) IERC20(Currency.unwrap(poolKey.currency1)).safeTransferFrom(payer, address(this), in1);
        r.amount0 += in0;
        r.amount1 += in1;
        if (r.amount0 > max0 || r.amount1 > max1) revert Slippage();
        if (first) hwmNavPerShare = navPerShare();
    }

    function _unlockedWithdraw(address owner_, address receiver, uint256 shares)
        internal
        returns (uint256 a0, uint256 a1)
    {
        _pokeFees();
        uint256 supply = totalSupply();
        uint128 liq = uint128(FullMath.mulDiv(positionLiquidity, shares, supply));
        uint256 out0 = FullMath.mulDiv(idle0, shares, supply);
        uint256 out1 = FullMath.mulDiv(idle1, shares, supply);

        _burn(owner_, shares);
        positionLiquidity -= liq;
        idle0 -= out0;
        idle1 -= out1;

        if (liq > 0) {
            BalanceDelta d = _modify(tickLower, tickUpper, -int256(uint256(liq)));
            a0 = _settleOrTake(poolKey.currency0, d.amount0(), address(this), receiver);
            a1 = _settleOrTake(poolKey.currency1, d.amount1(), address(this), receiver);
        }
        if (out0 > 0) IERC20(Currency.unwrap(poolKey.currency0)).safeTransfer(receiver, out0);
        if (out1 > 0) IERC20(Currency.unwrap(poolKey.currency1)).safeTransfer(receiver, out1);
        a0 += out0;
        a1 += out1;
    }

    function _unlockedRebalance(int24 lo, int24 hi) internal returns (uint128 newL) {
        int256 net0;
        int256 net1;
        uint128 oldL = positionLiquidity;
        if (oldL > 0) {
            BalanceDelta d = _modify(tickLower, tickUpper, -int256(uint256(oldL)));
            net0 = d.amount0();
            net1 = d.amount1();
        }
        uint256 avail0 = idle0 + uint256(net0);
        uint256 avail1 = idle1 + uint256(net1);
        (uint160 sqrtP,,,) = poolManager.getSlot0(poolId);
        newL = LiquidityAmounts.getLiquidityForAmounts(
            sqrtP, TickMath.getSqrtPriceAtTick(lo), TickMath.getSqrtPriceAtTick(hi), _sub(avail0, 2), _sub(avail1, 2)
        );
        tickLower = lo;
        tickUpper = hi;
        positionLiquidity = newL;
        if (newL > 0) {
            BalanceDelta d2 = _modify(lo, hi, int256(uint256(newL)));
            net0 += d2.amount0();
            net1 += d2.amount1();
        }
        idle0 = uint256(int256(idle0) + net0);
        idle1 = uint256(int256(idle1) + net1);
        _settleOrTake(poolKey.currency0, int128(net0), address(this), address(this));
        _settleOrTake(poolKey.currency1, int128(net1), address(this), address(this));
    }

    // ---------------------------------------------------------------- views
    function mandate() external view returns (MandateLib.Mandate memory) {
        return _mandate;
    }

    function pendingMandate() external view returns (MandateLib.Mandate memory) {
        return _pendingMandate;
    }

    function intentDigest(RebalanceIntent calldata i) public view returns (bytes32) {
        return _hashTypedDataV4(keccak256(abi.encode(INTENT_TYPEHASH, i.tickLower, i.tickUpper, i.nonce, i.deadline)));
    }

    /// @notice Time-weighted EMA of the pool tick; same-block moves carry zero weight until time passes.
    function referenceTick() public view returns (int24) {
        return int24(_foldEma(block.timestamp) / EMA_SCALE);
    }

    /// @notice NAV per share (1e18) in quote-token units at the EMA reference price. Excludes unpoked fees.
    function navPerShare() public view returns (uint256) {
        uint256 supply = totalSupply();
        if (supply == 0 || !poolBound) return 0;
        return FullMath.mulDiv(totalValue(), 1e18, supply);
    }

    /// @notice Vault value in the quote token (token0 or token1, see `quoteIsToken0`) at the EMA reference price.
    function totalValue() public view returns (uint256) {
        uint160 sqrtRef = TickMath.getSqrtPriceAtTick(referenceTick());
        (uint256 a0, uint256 a1) = _amountsForLiquidity(sqrtRef, positionLiquidity, false);
        a0 += idle0;
        a1 += idle1;
        if (quoteIsToken0) return a0 + FullMath.mulDiv(FullMath.mulDiv(a1, 1 << 96, sqrtRef), 1 << 96, sqrtRef);
        return a1 + FullMath.mulDiv(FullMath.mulDiv(a0, sqrtRef, 1 << 96), sqrtRef, 1 << 96);
    }

    function freezeReason() external view returns (FreezeReason) {
        return _freezeReason();
    }

    // ------------------------------------------------------------- internals
    function _checkpoint() internal returns (uint256 nav) {
        if (totalSupply() == 0) return 0;
        nav = navPerShare();
        uint256 hwm = hwmNavPerShare;
        if (nav > hwm) {
            hwmNavPerShare = nav;
        } else if (!drawdownTripped && nav < FullMath.mulDiv(hwm, MandateLib.BPS - _mandate.maxDrawdownBps, MandateLib.BPS)) {
            drawdownTripped = true;
            emit BreakerTripped(FreezeReason.Drawdown, nav);
        }
        emit Checkpoint(nav, hwmNavPerShare);
    }

    function _freezeReason() internal view returns (FreezeReason) {
        if (drawdownTripped) return FreezeReason.Drawdown;
        if (block.timestamp < frozenUntil) return FreezeReason.Sentinel;
        return FreezeReason.None;
    }

    function _rollEpoch() internal {
        if (block.timestamp >= uint256(epochStart) + _mandate.epochLength) {
            epochStart = uint64(block.timestamp);
            epochRebalances = 0;
            epochShift = 0;
        }
    }

    function _foldEma(uint256 ts) internal view returns (int256) {
        int256 ema = _emaTickScaled;
        uint256 dt = ts - _lastObsTs;
        if (dt == 0) return ema;
        int256 target = int256(_lastTick) * EMA_SCALE;
        if (dt >= oracleWindow) return target;
        return ema + ((target - ema) * int256(dt)) / int256(uint256(oracleWindow));
    }

    function _pokeFees() internal {
        if (positionLiquidity == 0) return;
        BalanceDelta d = _modify(tickLower, tickUpper, 0);
        uint256 f0 = _settleOrTake(poolKey.currency0, d.amount0(), address(this), address(this));
        uint256 f1 = _settleOrTake(poolKey.currency1, d.amount1(), address(this), address(this));
        if (f0 | f1 != 0) {
            idle0 += f0;
            idle1 += f1;
            emit FeesCollected(f0, f1);
        }
    }

    function _modify(int24 lo, int24 hi, int256 liquidityDelta) internal returns (BalanceDelta delta) {
        (delta,) = poolManager.modifyLiquidity(
            poolKey,
            ModifyLiquidityParams({tickLower: lo, tickUpper: hi, liquidityDelta: liquidityDelta, salt: bytes32(0)}),
            ""
        );
    }

    /// @dev negative delta => pay `abs` from `payer`; positive => take to `recipient`. Returns abs amount.
    function _settleOrTake(Currency c, int128 delta, address payer, address recipient) internal returns (uint256 amt) {
        if (delta < 0) {
            amt = uint256(uint128(-delta));
            c.settle(poolManager, payer, amt, false);
        } else if (delta > 0) {
            amt = uint256(uint128(delta));
            c.take(poolManager, recipient, amt, false);
        }
    }

    function _amountsForLiquidity(uint160 sqrtP, uint128 liq, bool roundUp)
        internal
        view
        returns (uint256 a0, uint256 a1)
    {
        if (liq == 0) return (0, 0);
        uint160 sa = TickMath.getSqrtPriceAtTick(tickLower);
        uint160 sb = TickMath.getSqrtPriceAtTick(tickUpper);
        if (sqrtP <= sa) {
            a0 = SqrtPriceMath.getAmount0Delta(sa, sb, liq, roundUp);
        } else if (sqrtP < sb) {
            a0 = SqrtPriceMath.getAmount0Delta(sqrtP, sb, liq, roundUp);
            a1 = SqrtPriceMath.getAmount1Delta(sa, sqrtP, liq, roundUp);
        } else {
            a1 = SqrtPriceMath.getAmount1Delta(sa, sb, liq, roundUp);
        }
    }

    function _absDiff(int24 a, int24 b) internal pure returns (uint256) {
        return a >= b ? uint256(int256(a) - int256(b)) : uint256(int256(b) - int256(a));
    }

    function _sub(uint256 a, uint256 b) internal pure returns (uint256) {
        return a > b ? a - b : 0;
    }
}
