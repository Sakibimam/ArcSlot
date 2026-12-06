// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {SlotTestBase, MockUSDC} from "./Slot.t.sol";
import {SlotFactory}            from "../SlotFactory.sol";
import {Slot}                   from "../Slot.sol";

// v10: the implementation carries no terms at all — there is no initialize()
// to lock. Instead every state-changing entry point on the bare implementation
// reverts NotAClone, and clone terms live in immutable args that nothing can
// rewrite.

// ─── Implementation is inert ─────────────────────────────────────────────────

contract ImplLockedTest is SlotTestBase {
    // Test 1: the bare implementation (not a clone) refuses every entry point
    // that could move funds or write state.
    function test_ImplRejectsAllStateChangingCalls() public {
        Slot impl = Slot(payable(factory.implementation()));

        vm.expectRevert(Slot.NotAClone.selector);
        impl.sweep();
        vm.expectRevert(Slot.NotAClone.selector);
        impl.sweepFor(stranger);
        vm.expectRevert(Slot.NotAClone.selector);
        impl.releaseHeldFees();
        vm.expectRevert(Slot.NotAClone.selector);
        impl.rescueToken(address(usdc));

        // ... including a plain native-USDC send.
        vm.deal(stranger, 1 ether);
        vm.prank(stranger);
        (bool ok,) = payable(address(impl)).call{value: 1 ether}("");
        assertFalse(ok, "impl accepted a native send");
    }

    // Test 1b: funding the implementation directly strands nothing — its sweep
    // always reverts, and no clone reads its storage.
    function test_ImplCannotBeDrainedOrImpersonated() public {
        address impl = factory.implementation();
        usdc.mint(impl, 1e6);
        vm.prank(stranger);
        vm.expectRevert(Slot.NotAClone.selector);
        Slot(payable(impl)).sweepFor(stranger);
        assertEq(usdc.balanceOf(impl), 1e6, "impl funds must be immovable");
    }

    // Test 2: clones created through the factory are completely unaffected —
    // they still read their terms, accept a payment, and sweep it to the merchant.
    function test_ClonesAreUnaffected() public {
        // Deploy and fund a clone through the factory.
        address slot = factory.createSlot(merchant, ref1, 0, address(0), MAX_R);
        usdc.mint(slot, 1e6); // 1 USDC

        // Slot must carry the right terms.
        assertEq(Slot(payable(slot)).merchant(), merchant);

        // sweep() must pay the merchant and leave nothing in the slot.
        uint256 before = usdc.balanceOf(merchant);
        vm.prank(merchant);
        Slot(payable(slot)).sweep();
        assertGt(usdc.balanceOf(merchant), before, "merchant not paid");
        assertEq(usdc.balanceOf(slot), 0, "slot not empty after sweep");
    }

    // Test 3: the v8 removal of resolveQuarantine is still in place — a low-level
    // call with that selector on a deployed clone must fail.  This guards against
    // accidentally re-adding the function in a future patch.
    function test_ResolveQuarantineDoesNotExistOnClone() public {
        address slot = factory.createSlot(merchant, ref1, 0, address(0), MAX_R);

        // Build the call: resolveQuarantine(address,address,uint16)
        address fresh = makeAddr("fresh");
        bytes memory data = abi.encodeWithSignature(
            "resolveQuarantine(address,address,uint16)",
            fresh,
            address(0),
            uint16(0)
        );
        vm.prank(merchant);
        (bool ok,) = slot.call(data);
        assertFalse(ok, "resolveQuarantine must not exist on a Slot clone");
    }
}
