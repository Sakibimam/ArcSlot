// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {SlotTestBase, MockUSDC} from "./Slot.t.sol";
import {SlotFactory}            from "../SlotFactory.sol";
import {Slot}                   from "../Slot.sol";

// v10 gas targets (vs ~471k createRequest in v9):
//   createRequest, 80-byte label, fresh creator  <= 231,500 (actual 224,784)
//   createRequest, repeat creator                <= 205,000 (actual 198,863)
//   createSlot                                    <= 160,700 (actual 156,051)
// Report actuals alongside — these constants are the ship gate, not estimates.
contract GasV10Test is SlotTestBase {
    address internal creator = makeAddr("creator");

    string internal constant LABEL80 =
        "12345678901234567890123456789012345678901234567890123456789012345678901234567890";

    function _gasOfCreateSlot(address who, bytes32 ref) internal returns (uint256 used) {
        vm.prank(who);
        uint256 g0 = gasleft();
        factory.createSlot(merchant, ref, 0, address(0), MAX_R);
        used = g0 - gasleft();
    }

    function _gasOfCreateRequest(address who, bytes32 ref, string memory label) internal returns (uint256 used) {
        vm.prank(who);
        uint256 g0 = gasleft();
        factory.createRequest(merchant, ref, 0, address(0), MAX_R, 1e6, label, 0);
        used = g0 - gasleft();
    }

    /// "Fresh creator" = the creator's own storage is cold, but the global
    /// registry already holds slots (the steady state of a live deployment).
    function _warmRegistry() internal {
        vm.prank(makeAddr("other"));
        factory.createSlot(makeAddr("other-merchant"), keccak256("warm"), 0, address(0), MAX_R);
    }

    function test_Gas_CreateRequest80ByteLabelFreshCreator() public {
        _warmRegistry();
        uint256 used = _gasOfCreateRequest(creator, ref1, LABEL80);
        emit log_named_uint("createRequest 80B label fresh creator", used);
        assertLe(used, 231_500, "createRequest above v10 target");
    }

    /// The absolute first deployment ever (every slot cold) is ~29k above the
    /// steady-state number — measured here for the report, not gated.
    function test_Gas_CreateRequestVeryFirstEver() public {
        uint256 used = _gasOfCreateRequest(creator, ref1, LABEL80);
        emit log_named_uint("createRequest 80B label first-ever", used);
    }

    function test_Gas_CreateSlotVeryFirstEver() public {
        uint256 used = _gasOfCreateSlot(creator, ref1);
        emit log_named_uint("createSlot first-ever", used);
    }

    function test_Gas_CreateRequest80ByteLabelRepeatCreator() public {
        _gasOfCreateRequest(creator, ref1, LABEL80); // warm the creator's slot list
        uint256 used = _gasOfCreateRequest(creator, ref2, LABEL80);
        emit log_named_uint("createRequest 80B label repeat creator", used);
        assertLe(used, 205_000, "repeat createRequest above v10 target");
    }

    function test_Gas_CreateSlotFreshCreator() public {
        _warmRegistry();
        uint256 used = _gasOfCreateSlot(creator, ref1);
        emit log_named_uint("createSlot fresh creator", used);
        assertLe(used, 160_700, "createSlot above v10 target");
    }

    function test_Gas_CreateSlotRepeatCreator() public {
        _gasOfCreateSlot(creator, ref1);
        uint256 used = _gasOfCreateSlot(creator, ref2);
        emit log_named_uint("createSlot repeat creator", used);
        assertLe(used, 156_600, "repeat createSlot above v10 target");
    }

    /// Reference points for the before/after table (not gated — v9 numbers
    /// were measured on the identical harness).
    function test_Gas_SweepMerchantAndCollector() public {
        address s1 = _slotFunded(0, 1_000_000);
        address s2 = factory.createSlot(merchant, ref2, 0, address(0), MAX_R);
        _fund(s2, 1_000_000);
        vm.fee(20 gwei);
        vm.txGasPrice(21 gwei);
        uint256 g0 = gasleft();
        vm.prank(merchant);
        Slot(payable(s1)).sweep();
        emit log_named_uint("sweep by merchant", g0 - gasleft());
        g0 = gasleft();
        vm.prank(makeAddr("collector"));
        Slot(payable(s2)).sweep();
        emit log_named_uint("sweep by collector", g0 - gasleft());
    }
}
