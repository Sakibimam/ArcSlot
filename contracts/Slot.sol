// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {IERC20}          from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20}        from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard}  from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Clones}           from "@openzeppelin/contracts/proxy/Clones.sol";
import {ChainConfig}      from "./ChainConfig.sol";

interface ISlotFactoryStats {
    function recordCollect(address collector, uint256 gross) external;
}

/// @title Slot
/// @notice A minimal deposit-address clone in the Arc Slot system.
///
///         Arc specifics honoured throughout:
///         - USDC is the native gas token AND an ERC-20.  We use ONLY the
///           6-decimal ERC-20 view; msg.value is never read.
///         - Transfers to address(0) revert on Arc, so all zero-address
///           paths are rejected by the factory before cloning.
///         - No SELFDESTRUCT anywhere (would drain the contract's native
///           balance and leave a broken address).
///         - Nothing is payable.
///         - Stranger reimbursement is capped per slot (maxReimbursement);
///           Arc gas can swing 1000x, so above the cap sweep() reverts.
///
///         The implementation is deployed by SlotFactory's own constructor
///         (plain CREATE, so its address is deterministic on every chain).
///         Clones are EIP-1167 proxies with the slot's terms appended as
///         immutable arguments — there is no initializer and nothing can
///         change the terms after deployment.
contract Slot is ReentrancyGuard {
    using SafeERC20 for IERC20;

    // ─── Constants ─────────────────────────────────────────────────────────────

    /// @dev Gas sweep() spends outside the measured window: intrinsic 21 000,
    ///      calldata, proxy hop, and the payout transfers that run after the
    ///      reimbursement is computed. Arc USDC transfers go through the native
    ///      precompile and cost ~40k each to a fresh recipient, so the overhead
    ///      scales with the number of transfers. Calibrated on an Arc mainnet
    ///      fork (contracts/test-integration), worst case = fresh recipients.
    uint256 internal constant GAS_BASE_OVERHEAD = 55_000;
    uint256 internal constant GAS_PER_TRANSFER  = 42_000;
    /// @dev A collector's reward (gas refund + tip) never exceeds 10% of a sweep.
    uint256 internal constant MAX_REWARD_BPS    = 1_000;

    // ─── Immutable per-implementation configuration ───────────────────────────

    /// @dev The factory that deployed this implementation (records stats).
    address private immutable FACTORY;
    /// @dev Flat caller tip in 6-decimal USDC units.
    uint256 private immutable TIP;
    /// @dev Minimum gross balance (6-decimal USDC) required before sweep works.
    uint256 private immutable MIN_SWEEP;
    /// @dev The implementation's own address: any call that would move funds or
    ///      write state on the implementation itself reverts NotAClone.
    address private immutable SELF;

    // ─── Clone immutable arguments ─────────────────────────────────────────────
    //
    //     Appended to every clone's code by the factory (abi.encode — kept
    //     standard on purpose for decode safety). They commit the slot's terms
    //     to its CREATE2 address, so nothing here is ever in storage.

    struct Terms {
        address merchant;
        bytes32 payRef;
        uint16  feeBps;
        address feeRecipient;
        uint256 maxReimbursement;
        uint256 amount;      // requested amount for requests, else 0
        uint64  expiresAt;   // request expiry, else 0
        string  label;       // request label, else ""
    }

    function _terms() internal view returns (Terms memory t) {
        (t.merchant, t.payRef, t.feeBps, t.feeRecipient, t.maxReimbursement, t.amount, t.expiresAt, t.label) =
            abi.decode(
                Clones.fetchCloneArgs(address(this)),
                (address, bytes32, uint16, address, uint256, uint256, uint64, string)
            );
    }

    // ─── Mutable state (one packed slot) ───────────────────────────────────────

    struct State {
        /// @dev Gross USDC this slot has paid out across all sweeps (6-decimal).
        uint128 totalCollected;
        /// @dev Timestamp of the last successful sweep.
        uint64  lastCollectedAt;
        /// @dev Set when sweep() finds the merchant blacklisted (or the probe
        ///      fails). Funds stay frozen — nobody can redirect them.
        bool    quarantined;
    }
    State internal _state;

    /// @notice Fees owed to a fee recipient that was blacklisted at sweep time,
    ///         held in this slot until releaseHeldFees() can pay them out.
    uint256 public heldFees;

    // ─── Constructor ───────────────────────────────────────────────────────────

    /// @param _tip      Flat caller bonus in 6-decimal USDC units.
    /// @param _minSweep Minimum gross balance required to trigger a sweep.
    constructor(uint256 _tip, uint256 _minSweep) {
        FACTORY   = msg.sender;
        TIP       = _tip;
        MIN_SWEEP = _minSweep;
        SELF      = address(this);
    }

    // ─── Views ─────────────────────────────────────────────────────────────────

    /// @notice The factory that deployed this slot (records collector stats).
    function factory() external view returns (address) {
        return FACTORY;
    }

    /// @notice ERC-20 USDC token for this slot (6-decimal interface only).
    function usdc() public view returns (IERC20) {
        return IERC20(ChainConfig.usdc());
    }

    /// @notice Flat caller tip in 6-decimal USDC units.
    function tip() external view returns (uint256) {
        return TIP;
    }

    /// @notice Minimum gross balance required before sweep() distributes.
    function minSweep() external view returns (uint256) {
        return MIN_SWEEP;
    }

    function merchant() external view returns (address) {
        return _terms().merchant;
    }

    function payRef() external view returns (bytes32) {
        return _terms().payRef;
    }

    function feeBps() external view returns (uint16) {
        return _terms().feeBps;
    }

    function feeRecipient() external view returns (address) {
        return _terms().feeRecipient;
    }

    /// @notice Hard cap (6-decimal USDC) on what a stranger sweeper may be
    ///         reimbursed. If gas + tip exceeds it, sweep() reverts GasTooHigh
    ///         rather than letting a ceiling-gas sweep eat the payment.
    function maxReimbursement() external view returns (uint256) {
        return _terms().maxReimbursement;
    }

    /// @notice Requested amount (6-decimal USDC) for request slots, else 0.
    function amount() external view returns (uint256) {
        return _terms().amount;
    }

    /// @notice Request expiry (0 = never) for request slots, else 0.
    function expiresAt() external view returns (uint64) {
        return _terms().expiresAt;
    }

    /// @notice Request label for request slots, else "".
    function label() external view returns (string memory) {
        return _terms().label;
    }

    /// @notice Gross USDC this slot has paid out across all sweeps (6-decimal).
    ///         Lets a payer or merchant see a request was paid even after the
    ///         balance has been collected.
    function totalCollected() external view returns (uint256) {
        return _state.totalCollected;
    }

    /// @notice Timestamp of the last successful sweep.
    function lastCollectedAt() external view returns (uint64) {
        return _state.lastCollectedAt;
    }

    /// @notice True while funds are frozen by a blacklist or probe failure.
    function quarantined() external view returns (bool) {
        return _state.quarantined;
    }

    /// @notice ERC-20 USDC balance of this slot (6-decimal units).
    function balance() external view returns (uint256) {
        return usdc().balanceOf(address(this));
    }

    // ─── Events ────────────────────────────────────────────────────────────────

    /// @param payRef_        Payment reference for this slot.
    /// @param gross          Total USDC balance swept.
    /// @param net            Amount forwarded to merchant.
    /// @param fee            Amount forwarded to feeRecipient.
    /// @param reimbursement  Amount forwarded to the caller (gas refund + tip).
    /// @param sweeper        Address that called sweep().
    event Received(
        bytes32 indexed payRef_,
        uint256 gross,
        uint256 net,
        uint256 fee,
        uint256 reimbursement,
        address indexed sweeper
    );

    /// @param slot    Address of this Slot clone.
    /// @param payRef_ Payment reference.
    /// @param who     The blacklisted address that triggered quarantine
    ///                (address(0) when the quarantine was triggered by a
    ///                probe failure rather than a confirmed blacklisting).
    event Quarantined(
        address indexed slot,
        bytes32 indexed payRef_,
        address indexed who
    );

    /// @param slot    Address of this Slot clone.
    /// @param payRef_ Payment reference.
    /// @dev   Emitted when the isBlacklisted() probe itself fails (call-level
    ///        error or unexpected return data). The slot is quarantined fail-
    ///        closed rather than proceeding as if the addresses were clear.
    event QuarantinedCheckFailed(
        address indexed slot,
        bytes32 indexed payRef_
    );

    event FeeHeld(address indexed slot, bytes32 indexed payRef_, address indexed feeRecipient, uint256 amount);
    event HeldFeesReleased(address indexed slot, address indexed feeRecipient, uint256 amount);
    event Rescued(address indexed token, address indexed merchant, uint256 amount);

    // ─── Errors ────────────────────────────────────────────────────────────────

    error NotAClone();
    error NothingToSweep();
    error BelowMinSweep();
    error ZeroRewardTo();
    error GasTooHigh();
    error NotRewardRecipient();
    error NativeNotAccepted();
    error CannotRescueUsdc();
    error FeeRecipientBlocked();

    // ─── Sweep ─────────────────────────────────────────────────────────────────

    /// @notice Permissionless sweep. Forwards USDC to merchant and feeRecipient,
    ///         reimbursing the caller for gas (in USDC) plus a flat tip.
    ///
    ///         Checks-Effects-Interactions order:
    ///           1. Checks       : balance, minSweep, blacklist probes
    ///           2. Effects      : quarantine flag written if needed
    ///           3. Interactions : SafeERC20 transfers, then event
    ///
    ///         ReentrancyGuard prevents a reentrant call between transfers.
    function sweep() external nonReentrant {
        if (address(this) == SELF) revert NotAClone();
        _sweep(msg.sender);
    }

    /// @notice Sweep and send the collector reward to `rewardTo`. Lets batchers
    ///         (e.g. SlotFactory.sweepMany) and bots route rewards to the real
    ///         collector instead of the calling contract.
    function sweepFor(address rewardTo) external nonReentrant {
        if (address(this) == SELF) revert NotAClone();
        if (rewardTo == address(0)) revert ZeroRewardTo();
        // Only claim for yourself (the factory's sweepMany names its real caller):
        // stops griefing collectors via sweepFor(merchant) and leaderboard spoofing.
        if (rewardTo != msg.sender && msg.sender != FACTORY) revert NotRewardRecipient();
        _sweep(rewardTo);
    }

    function _sweep(address rewardTo) internal {
        // ── Step 1: snapshot gas at entry ──────────────────────────────────────
        uint256 g0 = gasleft();

        // ── Step 2: read balance and enforce minimum ───────────────────────────
        IERC20  _usdc  = usdc();
        uint256 held   = heldFees;
        uint256 gross  = _usdc.balanceOf(address(this)) - held;
        if (gross == 0)         revert NothingToSweep();
        // Off Arc a Slot only recovers wrong-chain payments: no minimum.
        if (gross < MIN_SWEEP && ChainConfig.isArc()) revert BelowMinSweep();

        // ── Step 3: blacklist check (fail-closed on probe failure) ─────────────
        Terms memory t = _terms();
        // Off Arc a recovered slot is payout-only: fees are inert there, so the
        // merchant gets 100% even when the original terms named a fee.
        uint16  _feeBps       = ChainConfig.isArc() ? t.feeBps : 0;
        address _feeRecipient = t.feeRecipient;
        bytes32 _payRef       = t.payRef;

        // A blacklisted (or unverifiable) merchant freezes the slot: the funds
        // stay here and no one can redirect them.
        (BlacklistResult m,) = _probeBlacklist(address(_usdc), t.merchant);
        if (m != BlacklistResult.Clear) {
            _state.quarantined = true;
            if (m == BlacklistResult.CallFailed) emit QuarantinedCheckFailed(address(this), _payRef);
            else emit Quarantined(address(this), _payRef, t.merchant);
            return;
        }
        // A blacklisted fee wallet must not block the merchant: hold its fee.
        bool holdFee;
        if (_feeBps > 0) {
            (BlacklistResult f,) = _probeBlacklist(address(_usdc), _feeRecipient);
            holdFee = f != BlacklistResult.Clear;
        }

        // ── Step 4: fee split ──────────────────────────────────────────────────
        uint256 fee = (gross * _feeBps) / 10_000;
        uint256 net = gross - fee;

        // Effects before interactions, and before the gas snapshot below so the
        // collector is refunded for these storage writes too.
        _state.totalCollected  += uint128(gross);
        _state.lastCollectedAt  = uint64(block.timestamp);
        if (holdFee) heldFees = held + fee;
        if (_state.quarantined) _state.quarantined = false;

        // ── Step 5: caller reimbursement ───────────────────────────────────────
        //    The merchant sweeping their own slot is not reimbursed (it would
        //    only pay themselves), so they can always sweep — even at ceiling
        //    gas — and funds can never be locked by GasTooHigh.
        uint256 reimbursement;
        //    Off Arc gas is not USDC, so there is no USDC gas refund there.
        if (rewardTo != t.merchant && ChainConfig.isArc()) {
            // Record for the public collector leaderboard. Done before the gas
            // measurement ends, so the collector is refunded for it too.
            ISlotFactoryStats(FACTORY).recordCollect(rewardTo, gross);
            reimbursement = _gasRefund6(g0, fee > 0 && !holdFee ? 3 : 2) + TIP;

            // Never pay out short: refuse the sweep until gas drops. Both caps
            // bind: the merchant's own limit and 10% of this payment.
            if (reimbursement > t.maxReimbursement) revert GasTooHigh();
            if (reimbursement * 10_000 > gross * MAX_REWARD_BPS) revert GasTooHigh();

            // Taken from net (never from fee), so fee integrity is preserved.
            if (reimbursement > net) reimbursement = net;
            net -= reimbursement;
        }

        // ── Step 6: SafeERC20 transfers (Interactions) ─────────────────────────
        if (reimbursement > 0) {
            _usdc.safeTransfer(rewardTo, reimbursement);
        }
        if (fee > 0) {
            if (holdFee) emit FeeHeld(address(this), _payRef, _feeRecipient, fee);
            else _usdc.safeTransfer(_feeRecipient, fee);
        }
        if (net > 0) {
            _usdc.safeTransfer(t.merchant, net);
        }

        // ── Step 7: event ──────────────────────────────────────────────────────
        emit Received(_payRef, gross, net, fee, reimbursement, rewardTo);
    }

    // ─── Held fees, stray tokens, native USDC ───────────────────────────────────

    /// @notice Pay fees held for a fee recipient that was blacklisted at sweep
    ///         time, once it no longer is. Anyone may call; it only ever pays
    ///         the fee recipient fixed at creation.
    function releaseHeldFees() external nonReentrant {
        if (address(this) == SELF) revert NotAClone();
        uint256 amount_ = heldFees;
        if (amount_ == 0) revert NothingToSweep();
        IERC20 _usdc = usdc();
        address _feeRecipient = _terms().feeRecipient;
        (BlacklistResult f,) = _probeBlacklist(address(_usdc), _feeRecipient);
        if (f != BlacklistResult.Clear) revert FeeRecipientBlocked();
        heldFees = 0;
        _usdc.safeTransfer(_feeRecipient, amount_);
        emit HeldFeesReleased(address(this), _feeRecipient, amount_);
    }

    /// @notice Send any non-USDC token that landed here to the merchant. Anyone
    ///         may call; it can only ever pay the merchant fixed at creation.
    function rescueToken(address token) external nonReentrant {
        if (address(this) == SELF) revert NotAClone();
        IERC20 _usdc = usdc();
        if (token == address(_usdc)) revert CannotRescueUsdc();
        uint256 amount_ = IERC20(token).balanceOf(address(this));
        if (amount_ == 0) revert NothingToSweep();
        IERC20(token).safeTransfer(_terms().merchant, amount_);
        emit Rescued(token, _terms().merchant, amount_);
    }

    /// @notice On Arc, native USDC is the same balance as the ERC-20, so a plain
    ///         wallet "send" pays the slot. Elsewhere native coins would be
    ///         stranded, so they are refused.
    receive() external payable {
        if (address(this) == SELF) revert NotAClone();
        if (!ChainConfig.isArc()) revert NativeNotAccepted();
    }

    // ─── Internal helpers ──────────────────────────────────────────────────────

    /// @dev Gas spent so far plus the unmeasured overhead, in 6-decimal USDC.
    ///      Priced at the network base fee, not the sweeper's chosen priority
    ///      tip — otherwise an overpaying wallet trips GasTooHigh and the
    ///      merchant funds the sweeper's tip. TIP covers a normal priority fee.
    function _gasRefund6(uint256 g0, uint256 transfers) internal view returns (uint256) {
        uint256 price    = tx.gasprice < block.basefee ? tx.gasprice : block.basefee;
        uint256 overhead = GAS_BASE_OVERHEAD + GAS_PER_TRANSFER * transfers;
        return ((g0 - gasleft() + overhead) * price) / 1e12;
    }

    enum BlacklistResult { Clear, Blacklisted, CallFailed }

    /// @dev Probes isBlacklisted(address) on the USDC contract via staticcall.
    ///      Returns (CallFailed, false) if the call reverts or returns short data
    ///      — the caller must treat this as a quarantine trigger (fail-closed).
    function _probeBlacklist(address _usdcAddr, address who)
        internal
        view
        returns (BlacklistResult result, bool blacklisted_)
    {
        (bool ok, bytes memory ret) = _usdcAddr.staticcall(
            abi.encodeWithSignature("isBlacklisted(address)", who)
        );
        if (!ok || ret.length < 32) return (BlacklistResult.CallFailed, false);
        bool flag = abi.decode(ret, (bool));
        return flag
            ? (BlacklistResult.Blacklisted, true)
            : (BlacklistResult.Clear, false);
    }
}
