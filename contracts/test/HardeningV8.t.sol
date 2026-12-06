// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {SlotTestBase, MockUSDC} from "./Slot.t.sol";
import {SlotFactory}            from "../SlotFactory.sol";
import {Slot}                   from "../Slot.sol";

// v8: every attack from the v7 independent review, as a test that must now FAIL.

contract OtherToken {
    mapping(address => uint256) public balanceOf;
    function mint(address to, uint256 a) external { balanceOf[to] += a; }
    function transfer(address to, uint256 a) external returns (bool) {
        balanceOf[msg.sender] -= a; balanceOf[to] += a; return true;
    }
}

// ─── A-1 / A-2: blacklist freeze, fee escrow, no payout rewrites ─────────────

contract BlacklistFreezeTest is SlotTestBase {
    address internal platform = makeAddr("platform");
    address internal fresh    = makeAddr("fresh-wallet");

    function test_BlacklistedMerchantFundsStayFrozen() public {
        address slot = _slotFunded(0, 50e6);
        usdc.setBlacklisted(merchant, true);
        Slot(payable(slot)).sweep();
        assertTrue(Slot(payable(slot)).quarantined());
        assertEq(usdc.balanceOf(slot), 50e6, "frozen funds moved");

        // The v7 escape hatch is gone: no way to rewrite the payout.
        vm.prank(merchant);
        (bool ok,) = slot.call(abi.encodeWithSignature("resolveQuarantine(address,address,uint16)", fresh, address(0), uint16(0)));
        assertFalse(ok, "payout rewrite still possible");
        vm.prank(merchant);
        Slot(payable(slot)).sweep();
        assertEq(usdc.balanceOf(fresh), 0);
        assertEq(usdc.balanceOf(slot), 50e6);
    }

    function test_UnfreezesWhenCircleClearsMerchant() public {
        address slot = _slotFunded(0, 5e6);
        usdc.setBlacklisted(merchant, true);
        Slot(payable(slot)).sweep();
        usdc.setBlacklisted(merchant, false);
        vm.prank(merchant);
        Slot(payable(slot)).sweep();
        assertFalse(Slot(payable(slot)).quarantined(), "quarantine not cleared");
        assertEq(usdc.balanceOf(merchant), 5e6);
    }

    function test_BlacklistedFeeRecipient_MerchantPaid_FeeHeld() public {
        vm.prank(platform);
        address slot = factory.createSlot(merchant, ref1, 1000, platform, MAX_R);
        _fund(slot, 10e6);
        usdc.setBlacklisted(platform, true);
        vm.prank(merchant);
        Slot(payable(slot)).sweep();
        assertFalse(Slot(payable(slot)).quarantined(), "merchant should not be blocked by the fee wallet");
        assertEq(usdc.balanceOf(merchant), 9e6, "merchant gets net");
        assertEq(Slot(payable(slot)).heldFees(), 1e6, "fee escrowed");
        assertEq(usdc.balanceOf(slot), 1e6);
        assertEq(usdc.balanceOf(platform), 0);
    }

    function test_HeldFeeIsNotSweptToMerchant() public {
        vm.prank(platform);
        address slot = factory.createSlot(merchant, ref1, 1000, platform, MAX_R);
        _fund(slot, 10e6);
        usdc.setBlacklisted(platform, true);
        vm.prank(merchant);
        Slot(payable(slot)).sweep();
        vm.prank(merchant);
        vm.expectRevert(Slot.NothingToSweep.selector);
        Slot(payable(slot)).sweep();
        assertEq(usdc.balanceOf(slot), 1e6);
    }

    function test_HeldFeeReleasedOnceCleared() public {
        vm.prank(platform);
        address slot = factory.createSlot(merchant, ref1, 1000, platform, MAX_R);
        _fund(slot, 10e6);
        usdc.setBlacklisted(platform, true);
        vm.prank(merchant);
        Slot(payable(slot)).sweep();

        vm.expectRevert(Slot.FeeRecipientBlocked.selector);
        Slot(payable(slot)).releaseHeldFees();

        usdc.setBlacklisted(platform, false);
        vm.prank(stranger);
        Slot(payable(slot)).releaseHeldFees();
        assertEq(usdc.balanceOf(platform), 1e6);
        assertEq(Slot(payable(slot)).heldFees(), 0);
    }

    function test_ReleaseWithNothingHeldReverts() public {
        address slot = _slot(0);
        vm.expectRevert(Slot.NothingToSweep.selector);
        Slot(payable(slot)).releaseHeldFees();
    }
}

// ─── H-2: native USDC on Arc ─────────────────────────────────────────────────

contract NativeReceiveTest is SlotTestBase {
    function test_AcceptsNativeValueOnArc() public {
        address slot = _slot(0);
        vm.deal(stranger, 1 ether);
        vm.prank(stranger);
        (bool ok,) = slot.call{value: 1 ether}("");
        assertTrue(ok, "native USDC send to a slot must work on Arc");
    }

    function test_RejectsNativeValueOffArc() public {
        vm.chainId(11155111);
        address sepoliaUsdc = 0x1c7D4B196Cb0C7B01d743Fbc6116a902379C7238;
        vm.etch(sepoliaUsdc, address(usdc).code);
        address slot = factory.createSlot(merchant, ref1, 0, address(0), MAX_R);
        vm.deal(stranger, 1 ether);
        vm.prank(stranger);
        (bool ok,) = slot.call{value: 1 ether}("");
        assertFalse(ok, "ETH would be stuck: must be refused off Arc");
    }
}

// ─── A-3: stuck tokens ───────────────────────────────────────────────────────

contract RescueTest is SlotTestBase {
    function test_RescueSendsOtherTokenToMerchant() public {
        address slot = _slot(0);
        OtherToken t = new OtherToken();
        t.mint(slot, 1_000e6);
        vm.prank(stranger);
        Slot(payable(slot)).rescueToken(address(t));
        assertEq(t.balanceOf(merchant), 1_000e6);
        assertEq(t.balanceOf(stranger), 0);
    }

    function test_CannotRescueUsdc() public {
        address slot = _slotFunded(0, 1e6);
        vm.expectRevert(Slot.CannotRescueUsdc.selector);
        Slot(payable(slot)).rescueToken(address(usdc));
    }

    function test_RescueEmptyReverts() public {
        address slot = _slot(0);
        OtherToken t = new OtherToken();
        vm.expectRevert(Slot.NothingToSweep.selector);
        Slot(payable(slot)).rescueToken(address(t));
    }
}

// ─── A-4: recovery no longer depends on the creator ─────────────────────────

contract RecoverSlotTest is SlotTestBase {
    address internal platform = makeAddr("platform");
    address internal constant SEPOLIA_USDC = 0x1c7D4B196Cb0C7B01d743Fbc6116a902379C7238;

    function _goOffArc() internal {
        vm.chainId(11155111);
        vm.etch(SEPOLIA_USDC, address(usdc).code);
    }

    function test_CreatorIsRecorded() public {
        vm.prank(platform);
        address slot = factory.createSlot(merchant, ref1, 0, address(0), MAX_R);
        assertEq(factory.creatorOf(slot), platform);
    }

    function test_AnyoneRedeploysAtTheCreatorsAddressOffArc() public {
        bytes memory args = _args(merchant, ref1, 0, address(0), MAX_R);
        address onArc = factory.predict(platform, args);
        _goOffArc();
        MockUSDC(SEPOLIA_USDC).mint(onArc, 50_000); // paid on the wrong chain
        vm.prank(merchant); // the platform is gone; the merchant recovers
        address slot = factory.recoverSlot(platform, args);
        assertEq(slot, onArc, "same address as on Arc");
        assertEq(Slot(payable(slot)).feeBps(), 0, "recovery slots never take a fee");
        Slot(payable(slot)).sweep();
        assertEq(MockUSDC(SEPOLIA_USDC).balanceOf(merchant), 50_000);
    }

    function test_RecoverSlotRefusedOnArc() public {
        bytes memory args = _args(merchant, ref1, 0, address(0), MAX_R);
        vm.expectRevert(SlotFactory.OnlyOffArc.selector);
        factory.recoverSlot(platform, args);
    }

    function test_RecoverSlotRefusesBlacklistedMerchant() public {
        _goOffArc();
        MockUSDC(SEPOLIA_USDC).setBlacklisted(merchant, true);
        bytes memory args = _args(merchant, ref1, 0, address(0), MAX_R);
        vm.expectRevert(SlotFactory.BlacklistedPayout.selector);
        factory.recoverSlot(platform, args);
    }

    function test_RecoverSlotRefusesMalformedArgs() public {
        _goOffArc();
        vm.expectRevert();
        factory.recoverSlot(platform, hex"deadbeef");
        vm.expectRevert();
        factory.recoverSlot(platform, "");
    }

    /// Only canonical abi.encode output is accepted — anything that decodes to
    /// the same terms but isn't byte-identical reverts MalformedArgs.
    function test_RecoverSlotRefusesNonCanonicalArgs() public {
        _goOffArc();
        bytes memory args = _args(merchant, ref1, 0, address(0), MAX_R);

        // Trailing junk bytes.
        vm.expectRevert(SlotFactory.MalformedArgs.selector);
        factory.recoverSlot(platform, bytes.concat(args, hex"00"));
        vm.expectRevert(SlotFactory.MalformedArgs.selector);
        factory.predict(platform, bytes.concat(args, hex"00"));

        // Non-canonical dynamic offset: the label tail is moved 64 bytes later,
        // decode yields the same terms but the blob isn't standard abi.encode.
        bytes memory withLabel = factory.encodeArgs(merchant, ref1, 0, address(0), MAX_R, 5, 0, "hi");
        bytes memory bent = new bytes(withLabel.length + 64);
        for (uint256 i; i < withLabel.length; ++i) bent[i] = withLabel[i];
        // string offset word (slot 7): 0x100 -> 0x140; length word + tail move with it.
        bent[7 * 32 + 30] = 0x01; bent[7 * 32 + 31] = 0x40; // offset 0x140
        bent[0x140 + 31] = bytes1(uint8(2)); // length "hi"
        bent[0x160] = "h"; bent[0x161] = "i";
        vm.expectRevert(SlotFactory.MalformedArgs.selector);
        factory.recoverSlot(platform, bent);
        vm.expectRevert(SlotFactory.MalformedArgs.selector);
        factory.predict(platform, bent);

        // Dirty high bits on a narrow field (expiresAt uint64) — decode or
        // canonical check must revert; either way no slot may be deployed.
        bytes memory dirty = _args(merchant, ref1, 0, address(0), MAX_R);
        dirty[6 * 32] = bytes1(0xff); // pad byte above the uint64's low 8 bytes
        uint256 before = factory.slotCount();
        vm.expectRevert();
        factory.recoverSlot(platform, dirty);
        assertEq(factory.slotCount(), before, "non-canonical args deployed a slot");
    }

    /// The original request had a fee: on the foreign chain the fee is inert
    /// and the merchant still receives 100% of the stray payment.
    function test_RecoveredFeeTermsPayMerchantInFullOffArc() public {
        bytes memory args = _args(merchant, ref1, 500, feeRecipient, MAX_R);
        address onArc = factory.predict(platform, args);
        _goOffArc();
        MockUSDC(SEPOLIA_USDC).mint(onArc, 60_000);
        address slot = factory.recoverSlot(platform, args);
        assertEq(slot, onArc);
        assertEq(Slot(payable(slot)).feeBps(), 500, "original args kept");
        Slot(payable(slot)).sweep();
        assertEq(MockUSDC(SEPOLIA_USDC).balanceOf(merchant), 60_000, "merchant gets 100% off Arc");
        assertEq(MockUSDC(SEPOLIA_USDC).balanceOf(feeRecipient), 0, "fee is inert off Arc");
    }

    /// Fuzz: args produced "on Arc" reproduce the same address off Arc, and any
    /// single-field tamper moves the address.
    function testFuzz_RecoverSlotRoundTripsAddress(
        address m, bytes32 ref, uint16 feeBps_, uint256 maxR, uint256 amount_, uint64 expiry_
    ) public {
        vm.assume(m != address(0) && m != address(factory) && m != address(this));
        vm.assume(uint160(m) > 32); // skip precompiles that reject the blacklist probe
        feeBps_ = uint16(bound(feeBps_, 0, 1000));
        maxR    = bound(maxR, TIP, 1e12);
        amount_ = bound(amount_, 0, type(uint256).max - 1);
        expiry_ = uint64(bound(expiry_, 0, type(uint64).max - 1));
        address fp = feeBps_ > 0 ? feeRecipient : address(0);
        bytes memory args = factory.encodeArgs(m, ref, feeBps_, fp, maxR, amount_, expiry_, "");
        if (m == feeRecipient && feeBps_ > 0) return; // would blacklist-check the fee wallet below
        vm.assume(!usdc.blacklisted(m));

        address arcAddr = factory.predict(platform, args);
        _goOffArc();
        vm.prank(stranger);
        address slot = factory.recoverSlot(platform, args);
        assertEq(slot, arcAddr, "recovered address differs");

        // Any tampered field must yield a different address.
        bytes memory tampered = factory.encodeArgs(m, ref, feeBps_, fp, maxR + 1, amount_, expiry_, "");
        assertTrue(factory.predict(platform, tampered) != arcAddr, "cap tamper collided");
        tampered = factory.encodeArgs(m, ref, feeBps_, fp, maxR, amount_ + 1, expiry_, "");
        assertTrue(factory.predict(platform, tampered) != arcAddr, "amount tamper collided");
    }

    /// slotArgs is the recovery read path: returns the exact args to replay.
    function test_SlotArgsRoundTrips() public {
        vm.prank(platform);
        address slot = factory.createRequest(merchant, ref1, 250, feeRecipient, MAX_R, 7e6, "Invoice", 0);
        bytes memory args = factory.slotArgs(slot);
        assertEq(args, factory.encodeArgs(merchant, ref1, 250, feeRecipient, MAX_R, 7e6, 0, "Invoice"));

        _goOffArc();
        // On the foreign chain the same factory (same CREATE2 address) would
        // produce this slot for these args — recovery replays them verbatim.
        assertEq(factory.predict(platform, args), slot, "args from slotArgs reproduce the address");
    }
}

// ─── A-5 / A-6: collectors can only claim for themselves ────────────────────

contract CollectorRulesTest is SlotTestBase {
    address internal collector = makeAddr("collector");

    function test_StrangerCannotSweepForMerchantToGriefCollectors() public {
        address slot = _slotFunded(0, 1e6);
        vm.prank(stranger);
        vm.expectRevert(Slot.NotRewardRecipient.selector);
        Slot(payable(slot)).sweepFor(merchant);
    }

    function test_CannotCreditAnotherAddressOnTheLeaderboard() public {
        address slot = _slotFunded(0, 1e6);
        vm.prank(stranger);
        vm.expectRevert(Slot.NotRewardRecipient.selector);
        Slot(payable(slot)).sweepFor(makeAddr("vitalik.eth"));
    }

    function test_SweepForSelfWorks() public {
        address slot = _slotFunded(0, 1e6);
        vm.prank(collector);
        Slot(payable(slot)).sweepFor(collector);
        assertGt(usdc.balanceOf(collector), 0);
    }

    function test_SweepManyStillPaysTheRealCaller() public {
        address slot = _slotFunded(0, 1e6);
        address[] memory list = new address[](1);
        list[0] = slot;
        vm.prank(collector);
        factory.sweepMany(list);
        assertGt(usdc.balanceOf(collector), 0);
        (uint64 n,) = factory.collectorStats(collector);
        assertEq(n, 1);
    }
}

// ─── A-7: a collector never takes more than 10% of a payment ────────────────

contract RewardCapTest is SlotTestBase {
    address internal collector = makeAddr("collector");

    function test_SmallPaymentAtHighGasWaitsForCheaperGas() public {
        address slot = _slotFunded(0, 100_000); // 0.1 USDC
        vm.fee(140 gwei);
        vm.txGasPrice(140 gwei);
        vm.prank(collector);
        vm.expectRevert(Slot.GasTooHigh.selector);
        Slot(payable(slot)).sweep();
        vm.prank(merchant); // the merchant can always take it all
        Slot(payable(slot)).sweep();
        assertEq(usdc.balanceOf(merchant), 100_000);
    }

    function testFuzz_RewardWithinTenPercent(uint256 gross, uint256 baseFee) public {
        gross   = bound(gross, MIN_SWEEP, 1_000e6);
        baseFee = bound(baseFee, 1 gwei, 500 gwei);
        address slot = _slotFunded(0, gross);
        vm.fee(baseFee);
        vm.txGasPrice(baseFee);
        vm.prank(collector);
        try Slot(payable(slot)).sweep() {
            assertLe(usdc.balanceOf(collector) * 10, gross, "reward above 10% of the payment");
        } catch {}
    }
}
