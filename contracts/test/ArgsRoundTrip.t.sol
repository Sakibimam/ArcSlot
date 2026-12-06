// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {SlotTestBase, MockUSDC} from "./Slot.t.sol";
import {SlotFactory}            from "../SlotFactory.sol";
import {Slot}                   from "../Slot.sol";

// v10: the clone's immutable args are the single source of truth for terms.
// encodeArgs / predictRequest / slotArgs / requestOf / the Slot getters must
// all agree for arbitrary terms — including labels with arbitrary bytes.
contract ArgsRoundTripTest is SlotTestBase {
    address internal creator = makeAddr("creator");

    function testFuzz_ArgsRoundTrip(
        address m, bytes32 ref, uint16 feeBps_, uint256 maxR, uint256 amount_, uint64 expiry_
    ) public {
        vm.assume(m != address(0));
        vm.assume(uint160(m) > 32);
        vm.assume(m.code.length == 0); // EOAs only — the blacklist probe needs a clean staticcall
        feeBps_ = uint16(bound(feeBps_, 0, 1000));
        maxR    = bound(maxR, TIP, type(uint128).max);
        if (expiry_ != 0 && expiry_ <= block.timestamp) expiry_ = 0; // BadExpiry is createRequest-only
        address fp = feeBps_ > 0 ? feeRecipient : address(0);

        bytes memory args = factory.encodeArgs(m, ref, feeBps_, fp, maxR, amount_, expiry_, "L");
        address predicted = factory.predict(creator, args);
        assertEq(
            factory.predictRequest(creator, m, ref, feeBps_, fp, maxR, amount_, "L", expiry_),
            predicted,
            "predictRequest disagrees with predict"
        );

        vm.prank(creator);
        address slot = factory.createRequest(m, ref, feeBps_, fp, maxR, amount_, "L", expiry_);
        assertEq(slot, predicted);

        // slotArgs hands back the exact blob.
        assertEq(factory.slotArgs(slot), args, "slotArgs round-trip failed");

        // The clone's getters decode the same terms.
        Slot s = Slot(payable(slot));
        assertEq(s.merchant(), m);
        assertEq(s.payRef(), ref);
        assertEq(s.feeBps(), feeBps_);
        assertEq(s.feeRecipient(), fp);
        assertEq(s.maxReimbursement(), maxR);
        assertEq(s.amount(), amount_);
        assertEq(s.expiresAt(), expiry_);
        assertEq(s.label(), "L");

        // requestOf assembles the registry entry from the same args.
        SlotFactory.Request memory r = factory.requestOf(slot);
        assertTrue(r.exists);
        assertEq(r.creator, creator);
        assertEq(r.merchant, m);
        assertEq(r.amount, amount_);
        assertEq(r.expiresAt, expiry_);
        assertEq(r.label, "L");
        assertEq(r.createdAt, uint64(block.timestamp));
    }

    /// Labels are stored raw — bytes that are not valid UTF-8 must still
    /// round-trip through args, the clone and the registry.
    function testFuzz_LabelBytesRoundTrip(bytes calldata rawLabel) public {
        vm.assume(rawLabel.length <= 80);
        string memory label = string(rawLabel);
        vm.prank(creator);
        address slot = factory.createRequest(merchant, ref1, 0, address(0), MAX_R, 1, label, 0);
        assertEq(Slot(payable(slot)).label(), label, "clone label differs");
        assertEq(factory.requestOf(slot).label, label, "registry label differs");
    }

    function test_81ByteLabelReverts() public {
        bytes memory b = new bytes(81);
        vm.expectRevert(SlotFactory.LabelTooLong.selector);
        factory.createRequest(merchant, ref1, 0, address(0), MAX_R, 1, string(b), 0);
    }

    function test_80ByteLabelAccepted() public {
        bytes memory b = new bytes(80);
        factory.createRequest(merchant, ref1, 0, address(0), MAX_R, 1, string(b), 0);
    }

    /// slotArgs only answers for slots this factory deployed.
    function test_SlotArgsRejectsForeignAddress() public {
        vm.expectRevert(SlotFactory.NotSlot.selector);
        factory.slotArgs(makeAddr("not-a-slot"));
    }
}
