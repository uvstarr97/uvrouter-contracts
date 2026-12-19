// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {UvRouter14} from "../../src/v14/UvRouter14.sol";
import {UvExecutor14} from "../../src/v14/UvExecutor14.sol";
import {Local14} from "./utils/Local14.sol";
import {Route14} from "./utils/Route14.sol";

/// Pause, the 48 h timelock on the fee recipient and on ownership, two-step transfer, renounce.
contract Owner14Test is Local14 {
    uint8 constant RECIPIENT = 0;
    uint8 constant OWNERSHIP = 1;
    address bob = makeAddr("bob");

    function setUp() public {
        setUpWorld();
    }

    function _p() internal view returns (UvRouter14.SwapParams memory) {
        return params(address(usd), 1, Route14.one(Route14.v3(address(v3WethUsd), address(weth), address(usd), 10_000, address(router))));
    }

    function queue(uint8 kind, address a) internal returns (bytes32 id) {
        vm.prank(owner);
        id = router.queueChange(kind, a);
    }

    function exec_(uint8 kind, address a) internal {
        vm.prank(owner);
        router.executeChange(kind, a);
    }

    function test_pause_blocksEveryEntry_onlyOwner() public {
        vm.prank(bob);
        vm.expectRevert(UvRouter14.NotOwner.selector);
        router.setPaused(true);
        vm.expectEmit(address(router));
        emit UvRouter14.PausedSet(true);
        vm.prank(owner);
        router.setPaused(true);
        UvRouter14.SwapParams memory p = _p();
        vm.expectRevert(UvRouter14.Paused.selector);
        swapAs(user, address(weth), 1e18, p);
        vm.prank(user);
        vm.expectRevert(UvRouter14.Paused.selector);
        router.swapNative{value: 1 ether}(p, block.timestamp);
        vm.expectRevert(UvRouter14.Paused.selector);
        router.swapWithPermit2(permitFor(address(weth), 1e18, 1), user, p, "");
        vm.prank(owner);
        router.setPaused(false);
        swapAs(user, address(weth), 1e18, p);
    }

    function test_feeRecipient_timelocked() public {
        address next = makeAddr("next");
        bytes32 id = router.changeId(RECIPIENT, next);
        vm.expectEmit(address(router));
        emit UvRouter14.ChangeQueued(id, RECIPIENT, next, block.timestamp + 48 hours);
        queue(RECIPIENT, next);
        skip(48 hours - 1);
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(UvRouter14.NotReady.selector, id));
        router.executeChange(RECIPIENT, next);
        skip(1);
        exec_(RECIPIENT, next);
        assertEq(router.feeRecipient(), next);
        swapAs(user, address(weth), 1e18, _p());
        assertEq(usd.balanceOf(next), feeOf(3000e6));
        assertEq(usd.balanceOf(feeTo), 0);
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(UvRouter14.NotReady.selector, id));
        router.executeChange(RECIPIENT, next);
    }

    function test_change_expiresAfterGrace_and_cancel() public {
        address next = makeAddr("next");
        bytes32 id = queue(RECIPIENT, next);
        skip(48 hours + 14 days + 1);
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(UvRouter14.NotReady.selector, id));
        router.executeChange(RECIPIENT, next);
        vm.prank(bob);
        vm.expectRevert(UvRouter14.NotOwner.selector);
        router.cancelChange(id);
        vm.prank(owner);
        router.cancelChange(id);
        vm.prank(owner);
        vm.expectRevert(UvRouter14.BadChange.selector);
        router.cancelChange(id);
        queue(RECIPIENT, next);
    }

    function test_badChanges_rejected() public {
        vm.startPrank(owner);
        vm.expectRevert(UvRouter14.BadChange.selector);
        router.queueChange(RECIPIENT, address(0));
        vm.expectRevert(UvRouter14.BadChange.selector);
        router.queueChange(RECIPIENT, address(router));
        vm.expectRevert(UvRouter14.BadChange.selector);
        router.queueChange(RECIPIENT, address(exec));
        vm.expectRevert(UvRouter14.BadChange.selector);
        router.queueChange(OWNERSHIP, address(0));
        vm.expectRevert(UvRouter14.BadChange.selector);
        router.queueChange(2, bob);
        router.queueChange(RECIPIENT, bob);
        vm.expectRevert(UvRouter14.BadChange.selector);
        router.queueChange(RECIPIENT, bob);
        vm.stopPrank();
    }

    function test_unauthorised_reverts() public {
        address[2] memory who = [bob, user];
        for (uint256 i; i < who.length; ++i) {
            vm.startPrank(who[i]);
            vm.expectRevert(UvRouter14.NotOwner.selector);
            router.setPaused(true);
            vm.expectRevert(UvRouter14.NotOwner.selector);
            router.queueChange(RECIPIENT, bob);
            vm.expectRevert(UvRouter14.NotOwner.selector);
            router.executeChange(RECIPIENT, bob);
            vm.expectRevert(UvRouter14.NotOwner.selector);
            router.cancelChange(bytes32(0));
            vm.expectRevert(UvRouter14.NotOwner.selector);
            router.renounceOwnership();
            vm.expectRevert(UvRouter14.NotOwner.selector);
            router.acceptOwnership();
            vm.expectRevert(UvRouter14.NotOwner.selector);
            router.clearPendingOwner();
            vm.stopPrank();
        }
    }

    function test_transferOwnership_twoStep_timelocked() public {
        address next = makeAddr("nextOwner");
        queue(OWNERSHIP, next);
        vm.prank(next);
        vm.expectRevert(UvRouter14.NotOwner.selector);
        router.acceptOwnership();
        skip(48 hours);
        exec_(OWNERSHIP, next);
        assertEq(router.owner(), owner);
        assertEq(router.pendingOwner(), next);
        vm.prank(bob);
        vm.expectRevert(UvRouter14.NotOwner.selector);
        router.acceptOwnership();
        vm.prank(next);
        router.acceptOwnership();
        assertEq(router.owner(), next);
        assertEq(router.pendingOwner(), address(0));
        vm.prank(owner);
        vm.expectRevert(UvRouter14.NotOwner.selector);
        router.setPaused(true);
    }

    function test_clearPendingOwner() public {
        address next = makeAddr("nextOwner");
        vm.prank(owner);
        vm.expectRevert(UvRouter14.BadChange.selector);
        router.clearPendingOwner();
        queue(OWNERSHIP, next);
        skip(48 hours);
        exec_(OWNERSHIP, next);
        vm.prank(owner);
        router.clearPendingOwner();
        vm.prank(next);
        vm.expectRevert(UvRouter14.NotOwner.selector);
        router.acceptOwnership();
    }

    function test_renounce_irreversible() public {
        vm.prank(owner);
        router.setPaused(true);
        vm.prank(owner);
        vm.expectRevert(UvRouter14.Paused.selector);
        router.renounceOwnership();
        vm.prank(owner);
        router.setPaused(false);
        queue(RECIPIENT, bob);
        vm.prank(owner);
        router.renounceOwnership();
        assertEq(router.owner(), address(0));
        skip(48 hours);
        vm.prank(owner);
        vm.expectRevert(UvRouter14.NotOwner.selector);
        router.executeChange(RECIPIENT, bob);
        swapAs(user, address(weth), 1e18, _p());
        assertEq(usd.balanceOf(feeTo), feeOf(3000e6));
    }

    /// The fee is never skipped: a token that refuses the fee transfer fails the swap.
    function test_refusedFeeTransfer_reverts() public {
        vm.mockCallRevert(address(usd), abi.encodeWithSelector(usd.transfer.selector, feeTo), "blacklisted");
        UvRouter14.SwapParams memory p = _p();
        vm.expectRevert(abi.encodeWithSelector(UvRouter14.TransferFailed.selector, address(usd)));
        swapAs(user, address(weth), 1e18, p);
    }

    /// No gas limit turns a swap into a fee-free one.
    function test_gasStarvation_neverSkipsFee() public {
        UvRouter14.SwapParams memory p = _p();
        bytes memory data = abi.encodeCall(UvRouter14.swapWithAllowance, (address(weth), 1e18, p, block.timestamp + 60));
        uint256 succeeded;
        for (uint256 g = 60_000; g < 300_000; g += 2_000) {
            uint256 snap = vm.snapshotState();
            vm.prank(user);
            (bool ok,) = address(router).call{gas: g}(data);
            if (ok) {
                succeeded++;
                assertEq(usd.balanceOf(feeTo), feeOf(3000e6));
            }
            vm.revertToState(snap);
        }
        assertGt(succeeded, 0);
    }
}
