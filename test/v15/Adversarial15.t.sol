// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {ISignatureTransfer} from "permit2/src/interfaces/ISignatureTransfer.sol";
import {UvRouter15} from "../../src/v15/UvRouter15.sol";
import {UvExecutor15} from "../../src/v15/UvExecutor15.sol";
import {HookToken, MiniV2Pair} from "../utils/Mocks.sol";
import {MiniPoolManager} from "../utils/MiniSingleton.sol";
import {Local15} from "./utils/Local15.sol";
import {Route15, IV4} from "./utils/Route15.sol";
import {CbPool, Thief, Caller, StickyApproveToken, NativeRecipient, PullVenue} from "./utils/Mocks15.sol";

interface IAllowanceTransfer {
    function transferFrom(address from, address to, uint160 amount, address token) external;
    function approve(address token, address spender, uint160 amount, uint48 expiration) external;
}

/// One test per incident class: approval drain, malicious target or token, reentrancy, callback
/// spoofing, leftover approvals, fee bypass, native coin edge cases.
contract Adversarial15Test is Local15 {
    address attacker = makeAddr("attacker");
    address victim = makeAddr("victim");
    Thief thief;
    Caller caller;

    function setUp() public {
        setUpWorld();
        thief = new Thief();
        caller = new Caller();
        deal(address(usd), victim, 1_000_000e6);
        deal(address(weth), victim, 100e18);
        vm.startPrank(victim);
        usd.approve(address(router), type(uint256).max);
        usd.approve(permit2, type(uint256).max);
        // An approval to the executor itself.
        usd.approve(address(exec), type(uint256).max);
        weth.approve(address(exec), type(uint256).max);
        IAllowanceTransfer(permit2).approve(address(usd), address(exec), type(uint160).max, type(uint48).max);
        IAllowanceTransfer(permit2).approve(address(usd), address(router), type(uint160).max, type(uint48).max);
        vm.stopPrank();
        deal(address(weth), attacker, 10e18);
        vm.prank(attacker);
        weth.approve(address(router), type(uint256).max);
    }

    function _attack(UvExecutor15.Step memory s, bytes memory err) internal {
        UvExecutor15.Step[] memory st =
            Route15.two(s, Route15.v3(address(v3WethUsd), address(weth), address(usd), 10_000, address(router)));
        UvRouter15.SwapParams memory p =
            UvRouter15.SwapParams(address(usd), 1, attacker, false, FEE, address(exec), abi.encode(st), bytes32(0));
        vm.prank(attacker);
        if (err.length != 0) vm.expectRevert(err);
        else vm.expectRevert();
        router.swapWithAllowance(address(weth), 1e18, p, block.timestamp);
    }

    function _noLoss() internal view {
        assertEq(usd.balanceOf(victim), 1_000_000e6);
        assertEq(weth.balanceOf(victim), 100e18);
    }

    function test_drain_transferFrom_victim_refused_everywhere() public {
        bytes memory tf = abi.encodeWithSelector(0x23b872dd, victim, attacker, 1_000e6);
        bytes4 sel = bytes4(0x23b872dd);
        // Straight at the token, under every pay kind that makes a call.
        for (uint8 pay; pay < 5; ++pay) {
            UvExecutor15.Step memory s = Route15.call(address(usd), address(weth), address(usd), 1, false, pay, 0, tf);
            _attack(s, abi.encodeWithSelector(UvExecutor15.BadSelector.selector, sel));
        }
        // Through Permit2's allowance transfer and through the router.
        UvExecutor15.Step memory p2 = Route15.call(
            permit2,
            address(0),
            address(0),
            0,
            false,
            0,
            0,
            abi.encodeCall(IAllowanceTransfer.transferFrom, (victim, attacker, 1e6, address(usd)))
        );
        _attack(p2, abi.encodeWithSelector(UvExecutor15.BadTarget.selector, permit2));
        UvRouter15.SwapParams memory inner = params(address(weth), 1, new UvExecutor15.Step[](0));
        UvExecutor15.Step memory r = Route15.call(
            address(router),
            address(0),
            address(0),
            0,
            false,
            0,
            0,
            abi.encodeCall(UvRouter15.swapWithAllowance, (address(usd), 1e6, inner, 0))
        );
        _attack(r, abi.encodeWithSelector(UvExecutor15.BadTarget.selector, address(router)));
        UvExecutor15.Step memory self = Route15.call(address(exec), address(0), address(0), 0, false, 0, 0, tf);
        _attack(self, abi.encodeWithSelector(UvExecutor15.BadTarget.selector, address(exec)));
        UvExecutor15.Step memory st = Route15.call(ERC1820, address(0), address(0), 0, false, 0, 0, "");
        _attack(st, abi.encodeWithSelector(UvExecutor15.BadTarget.selector, ERC1820));
        // Inside a lock: the swap call is checked the same way.
        bytes memory lock = abi.encode(UvExecutor15.Lock(address(weth), address(usd), attacker, address(usd), 4, tf));
        UvExecutor15.Step memory l =
            Route15.call(address(pm), address(weth), address(usd), 10, false, 4, 0, abi.encodeCall(IV4.unlock, (lock)));
        _attack(l, abi.encodeWithSelector(UvExecutor15.BadSelector.selector, sel));
        lock = abi.encode(
            UvExecutor15.Lock(
                address(weth),
                address(usd),
                attacker,
                permit2,
                4,
                abi.encodeCall(IAllowanceTransfer.transferFrom, (victim, attacker, 1e6, address(usd)))
            )
        );
        l = Route15.call(address(pm), address(weth), address(usd), 10, false, 4, 0, abi.encodeCall(IV4.unlock, (lock)));
        _attack(l, abi.encodeWithSelector(UvExecutor15.BadTarget.selector, permit2));
        // A contract of the attacker's calling transferFrom has no allowance of its own.
        UvExecutor15.Step memory t = Route15.call(
            address(thief),
            address(0),
            address(0),
            0,
            false,
            0,
            0,
            abi.encodeCall(Thief.steal, (address(usd), victim, attacker, 1e6))
        );
        _attack(t, "");
        _noLoss();
    }

    function test_drain_every_grant_selector_refused() public {
        bytes[24] memory calls = [
            abi.encodeWithSelector(0x095ea7b3, attacker, type(uint256).max),
            abi.encodeWithSelector(0x3177029f, attacker, type(uint256).max),
            abi.encodeWithSelector(0xcae9ca51, attacker, type(uint256).max, ""),
            abi.encodeWithSelector(0x39509351, attacker, type(uint256).max),
            abi.encodeWithSelector(0xd505accf, victim, attacker, 1, 1, uint8(27), bytes32(0), bytes32(0)),
            abi.encodeWithSelector(0x8fcbaf0c, victim, attacker, 1, 1, true, uint8(27), bytes32(0), bytes32(0)),
            abi.encodeWithSelector(0xa22cb465, attacker, true),
            abi.encodeWithSelector(0x42842e0e, victim, attacker, 1),
            abi.encodeWithSelector(0xb88d4fde, victim, attacker, 1, ""),
            abi.encodeWithSelector(0xf242432a, victim, attacker, 1, 1, ""),
            abi.encodeWithSelector(0x2eb2c2d6, victim, attacker, new uint256[](0), new uint256[](0), ""),
            abi.encodeWithSelector(0x959b8c3f, attacker),
            abi.encodeWithSelector(0x62ad1b83, victim, attacker, 1, "", ""),
            abi.encodeWithSelector(0xd73dd623, attacker, type(uint256).max),
            abi.encodeWithSelector(0x9fd5a6cf, address(exec), attacker, type(uint256).max, 1, ""),
            abi.encodeWithSelector(0x87517c45, address(usd), attacker, type(uint160).max, type(uint48).max),
            abi.encodeWithSelector(0x426a8493, attacker, 1, type(uint256).max),
            abi.encodeWithSelector(0x558a7297, attacker, true),
            abi.encodeWithSelector(0xac9650d8, new bytes[](0)),
            abi.encodeWithSelector(0x5ae401dc, 1, new bytes[](0)),
            abi.encodeWithSelector(0x1f0464d1, bytes32(0), new bytes[](0)),
            abi.encodeWithSelector(0xd2423b51, new bytes[](0), true),
            abi.encodeWithSelector(0x5df8122f, address(exec), attacker),
            abi.encodeWithSelector(0x29965a1d, address(exec), bytes32(0), attacker)
        ];
        for (uint256 i; i < calls.length; ++i) {
            UvExecutor15.Step memory s = Route15.call(address(usd), address(0), address(0), 0, false, 0, 0, calls[i]);
            _attack(s, abi.encodeWithSelector(UvExecutor15.BadSelector.selector, bytes4(calls[i])));
        }
    }

    /// The patch writes the amount into a word of the data, never over the selector.
    function test_patch_cannot_forge_a_selector() public {
        UvExecutor15.Step memory s = Route15.call(
            address(usd),
            address(weth),
            address(usd),
            0x23b872dd,
            false,
            0,
            3,
            abi.encodeWithSelector(0x70a08231, victim)
        );
        _attack(s, abi.encodeWithSelector(UvExecutor15.BadStep.selector, 0));
    }

    /// A victim's Permit2 signature cannot be reused with other steps or by another submitter's params.
    function test_permit2_signature_bound_to_steps() public {
        UvRouter15.SwapParams memory p = UvRouter15.SwapParams(
            address(weth),
            1,
            victim,
            false,
            FEE,
            address(exec),
            abi.encode(
                Route15.one(Route15.v3(address(v3WethUsd), address(usd), address(weth), 10_000, address(router)))
            ),
            bytes32(0)
        );
        uint256 key = 0xB0B;
        address signer = vm.addr(key);
        deal(address(usd), signer, 3000e6);
        vm.prank(signer);
        usd.approve(permit2, type(uint256).max);
        ISignatureTransfer.PermitTransferFrom memory permit = permitFor(address(usd), 3000e6, 1);
        bytes memory sig = sign(key, permit, p);
        UvRouter15.SwapParams memory q = UvRouter15.SwapParams(
            address(weth),
            1,
            attacker,
            false,
            FEE,
            address(exec),
            abi.encode(Route15.one(Route15.v3(address(v3WethUsd), address(usd), address(weth), 10_000, attacker))),
            bytes32(0)
        );
        vm.prank(attacker);
        vm.expectRevert();
        router.swapWithPermit2(permit, signer, q, sig);
        q.recipient = victim;
        vm.prank(attacker);
        vm.expectRevert();
        router.swapWithPermit2(permit, signer, q, sig);
        assertEq(usd.balanceOf(signer), 3000e6);
    }

    function test_approve_reset_checked() public {
        StickyApproveToken st = new StickyApproveToken();
        PullVenue v = new PullVenue();
        deal(address(usd), address(v), 1e30);
        st.mint(user, 100e18);
        vm.prank(user);
        st.approve(address(router), type(uint256).max);
        // A venue that pulls part leaves an allowance the token will not clear: refused.
        UvExecutor15.Step memory s = Route15.call(
            address(v),
            address(st),
            address(usd),
            10_000,
            true,
            2,
            68,
            abi.encodeCall(PullVenue.sell, (address(st), address(usd), 0, address(router)))
        );
        v.setPull(0, true);
        UvRouter15.SwapParams memory p = params(address(usd), 1, Route15.one(s));
        vm.expectRevert(abi.encodeWithSelector(UvExecutor15.AllowanceLeft.selector, 0));
        swapAs(user, address(st), 10, p);
    }

    function test_target_keeps_input_reverts_whole_swap() public {
        uint256 ub = weth.balanceOf(user);
        // A "pool" that never calls back.
        UvExecutor15.Step memory s = Route15.v3(address(thief), address(weth), address(usd), 10_000, address(router));
        UvRouter15.SwapParams memory p = params(address(usd), 1, Route15.one(s));
        vm.expectRevert(abi.encodeWithSelector(UvExecutor15.CallbackUnused.selector, 0));
        swapAs(user, address(weth), 1e18, p);
        // A target paid by transfer that keeps it.
        s = Route15.call(address(thief), address(weth), address(usd), 10_000, true, 1, 0, "");
        p = params(address(usd), 1, Route15.one(s));
        vm.expectRevert(UvRouter15.NoOutput.selector);
        swapAs(user, address(weth), 1e18, p);
        // Paid around the router: minOut fails.
        s = Route15.v3(address(v3WethUsd), address(weth), address(usd), 10_000, attacker);
        UvExecutor15.Step memory dust =
            Route15.v3(address(v3WethUsd), address(weth), address(usd), 10_000, address(router));
        s.amount = 9_999;
        p = params(address(usd), 2900e6, Route15.two(s, dust));
        vm.expectRevert();
        swapAs(user, address(weth), 1e18, p);
        assertEq(weth.balanceOf(user), ub);
        assertClean();
    }

    function test_reentrant_token_hits_locks() public {
        HookToken h = new HookToken();
        address pair = v2f.createPair(address(h), address(usd));
        h.mint(pair, 1_000_000e18);
        deal(address(usd), pair, 1_000_000e6);
        MiniV2Pair(pair).sync();
        h.mint(user, 100e18);
        vm.prank(user);
        h.approve(address(router), type(uint256).max);
        UvExecutor15.Step[] memory s =
            Route15.one(Route15.v2(pair, address(h), address(usd), 10_000, V2_FEE_PPM, address(router)));
        UvRouter15.SwapParams memory p = params(address(usd), 1, s);

        bytes[4] memory hooks = [
            abi.encodeCall(UvRouter15.swapWithAllowance, (address(h), 1, p, block.timestamp)),
            abi.encodeCall(UvExecutor15.run, (address(h), address(usd), abi.encode(s))),
            abi.encodeWithSignature("uniswapV3SwapCallback(int256,int256,bytes)", int256(1e18), int256(0), ""),
            abi.encodeCall(UvExecutor15.unlockCallback, (""))
        ];
        address[4] memory at = [address(router), address(exec), address(exec), address(exec)];
        bytes4[4] memory want = [
            UvRouter15.Reentrancy.selector,
            UvExecutor15.NotRouter.selector,
            UvExecutor15.UnauthorizedCallback.selector,
            UvExecutor15.UnauthorizedCallback.selector
        ];
        for (uint256 i; i < 4; ++i) {
            h.setHook(at[i], hooks[i], address(0));
            swapAs(user, address(h), 1e18, p);
            assertFalse(h.hookResult());
            assertEq(bytes4(h.hookReturn()), want[i]);
        }
        assertClean();
    }

    function test_reentrant_pool_hits_locks() public {
        UvRouter15.SwapParams memory p = params(
            address(usd),
            1,
            Route15.one(Route15.v3(address(v3WethUsd), address(weth), address(usd), 10_000, address(router)))
        );
        v3WethUsd.setMode(6);
        v3WethUsd.setOther(
            address(router), abi.encodeCall(UvRouter15.swapWithAllowance, (address(weth), 1, p, block.timestamp))
        );
        vm.expectRevert(UvRouter15.Reentrancy.selector);
        swapAs(user, address(weth), 1e18, p);
        v3WethUsd.setOther(address(exec), abi.encodeCall(UvExecutor15.run, (address(weth), address(usd), p.route)));
        vm.expectRevert(UvExecutor15.NotRouter.selector);
        swapAs(user, address(weth), 1e18, p);
        v3WethUsd.setOther(address(router), abi.encodeCall(UvRouter15.setPaused, (true)));
        vm.expectRevert(UvRouter15.NotOwner.selector);
        swapAs(user, address(weth), 1e18, p);
    }

    function test_callbacks_refused_when_not_armed() public {
        bytes[6] memory cbs = [
            abi.encodeWithSignature("uniswapV3SwapCallback(int256,int256,bytes)", int256(1e18), int256(0), ""),
            abi.encodeWithSignature("pancakeV3SwapCallback(int256,int256,bytes)", int256(1e18), int256(0), ""),
            abi.encodeWithSignature("algebraSwapCallback(int256,int256,bytes)", int256(1e18), int256(0), ""),
            abi.encodeWithSignature("solidlyV3SwapCallback(int256,int256,bytes)", int256(1e18), int256(0), ""),
            abi.encodeCall(UvExecutor15.unlockCallback, ("")),
            abi.encodeCall(UvExecutor15.lockAcquired, (""))
        ];
        deal(address(weth), address(exec), 1e18);
        for (uint256 i; i < cbs.length; ++i) {
            vm.prank(attacker);
            (bool ok, bytes memory ret) = address(exec).call(cbs[i]);
            assertFalse(ok);
            assertEq(bytes4(ret), UvExecutor15.UnauthorizedCallback.selector);
            vm.prank(address(0));
            (ok,) = address(exec).call(cbs[i]);
            assertFalse(ok);
        }
    }

    /// While pool A's step is armed, another contract calling back is refused.
    function test_callback_from_another_pool_during_a_swap() public {
        UvRouter15.SwapParams memory p = params(
            address(usd),
            1,
            Route15.one(Route15.v3(address(v3WethUsd), address(weth), address(usd), 10_000, address(router)))
        );
        v3WethUsd.setMode(6);
        v3WethUsd.setOther(
            address(caller),
            abi.encodeCall(
                Caller.go,
                (
                    address(exec),
                    abi.encodeWithSignature("algebraSwapCallback(int256,int256,bytes)", int256(1e18), int256(0), "")
                )
            )
        );
        vm.expectRevert(UvExecutor15.UnauthorizedCallback.selector);
        swapAs(user, address(weth), 1e18, p);
        // The armed pool asking twice, or more than the step's amount, or under the wrong callback kind.
        v3WethUsd.setMode(2);
        vm.expectRevert(UvExecutor15.UnauthorizedCallback.selector);
        swapAs(user, address(weth), 1e18, p);
        v3WethUsd.setMode(1);
        vm.expectRevert(UvExecutor15.BadCallbackAmount.selector);
        swapAs(user, address(weth), 1e18, p);
        v3WethUsd.setMode(6);
        v3WethUsd.setOther(address(exec), abi.encodeCall(UvExecutor15.unlockCallback, ("")));
        vm.expectRevert(UvExecutor15.UnauthorizedCallback.selector);
        swapAs(user, address(weth), 1e18, p);
        // Both deltas positive: paid at most the armed amount, once.
        v3WethUsd.setMode(5);
        uint256 got = swapAs(user, address(weth), 1e18, p);
        assertEq(got, 3000e6 - feeOf(3000e6));
        assertClean();
    }

    /// A lock callback must carry exactly the armed bytes, from the armed caller.
    function test_lock_callback_spoofing() public {
        (IV4.PoolKey memory k,,) = Route15.v4Key(address(weth), address(usd), 500, 10, address(0), false, address(weth));
        UvExecutor15.Step memory s = Route15.v4(address(pm), k, address(weth), address(usd), 10_000, address(router));
        // A fake manager that calls back with other bytes (paying the attacker).
        FakeManager fake = new FakeManager();
        bytes memory forged = abi.encode(
            UvExecutor15.Lock(
                address(weth),
                address(usd),
                attacker,
                address(pm),
                196,
                abi.decode(_inner(s.data), (UvExecutor15.Lock)).swapData
            )
        );
        fake.set(forged);
        s.target = address(fake);
        UvRouter15.SwapParams memory p = params(address(usd), 1, Route15.one(s));
        vm.expectRevert(UvExecutor15.UnauthorizedCallback.selector);
        swapAs(user, address(weth), 1e18, p);
        // The real manager, but armed as a V3 step.
        s = Route15.v4(address(pm), k, address(weth), address(usd), 10_000, address(router));
        s.pay = 3;
        p = params(address(usd), 1, Route15.one(s));
        vm.expectRevert(UvExecutor15.UnauthorizedCallback.selector);
        swapAs(user, address(weth), 1e18, p);
    }

    function _inner(bytes memory data) internal pure returns (bytes memory inner) {
        bytes memory args = new bytes(data.length - 4);
        for (uint256 i; i < args.length; ++i) {
            args[i] = data[i + 4];
        }
        inner = abi.decode(args, (bytes));
    }

    /// Hostile singleton pools: overcharging, owing output, or no output, all revert.
    function test_lock_hostile_pools() public {
        (IV4.PoolKey memory k,,) = Route15.v4Key(address(weth), address(usd), 500, 10, address(0), false, address(weth));
        UvRouter15.SwapParams memory p = params(
            address(usd),
            1,
            Route15.one(Route15.v4(address(pm), k, address(weth), address(usd), 10_000, address(router)))
        );
        (address c0, address c1) = (k.currency0, k.currency1);
        uint8[3] memory modes = [uint8(1), 3, 5];
        for (uint256 i; i < 3; ++i) {
            pm.setMode(_mk(c0, c1), modes[i]);
            vm.expectRevert();
            swapAs(user, address(weth), 1e18, p);
        }
        // Half consumed: the rest is taken back and refunded.
        pm.setMode(_mk(c0, c1), 2);
        uint256 ub = weth.balanceOf(user);
        uint256 got = swapAs(user, address(weth), 1e18, p);
        assertEq(got, 1500e6 - feeOf(1500e6));
        assertEq(ub - weth.balanceOf(user), 0.5e18);
        assertClean();
    }

    function _mk(address c0, address c1) internal pure returns (MiniPoolManager.PoolKey memory) {
        return MiniPoolManager.PoolKey(c0, c1, 500, 10, address(0));
    }

    /// Whatever reaches the router pays the fee; leftovers of intermediates pay it too.
    function test_fee_on_everything_the_router_delivers() public {
        // All output routed to the recipient directly, a dust amount through the router: the user's own
        // minOut (from the quote) fails, so this is not a way to take a quoted route fee-free.
        UvExecutor15.Step memory around = Route15.v3(address(v3WethUsd), address(weth), address(usd), 9_999, user);
        UvExecutor15.Step memory dust =
            Route15.v3(address(v3WethUsd), address(weth), address(usd), 10_000, address(router));
        UvRouter15.SwapParams memory p = params(address(usd), 3000e6 - feeOf(3000e6), Route15.two(around, dust));
        vm.expectRevert();
        swapAs(user, address(weth), 1e18, p);
        // An intermediate left unsold pays the fee on its way back.
        UvExecutor15.Step[] memory s = Route15.two(
            Route15.v3(address(v3WethUsd), address(weth), address(usd), 10_000, address(exec)),
            Route15.v2(pairAUsd, address(usd), address(tokA), 1, V2_FEE_PPM, address(router))
        );
        uint256 fb = usd.balanceOf(feeTo);
        swapAs(user, address(weth), 1e18, params(address(tokA), 1, s));
        uint256 sold = 3000e6 / 10_000;
        assertEq(usd.balanceOf(feeTo) - fb, feeOf(3000e6 - sold));
        assertClean();
    }

    function test_native_edge_cases() public {
        UvRouter15.SwapParams memory p = params(
            address(usd),
            1,
            Route15.one(Route15.v3(address(v3WethUsd), address(weth), address(usd), 10_000, address(router)))
        );
        vm.prank(user);
        vm.expectRevert(UvRouter15.NoOutput.selector);
        router.swapNative{value: 0}(p, block.timestamp);

        // A recipient that refuses native coin fails the swap; one that re-enters hits the lock.
        NativeRecipient nr = new NativeRecipient();
        UvRouter15.SwapParams memory q = params(
            address(weth),
            1,
            Route15.one(Route15.v3(address(v3WethUsd), address(usd), address(weth), 10_000, address(router)))
        );
        q.unwrapNative = true;
        q.recipient = address(nr);
        nr.set(false, address(0), "");
        vm.expectRevert(UvRouter15.NativeTransferFailed.selector);
        swapAs(user, address(usd), 3000e6, q);
        nr.set(true, address(router), abi.encodeCall(UvRouter15.swapNative, (p, block.timestamp)));
        swapAs(user, address(usd), 3000e6, q);
        assertFalse(nr.lastOk());
        assertEq(bytes4(nr.lastRet()), UvRouter15.Reentrancy.selector);
        assertEq(address(nr).balance, 1e18 - feeOf(1e18));

        // Native coin forced into the executor between swaps is wrapped and swept by the next swap.
        vm.deal(address(exec), 1 ether);
        UvExecutor15.Step[] memory s = Route15.two(
            Route15.v3(address(v3WethUsd), address(usd), address(weth), 10_000, address(exec)),
            Route15.unwrap(address(weth), 10_000)
        );
        UvRouter15.SwapParams memory r = params(address(weth), 1, s);
        UvExecutor15.Step memory w = Route15.wrap(address(weth), 10_000);
        w.tokenOut = address(weth);
        r.route = abi.encode(Route15.three(s[0], s[1], w));
        uint256 got = swapAs(user, address(usd), 3000e6, r);
        assertEq(got, 2e18 - feeOf(2e18));
        assertClean();
    }

    function test_run_only_from_router() public {
        UvExecutor15.Step[] memory s =
            Route15.one(Route15.v3(address(v3WethUsd), address(weth), address(usd), 10_000, attacker));
        deal(address(weth), address(exec), 1e18);
        vm.prank(attacker);
        vm.expectRevert(UvExecutor15.NotRouter.selector);
        exec.run(address(weth), address(usd), abi.encode(s));
    }
}

/// Calls back its caller's unlockCallback with bytes of its choosing.
contract FakeManager {
    bytes public data;

    function set(bytes calldata d) external {
        data = d;
    }

    function unlock(bytes calldata) external returns (bytes memory) {
        (bool ok, bytes memory r) = msg.sender.call(abi.encodeWithSignature("unlockCallback(bytes)", data));
        if (!ok) {
            assembly {
                revert(add(r, 32), mload(r))
            }
        }
        return r;
    }
}
