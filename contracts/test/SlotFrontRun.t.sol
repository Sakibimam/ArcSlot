// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {SlotTestBase} from "./Slot.t.sol";
import {SlotFactory}  from "../SlotFactory.sol";
import {Slot}         from "../Slot.sol";

// ═══════════════════════════════════════════════════════════════════════════════
// AUDIT H-1: a slot's address commits to its creator AND every term, so copying
// a pending createSlot/createRequest — by another sender or with any term
// changed — lands somewhere else and the original still succeeds.
// ═══════════════════════════════════════════════════════════════════════════════

contract SlotFrontRunTest is SlotTestBase {
    address internal creator  = makeAddr("creator");
    address internal attacker = makeAddr("attacker");

    function test_PredictBindsCreator() public view {
        assertTrue(
            _predict(creator, merchant, ref1, 0, address(0), MAX_R)
                != _predict(attacker, merchant, ref1, 0, address(0), MAX_R),
            "different creators must get different addresses"
        );
    }

    function test_PredictMatchesDeployedForCaller() public {
        address predicted = _predict(creator, merchant, ref1, 100, feeRecipient, MAX_R);
        vm.prank(creator);
        address deployed = factory.createSlot(merchant, ref1, 100, feeRecipient, MAX_R);
        assertEq(deployed, predicted, "predict != deployed");
    }

    function test_FrontRunCreateSlotCannotHijackFees() public {
        address expected = _predict(creator, merchant, ref1, 0, address(0), MAX_R);

        // Attacker copies (merchant, payRef) with a 10% fee to themselves.
        vm.prank(attacker);
        address hijack = factory.createSlot(merchant, ref1, 1000, attacker, MAX_R);
        assertTrue(hijack != expected, "front-run must not land on the merchant's address");

        // The merchant's own transaction still succeeds, with their terms.
        vm.prank(creator);
        address slot = factory.createSlot(merchant, ref1, 0, address(0), MAX_R);
        assertEq(slot, expected);
        assertEq(Slot(payable(slot)).feeBps(), 0);
        assertEq(Slot(payable(slot)).feeRecipient(), address(0));
    }

    /// v10: even from the SAME creator, changing a single term changes the
    /// address — a mempool copy with tampered terms can never squat on the
    /// intended slot.
    function test_TamperedTermsLandOnADifferentAddress() public {
        address expected = _predict(creator, merchant, ref1, 0, address(0), MAX_R);
        vm.startPrank(creator);
        address tampered = factory.createSlot(merchant, ref1, 100, feeRecipient, MAX_R);
        assertTrue(tampered != expected);
        address slot = factory.createSlot(merchant, ref1, 0, address(0), MAX_R);
        vm.stopPrank();
        assertEq(slot, expected, "original terms still deploy at the expected address");
    }

    function test_FrontRunCreateRequestCannotHijackTerms() public {
        address expected = factory.predictRequest(
            creator, merchant, ref1, 0, address(0), MAX_R, 25e6, "Invoice 7", 0
        );

        vm.prank(attacker);
        factory.createRequest(merchant, ref1, 1000, attacker, MAX_R, 999e6, "scam", 0);

        vm.prank(creator);
        address slot = factory.createRequest(merchant, ref1, 0, address(0), MAX_R, 25e6, "Invoice 7", 0);
        assertEq(slot, expected);
        SlotFactory.Request memory r = factory.requestOf(slot);
        assertEq(r.creator, creator);
        assertEq(r.amount, 25e6);
        assertEq(r.label, "Invoice 7");
        assertEq(Slot(payable(slot)).feeBps(), 0);
    }

    function test_IdenticalDuplicateRevertsReferenceAlreadyUsed() public {
        vm.startPrank(creator);
        factory.createSlot(merchant, ref1, 0, address(0), MAX_R);
        vm.expectRevert(SlotFactory.ReferenceAlreadyUsed.selector);
        factory.createSlot(merchant, ref1, 0, address(0), MAX_R);
        vm.stopPrank();
    }

    /// Identical duplicate through createRequest hits the same guard.
    function test_IdenticalDuplicateRequestReverts() public {
        vm.startPrank(creator);
        factory.createRequest(merchant, ref1, 0, address(0), MAX_R, 1, "x", 0);
        vm.expectRevert(SlotFactory.ReferenceAlreadyUsed.selector);
        factory.createRequest(merchant, ref1, 0, address(0), MAX_R, 1, "x", 0);
        vm.stopPrank();
    }

    function test_SlotCreatedEmitsCreator() public {
        address expected = _predict(creator, merchant, ref1, 0, address(0), MAX_R);
        vm.expectEmit(true, true, true, true, address(factory));
        emit SlotFactory.SlotCreated(expected, merchant, ref1, creator, 0, address(0));
        vm.prank(creator);
        factory.createSlot(merchant, ref1, 0, address(0), MAX_R);
    }

    function testFuzz_NoOtherCreatorReachesTheAddress(address other) public view {
        vm.assume(other != creator);
        assertTrue(
            _predict(other, merchant, ref1, 0, address(0), MAX_R)
                != _predict(creator, merchant, ref1, 0, address(0), MAX_R)
        );
    }
}
