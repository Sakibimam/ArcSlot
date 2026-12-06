// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Clones}      from "@openzeppelin/contracts/proxy/Clones.sol";
import {Create2}     from "@openzeppelin/contracts/utils/Create2.sol";
import {Slot}        from "./Slot.sol";
import {ChainConfig} from "./ChainConfig.sol";

/// @title SlotFactory
/// @notice Deploys Slot clones (EIP-1167 minimal proxies with the slot's terms
///         appended as immutable arguments) at deterministic addresses.
///
///         The address of a Slot commits to (creator, merchant, payRef) AND to
///         every term in the args blob:
///           salt    = keccak256(abi.encode(creator, merchant, payRef))
///           address = CREATE2(implementation, args, salt)
///         The creator is msg.sender, so a front-runner copying the transaction
///         always lands on a different address and the original still succeeds.
///
///         The implementation is deployed by this constructor with plain CREATE
///         (nonce 1), so it sits at the same address on every chain where the
///         factory itself sits at its CREATE2 address.
///
///         The factory also keeps the on-chain request registry (packed
///         SlotInfo per clone) and collector stats for the leaderboard.
contract SlotFactory {
    // ─── Limits ────────────────────────────────────────────────────────────────

    uint16  internal constant MAX_FEE_BPS     = 1_000; // 10% — absolute ceiling
    uint256 internal constant MAX_LABEL_BYTES = 80;    // request label hard cap

    // ─── Immutable configuration ───────────────────────────────────────────────

    /// @notice The Slot implementation all clones point at. Deployed by this
    ///         constructor, so it is the same address on every chain.
    address public immutable implementation;
    /// @notice Flat caller tip for sweep() in 6-decimal USDC units.
    uint256 public immutable tip;
    /// @notice Minimum balance required before sweep() distributes on Arc.
    uint256 public immutable minSweep;

    // ─── Registry ──────────────────────────────────────────────────────────────

    /// @notice One packed storage slot per deployed clone.
    struct SlotInfo {
        address creator;
        uint48  createdAt;
        bool    isRequest;
    }
    mapping(address => SlotInfo) internal _info;

    /// @notice All deployed slots, oldest first (plain slots and requests).
    address[] internal _allSlots;
    /// @notice creator => request slots, oldest first.
    mapping(address => address[]) internal _byCreator;

    // ─── Collector stats (public leaderboard) ──────────────────────────────────

    struct CollectorStats {
        uint64  collections; // sweeps by this collector (not the merchant)
        uint192 delivered;   // gross USDC those sweeps moved (6-decimal)
    }
    mapping(address => CollectorStats) public collectorStats;
    address[] internal _collectors;
    uint256 public totalCollections;
    uint256 public totalDelivered;

    event Collected(address indexed collector, address indexed slot, uint256 gross);

    // ─── Request ───────────────────────────────────────────────────────────────

    /// @notice Stored-request metadata assembled from _info + the clone's args.
    struct Request {
        bool    exists;
        address creator;
        address merchant;
        uint256 amount;
        uint64  createdAt;
        uint64  expiresAt;    // unix timestamp; 0 = no expiry
        string  label;
    }

    // ─── Events ────────────────────────────────────────────────────────────────

    /// @param slot         Deployed clone address.
    /// @param merchant     Merchant the slot pays to.
    /// @param payRef       Payment reference.
    /// @param creator      Caller that owns the address commitment.
    /// @param feeBps       Fee in basis points forwarded to feeRecipient.
    /// @param feeRecipient Recipient of the fee (must be non-zero if feeBps > 0).
    event SlotCreated(
        address indexed slot,
        address indexed merchant,
        bytes32 indexed payRef,
        address creator,
        uint16  feeBps,
        address feeRecipient
    );

    /// @param slot     Deployed clone address.
    /// @param creator  Request owner.
    /// @param merchant Merchant the slot pays to.
    /// @param amount   Requested amount in 6-decimal USDC.
    /// @param label    Human-readable label (≤ 80 bytes).
    /// @param expiresAt Expiry timestamp (0 = none).
    event RequestCreated(
        address indexed slot,
        address indexed creator,
        address indexed merchant,
        uint256 amount,
        string  label,
        uint64  expiresAt
    );

    // ─── Errors ────────────────────────────────────────────────────────────────

    error ZeroMerchant();
    error FeeBpsTooHigh();
    error ZeroFeeRecipient();
    error ReferenceAlreadyUsed();
    error LabelTooLong();
    error BadExpiry();
    error FeeNotAllowedOffArc();
    error MaxReimbursementBelowTip();
    error BlacklistedPayout();
    error OnlyOffArc();
    error NotSlot();
    error MalformedArgs();

    // ─── Constructor ───────────────────────────────────────────────────────────

    /// @param _tip      Flat caller tip in 6-decimal USDC units.
    /// @param _minSweep Minimum gross balance to allow a non-merchant sweep on Arc.
    constructor(uint256 _tip, uint256 _minSweep) {
        // Plain CREATE at nonce 1: deterministic from this contract's CREATE2
        // address, so the implementation address is identical on every chain.
        implementation = address(new Slot(_tip, _minSweep));
        tip            = _tip;
        minSweep       = _minSweep;
    }

    /// @notice ERC-20 USDC on this chain (6-decimal interface only).
    function usdc() public view returns (address) {
        return ChainConfig.usdc();
    }

    // ─── Create ────────────────────────────────────────────────────────────────

    /// @notice Deploy a payment slot for (merchant, payRef) committed to the caller.
    /// @param merchant          Recipient of swept funds. Must be non-zero and
    ///                          not USDC-blacklisted.
    /// @param payRef            Payment reference (arbitrary bytes32).
    /// @param feeBps            Fee in basis points (0 – 1000).
    /// @param feeRecipient      Recipient of the fee (non-zero if feeBps > 0).
    /// @param maxReimbursement  Cap on stranger gas refunds (>= tip).
    /// @return slot             Address of the deployed clone.
    function createSlot(
        address merchant,
        bytes32 payRef,
        uint16  feeBps,
        address feeRecipient,
        uint256 maxReimbursement
    ) external returns (address slot) {
        bytes memory args = encodeArgs(merchant, payRef, feeBps, feeRecipient, maxReimbursement, 0, 0, "");
        if (feeBps > 0 && !ChainConfig.isArc()) revert FeeNotAllowedOffArc();
        _checkTerms(merchant, feeBps, feeRecipient, maxReimbursement, "");
        slot = _clone(msg.sender, args, merchant, payRef, false);
        emit SlotCreated(slot, merchant, payRef, msg.sender, feeBps, feeRecipient);
    }

    /// @notice Deploy a payment slot that also stores a request on-chain.
    ///         The request label/amount/expiry travel in the clone args.
    /// @param label    UTF-8 label, ≤ 80 bytes.
    /// @param expiresAt Request expiry timestamp; must be 0 or in the future.
    function createRequest(
        address merchant,
        bytes32 payRef,
        uint16  feeBps,
        address feeRecipient,
        uint256 maxReimbursement,
        uint256 amount,
        string  calldata label,
        uint64  expiresAt
    ) external returns (address slot) {
        if (bytes(label).length > MAX_LABEL_BYTES) revert LabelTooLong();
        if (expiresAt != 0 && expiresAt <= block.timestamp) revert BadExpiry();
        bytes memory args = encodeArgs(merchant, payRef, feeBps, feeRecipient, maxReimbursement, amount, expiresAt, label);
        if (feeBps > 0 && !ChainConfig.isArc()) revert FeeNotAllowedOffArc();
        _checkTerms(merchant, feeBps, feeRecipient, maxReimbursement, label);
        slot = _clone(msg.sender, args, merchant, payRef, true);
        _byCreator[msg.sender].push(slot);
        emit SlotCreated(slot, merchant, payRef, msg.sender, feeBps, feeRecipient);
        emit RequestCreated(slot, msg.sender, merchant, amount, label, expiresAt);
    }

    /// @notice Re-deploy a slot on a foreign chain using the exact args it was
    ///         created with on Arc, at the same address, for the same creator.
    ///         Anyone may call — the address commits to creator AND every term,
    ///         so nothing can be hijacked. Recovered slots are payout-only:
    ///         fees are inert off Arc and 100% goes to the merchant.
    ///         Reverts on Arc (there the original createRequest path is used).
    function recoverSlot(address creator, bytes calldata args) external returns (address slot) {
        if (ChainConfig.isArc()) revert OnlyOffArc();
        (address merchant, bytes32 payRef, uint16 feeBps, address feeRecipient, uint256 maxReimbursement, uint256 amount, uint64 expiresAt, string memory label) =
            _decodeArgs(args);
        _requireCanonical(args, merchant, payRef, feeBps, feeRecipient, maxReimbursement, amount, expiresAt, label);
        // Same validation as create (minus FeeNotAllowedOffArc — fees are inert here).
        _checkTerms(merchant, feeBps, feeRecipient, maxReimbursement, label);
        slot = _clone(creator, args, merchant, payRef, false);
        emit SlotCreated(slot, merchant, payRef, creator, feeBps, feeRecipient);
    }

    // ─── Predict / args views ──────────────────────────────────────────────────

    /// @notice The CREATE2 address a creator's args blob would land on.
    function predict(address creator, bytes calldata args) external view returns (address) {
        (address merchant, bytes32 payRef, uint16 feeBps, address feeRecipient, uint256 maxReimbursement, uint256 amount, uint64 expiresAt, string memory label) =
            _decodeArgs(args);
        _requireCanonical(args, merchant, payRef, feeBps, feeRecipient, maxReimbursement, amount, expiresAt, label);
        return Clones.predictDeterministicAddressWithImmutableArgs(
            implementation, args, keccak256(abi.encode(creator, merchant, payRef))
        );
    }

    /// @notice Convenience: the address createRequest with these params lands on.
    function predictRequest(
        address creator,
        address merchant,
        bytes32 payRef,
        uint16  feeBps,
        address feeRecipient,
        uint256 maxReimbursement,
        uint256 amount,
        string  calldata label,
        uint64  expiresAt
    ) external view returns (address) {
        bytes memory args = encodeArgs(merchant, payRef, feeBps, feeRecipient, maxReimbursement, amount, expiresAt, label);
        return Clones.predictDeterministicAddressWithImmutableArgs(
            implementation, args, keccak256(abi.encode(creator, merchant, payRef))
        );
    }

    /// @notice Build the immutable-args blob for a set of slot terms. Pure, so
    ///         app/recovery code can reproduce on-chain encoding exactly.
    function encodeArgs(
        address merchant,
        bytes32 payRef,
        uint16  feeBps,
        address feeRecipient,
        uint256 maxReimbursement,
        uint256 amount,
        uint64  expiresAt,
        string  memory label
    ) public pure returns (bytes memory) {
        return abi.encode(merchant, payRef, feeBps, feeRecipient, maxReimbursement, amount, expiresAt, label);
    }

    /// @notice The immutable-args blob a registered slot was deployed with —
    ///         what recoverSlot needs on the foreign chain. Reverts for
    ///         addresses the factory did not deploy.
    function slotArgs(address slot) external view returns (bytes memory) {
        if (!isSlot(slot)) revert NotSlot();
        return Clones.fetchCloneArgs(slot);
    }

    // ─── Registry views ────────────────────────────────────────────────────────

    /// @notice True if this factory deployed `slot`.
    function isSlot(address slot) public view returns (bool) {
        return _info[slot].creator != address(0);
    }

    /// @notice Creator a slot's address is committed to (zero if not ours).
    function creatorOf(address slot) external view returns (address) {
        return _info[slot].creator;
    }

    /// @notice Request metadata for a slot. `exists` is false for plain slots
    ///         and addresses the factory did not deploy.
    function requestOf(address slot) external view returns (Request memory r) {
        SlotInfo memory i = _info[slot];
        if (!i.isRequest) return r;
        (address merchant,,,,, uint256 amount, uint64 expiresAt, string memory label) =
            _decodeArgs(Clones.fetchCloneArgs(slot));
        return Request({
            exists:    true,
            creator:   i.creator,
            merchant:  merchant,
            amount:    amount,
            createdAt: i.createdAt,
            expiresAt: expiresAt,
            label:     label
        });
    }

    /// @notice Total slots deployed by this factory.
    function slotCount() external view returns (uint256) {
        return _allSlots.length;
    }

    /// @notice Every slot, oldest first, paginated (lets collector bots find
    ///         work with view calls instead of log scans).
    function slotsPage(uint256 offset, uint256 limit) external view returns (address[] memory page) {
        page = _page(_allSlots, offset, limit);
    }

    /// @notice Number of requests a creator owns.
    function requestCount(address creator) external view returns (uint256) {
        return _byCreator[creator].length;
    }

    /// @notice Paginated view over a creator's requests, oldest first.
    function requestsOf(address creator, uint256 offset, uint256 limit)
        external
        view
        returns (address[] memory page)
    {
        page = _page(_byCreator[creator], offset, limit);
    }

    function _page(address[] storage all, uint256 offset, uint256 limit) internal view returns (address[] memory page) {
        if (offset >= all.length) return new address[](0);
        uint256 end = offset + limit > all.length || offset + limit < offset ? all.length : offset + limit;
        page = new address[](end - offset);
        for (uint256 i = offset; i < end; ++i) page[i - offset] = all[i];
    }

    // ─── Collector stats views ─────────────────────────────────────────────────

    function collectorCount() external view returns (uint256) {
        return _collectors.length;
    }

    function collectorsPage(uint256 offset, uint256 limit)
        external view returns (address[] memory who, CollectorStats[] memory stats)
    {
        who = _page(_collectors, offset, limit);
        stats = new CollectorStats[](who.length);
        for (uint256 i; i < who.length; ++i) stats[i] = collectorStats[who[i]];
    }

    /// @notice Called by this factory's slots when someone other than the
    ///         merchant collects. Feeds the public collector leaderboard.
    function recordCollect(address collector, uint256 gross) external {
        if (!isSlot(msg.sender)) revert NotSlot();
        CollectorStats storage st = collectorStats[collector];
        if (st.collections == 0) _collectors.push(collector);
        st.collections += 1;
        st.delivered   += uint192(gross);
        totalCollections += 1;
        totalDelivered   += gross;
        emit Collected(collector, msg.sender, gross);
    }

    // ─── Batch sweep ───────────────────────────────────────────────────────────

    /// @notice Sweep a batch of Slot addresses. Each slot's sweepFor() is called
    ///         in a try/catch so one failing slot cannot block the rest.
    ///         Gas is not capped per slot, so an oversized batch can exceed the
    ///         block gas limit; callers should keep batches small.
    /// @param slotAddresses Array of Slot clone addresses to sweep.
    function sweepMany(address[] calldata slotAddresses) external {
        uint256 n = slotAddresses.length;
        for (uint256 i; i < n; ++i) {
            if (slotAddresses[i] == address(0)) continue;
            // sweepFor: inside the slot msg.sender is this factory, so name the
            // real caller or the reward would be stuck here.
            try Slot(payable(slotAddresses[i])).sweepFor(msg.sender) {
                // success
            } catch {
                // swallow: one bad slot cannot block the rest
            }
        }
    }

    // ─── Internal ──────────────────────────────────────────────────────────────

    function _clone(
        address creator,
        bytes memory args,
        address merchant,
        bytes32 payRef,
        bool    isRequest
    ) internal returns (address slot) {
        bytes32 salt = keccak256(abi.encode(creator, merchant, payRef));
        // Same initcode Clones.cloneDeterministicWithImmutableArgs produces —
        // built once so predict and deploy share it.
        bytes memory bytecode = _cloneInitcode(args);
        slot = Create2.computeAddress(salt, keccak256(bytecode));
        if (isSlot(slot)) revert ReferenceAlreadyUsed();
        Create2.deploy(0, salt, bytecode);
        _info[slot] = SlotInfo({
            creator:   creator,
            createdAt: uint48(block.timestamp),
            isRequest: isRequest
        });
        _allSlots.push(slot);
    }

    /// @dev The exact EIP-1167-with-args initcode OpenZeppelin's Clones library
    ///      builds (kept byte-identical so clone code matches the library's).
    function _cloneInitcode(bytes memory args) internal view returns (bytes memory) {
        if (args.length > 0x5fd3) revert Clones.CloneArgumentsTooLong();
        return abi.encodePacked(
            hex"61",
            uint16(args.length + 0x2d),
            hex"3d81600a3d39f3363d3d373d3d3d363d73",
            implementation,
            hex"5af43d82803e903d91602b57fd5bf3",
            args
        );
    }

    function _checkTerms(
        address merchant,
        uint16  feeBps,
        address feeRecipient,
        uint256 maxReimbursement,
        string memory label
    ) internal view {
        if (merchant == address(0))                         revert ZeroMerchant();
        if (feeBps > MAX_FEE_BPS)                           revert FeeBpsTooHigh();
        if (feeBps > 0 && feeRecipient == address(0))       revert ZeroFeeRecipient();
        if (maxReimbursement < tip)                         revert MaxReimbursementBelowTip();
        if (bytes(label).length > MAX_LABEL_BYTES)          revert LabelTooLong();
        // Fail-OPEN here — only a confirmed blacklisting blocks creation; the
        // Slot's own fail-closed probe still guards every sweep.
        if (_isBlacklisted(merchant)) revert BlacklistedPayout();
        if (feeBps > 0 && _isBlacklisted(feeRecipient)) revert BlacklistedPayout();
    }

    /// @dev Rejects non-canonical arg blobs: args must be exactly the
    ///      standard abi.encode of the decoded terms — no trailing junk, no
    ///      non-standard string offsets, no dirty padding.
    function _requireCanonical(
        bytes memory args,
        address merchant,
        bytes32 payRef,
        uint16  feeBps,
        address feeRecipient,
        uint256 maxReimbursement,
        uint256 amount,
        uint64  expiresAt,
        string memory label
    ) internal pure {
        if (keccak256(args) != keccak256(abi.encode(merchant, payRef, feeBps, feeRecipient, maxReimbursement, amount, expiresAt, label)))
            revert MalformedArgs();
    }

    /// @dev True only on a confirmed blacklisting; a failed probe does not block
    ///      creation (the slot's own fail-closed check still guards every sweep).
    function _isBlacklisted(address who) internal view returns (bool) {
        (bool ok, bytes memory ret) = ChainConfig.usdc().staticcall(
            abi.encodeWithSignature("isBlacklisted(address)", who)
        );
        return ok && ret.length >= 32 && abi.decode(ret, (bool));
    }

    function _decodeArgs(bytes memory args)
        internal
        pure
        returns (
            address merchant,
            bytes32 payRef,
            uint16  feeBps,
            address feeRecipient,
            uint256 maxReimbursement,
            uint256 amount,
            uint64  expiresAt,
            string memory label
        )
    {
        return abi.decode(
            args,
            (address, bytes32, uint16, address, uint256, uint256, uint64, string)
        );
    }
}
