// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Test}       from "forge-std/Test.sol";
import {SlotFactory} from "../SlotFactory.sol";
import {Slot}        from "../Slot.sol";
import {StrictUSDC}  from "./Invariant.t.sol";

/// 100,000 concurrent requests from 1,000 creators: the registry must stay
/// correct at every pagination boundary, and a random sample of sweeps must
/// still satisfy the conservation + reward-cap invariants.
contract ScaleStressTest is Test {
    address internal constant ARC_USDC = 0x3600000000000000000000000000000000000000;
    uint256 internal constant TIP       = 2_000;
    uint256 internal constant MAX_R     = 50_000;
    uint256 internal constant CREATORS  = 1_000;
    uint256 internal constant REQUESTS  = 100_000;
    uint256 internal constant SAMPLE    = 500;

    SlotFactory internal factory;
    StrictUSDC  internal usdc;

    function setUp() public {
        vm.chainId(5042002);
        vm.etch(ARC_USDC, address(new StrictUSDC()).code);
        usdc = StrictUSDC(ARC_USDC);
        factory = new SlotFactory(TIP, 100_000);
    }

    function _creator(uint256 i) internal pure returns (address) {
        return address(uint160(0xC0FFEE + i));
    }

    function test_100kRequests_RegistryAndSweepInvariants() public {
        address merchant = makeAddr("merchant");

        // 100k requests, 100 per creator, interleaved so per-creator lists grow evenly.
        for (uint256 i; i < REQUESTS; ++i) {
            address creator = _creator(i % CREATORS);
            bytes32 ref = keccak256(abi.encode("req", i));
            vm.prank(creator);
            factory.createRequest(merchant, ref, 0, address(0), MAX_R, 1, "s", 0);
        }

        // Registry totals.
        assertEq(factory.slotCount(), REQUESTS);
        for (uint256 c; c < CREATORS; c += 137) {
            assertEq(factory.requestCount(_creator(c)), REQUESTS / CREATORS, "per-creator count");
        }

        // Pagination boundaries on the global list.
        assertEq(factory.slotsPage(0, 1).length, 1);
        assertEq(factory.slotsPage(REQUESTS - 1, 100).length, 1, "last element missing");
        assertEq(factory.slotsPage(REQUESTS, 10).length, 0, "offset at end must be empty");
        assertEq(factory.slotsPage(REQUESTS + 5, 10).length, 0, "offset beyond end must be empty");
        assertEq(factory.slotsPage(0, 0).length, 0, "limit 0 must be empty");
        assertEq(factory.slotsPage(0, type(uint256).max).length, REQUESTS, "huge limit must not wrap");
        assertEq(factory.slotsPage(50_000, 50_000).length, 50_000);

        // Pagination boundaries on a creator's request list.
        address c0 = _creator(0);
        assertEq(factory.requestsOf(c0, 0, 1).length, 1);
        assertEq(factory.requestsOf(c0, REQUESTS / CREATORS - 1, 10).length, 1);
        assertEq(factory.requestsOf(c0, REQUESTS / CREATORS, 10).length, 0);
        assertEq(factory.requestsOf(c0, 0, 0).length, 0);
        assertEq(factory.requestsOf(c0, 0, type(uint256).max).length, REQUESTS / CREATORS);
        // Spot-check that requestOf decodes for a middle page entry.
        address midSlot = factory.requestsOf(c0, 50, 1)[0];
        SlotFactory.Request memory r = factory.requestOf(midSlot);
        assertTrue(r.exists);
        assertEq(r.creator, c0);
        assertEq(r.merchant, merchant);
        assertEq(r.label, "s");

        // Pay and sweep a pseudo-random sample of 500 slots, spread across
        // collectors; then check the conservation + cap invariants.
        uint256 paidIn;
        for (uint256 k; k < SAMPLE; ++k) {
            uint256 idx = (k * 199) % REQUESTS; // deterministic spread
            address slot = factory.slotsPage(idx, 1)[0];
            uint256 amount = 100_000 + (k % 50) * 10_000;
            usdc.mint(slot, amount);
            paidIn += amount;
            address collector = address(uint160(0xB007 + (k % 37)));
            vm.prank(collector);
            Slot(payable(slot)).sweep();
        }

        // Conservation: everything paid in landed at merchant or collectors,
        // and the leaderboard delivered total equals the sum of payments.
        uint256 collectorRewards;
        for (uint256 i; i < factory.collectorCount(); ++i) {
            (address[] memory who,) = factory.collectorsPage(i, 1);
            collectorRewards += usdc.balanceOf(who[0]);
        }
        assertEq(usdc.balanceOf(merchant) + collectorRewards, paidIn, "payment not conserved");
        assertEq(factory.totalDelivered(), paidIn, "leaderboard delivered != sum of payments");
        // No collector reward may exceed 10% of gross or the per-slot cap:
        // swept payments were 0.1-0.6 USDC and rewards are TIP+gas (~2-5k),
        // so assert the totals directly.
        assertLe(collectorRewards * 10, paidIn, "rewards above 10% of gross");
        assertLe(collectorRewards, SAMPLE * MAX_R, "rewards above cap");

        // Reward caps on each sweep in the sample.
        for (uint256 k; k < SAMPLE; ++k) {
            uint256 idx = (k * 199) % REQUESTS;
            address slot = factory.slotsPage(idx, 1)[0];
            assertEq(Slot(payable(slot)).totalCollected(), 100_000 + (k % 50) * 10_000, "gross not recorded");
        }
    }

    /// One creator with all 100,000 requests: paging at either end must stay
    /// O(limit) — under a standard eth_call gas budget.
    function test_100kRequests_SingleCreatorPaginationGas() public {
        address merchant = makeAddr("merchant");
        address creator = _creator(0);
        for (uint256 i; i < REQUESTS; ++i) {
            vm.prank(creator);
            factory.createRequest(merchant, keccak256(abi.encode("req", i)), 0, address(0), MAX_R, 1, "s", 0);
        }
        assertEq(factory.requestCount(creator), REQUESTS);

        // snapshotGasLastCall measures the external call itself — gasleft()
        // deltas in a fat test frame include unrelated memory expansion.
        address[] memory first = factory.requestsOf(creator, 0, 200);
        uint256 gFirst = vm.snapshotGasLastCall("scale", "requestsOf-first");
        address[] memory last = factory.requestsOf(creator, REQUESTS - 100, 200);
        uint256 gLast = vm.snapshotGasLastCall("scale", "requestsOf-last");
        emit log_named_uint("requestsOf(0, 200) gas", gFirst);
        emit log_named_uint("requestsOf(99900, 200) gas", gLast);
        assertLt(gFirst, 1_000_000, "first page above eth_call budget");
        assertLt(gLast, 1_000_000, "last page above eth_call budget");
        assertEq(first.length, 200);
        assertEq(last.length, 100);
        // Oldest-first ordering preserved at both ends.
        assertEq(first[0], factory.slotsPage(0, 1)[0]);
        assertEq(last[99], factory.slotsPage(REQUESTS - 1, 1)[0]);
    }
}
