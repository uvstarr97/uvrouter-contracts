// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {UvRouter} from "../src/UvRouter.sol";
import {Local} from "./utils/Local.sol";
import {MockERC20, NoReturnToken, HookToken, MiniV3Pool} from "./utils/Mocks.sol";
import {Aggregator, IERC20A} from "./utils/Aggregator.sol";

/// UvRouter v1.1 `swapWithAllowance`: approve + call, pulling from
/// msg.sender only.
contract AllowanceTest is Local {
    function _approve(address who, address token, uint256 amount) internal {
        vm.prank(who);
        IERC20A(token).approve(address(router), amount);
    }

    function _swapFrom(address who, address tokenIn, uint256 amount, UvRouter.SwapParams memory p)
        internal
        returns (uint256)
    {
        vm.prank(who);
        return router.swapWithAllowance(tokenIn, amount, p, block.timestamp);
    }

    // ------------------------------------------------------------------
    // Happy paths
    // ------------------------------------------------------------------

    function test_version() public view {
        assertEq(router.VERSION(), "1.2.0");
    }

    /// The pull is exactly amountIn, from the caller, and an exact approval
    /// ends at zero. Output is the constant-product amount less the fee.
    function test_v2_exactPull_exactOutput() public {
        uint256 amount = 1e21;
        _approve(alice, address(A), amount);
        (uint256 rA, uint256 rB) = reserves(address(A), address(B));
        uint256 out = v2Out(amount, rA, rB);
        uint256 fee = out * FEE_BPS / 10_000;
        UvRouter.SwapParams memory p = params1(v2Hop(address(B)), out - fee, bob);
        uint256 before = A.balanceOf(alice);
        uint256 got = _swapFrom(alice, address(A), amount, p);
        assertEq(got, out - fee);
        assertEq(B.balanceOf(bob), out - fee);
        assertEq(B.balanceOf(feeTo), fee);
        assertEq(before - A.balanceOf(alice), amount, "exact pull");
        assertEq(A.allowance(alice, address(router)), 0, "exact approval used up");
        assertRouterEmpty();
    }

    function test_v3_multiHop_andUnwrap() public {
        _approve(alice, address(A), type(uint256).max);
        // A -(v3 pancake 2:1)-> B -(v2)-> C
        UvRouter.SwapParams memory p = params2(v3Hop(0, 500, address(B)), v2Hop(address(C)), 1, alice);
        assertGt(_swapFrom(alice, address(A), 1e18, p), 0);
        assertRouterEmpty();
        // A -(v2)-> WETH, unwrapped to bob.
        p = params1(v2Hop(address(weth)), 1, bob);
        p.unwrapNative = true;
        uint256 bnb = bob.balance;
        uint256 got = _swapFrom(alice, address(A), 1e18, p);
        assertEq(bob.balance - bnb, got);
        assertRouterEmpty();
    }

    /// LI.FI shape: a contract pulls from the user, approves, calls. Refunds
    /// of unspent input go to the contract (msg.sender), which forwards them.
    function test_contractCaller_aggregator_partialFillRefund() public {
        Aggregator agg = new Aggregator();
        MiniV3Pool(router.poolFor(address(A), v3Hop(0, 500, address(B)))).setMode(4); // PARTIAL
        vm.prank(alice);
        A.approve(address(agg), 1e18);
        UvRouter.SwapParams memory p = params1(v3Hop(0, 500, address(B)), 1, alice);
        uint256 before = A.balanceOf(alice);
        vm.prank(alice);
        (uint256 got,) = agg.swapVia(router, address(A), 1e18, p, block.timestamp);
        assertGt(got, 0);
        assertEq(before - A.balanceOf(alice), 1e18 / 2, "half filled, half came back through the aggregator");
        assertEq(A.balanceOf(address(agg)), 0);
        assertRouterEmpty();
    }

    function test_swappedEvent_payerIsCaller() public {
        _approve(alice, address(A), 1e18);
        UvRouter.SwapParams memory p = params1(v2Hop(address(B)), 1, bob);
        (uint256 rA, uint256 rB) = reserves(address(A), address(B));
        uint256 out = v2Out(1e18, rA, rB);
        uint256 fee = out * FEE_BPS / 10_000;
        vm.expectEmit(true, true, false, true, address(router));
        emit Swapped(alice, bob, address(A), address(B), 1e18, out - fee, FEE_BPS, fee);
        _swapFrom(alice, address(A), 1e18, p);
    }

    event Swapped(
        address indexed payer,
        address indexed recipient,
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        uint256 received,
        uint256 feeBps,
        uint256 fee
    );

    // ------------------------------------------------------------------
    // Nobody spends anyone else's allowance
    // ------------------------------------------------------------------

    /// Alice left an unlimited approval to the router. Eve calls with every
    /// shape she can: the pull is from Eve, who holds nothing, so it reverts
    /// and Alice is untouched.
    function test_thirdParty_cannotSpendStandingAllowance() public {
        _approve(alice, address(A), type(uint256).max);
        UvRouter.SwapParams memory p = params1(v2Hop(address(B)), 1, eve);
        vm.prank(eve);
        vm.expectRevert(abi.encodeWithSelector(UvRouter.TransferFailed.selector, address(A)));
        router.swapWithAllowance(address(A), 1e18, p, block.timestamp);
        assertEq(A.balanceOf(alice), 1e25);
        assertEq(A.allowance(alice, address(router)), type(uint256).max);
    }

    /// Eve with her own tokens spends only her own, whatever she names as
    /// recipient, even with Alice's approval standing.
    function testFuzz_noThirdPartySpend(address caller, uint256 amount, uint8 route, bool toAlice) public {
        vm.assume(caller != alice && caller != address(0) && caller.code.length == 0);
        vm.assume(caller != address(router) && caller != feeTo && caller != bob); // bob already holds A
        amount = bound(amount, 1e9, 1e21);
        _approve(alice, address(A), type(uint256).max);
        A.mint(caller, amount);
        _approve(caller, address(A), amount);
        UvRouter.SwapParams memory p = route % 2 == 0
            ? params1(v2Hop(address(B)), 1, toAlice ? alice : caller)
            : params2(v3Hop(0, 500, address(B)), v3Hop(1, 3000, address(C)), 1, toAlice ? alice : caller);
        _swapFrom(caller, address(A), amount, p);
        assertEq(A.balanceOf(alice), 1e25, "alice's tokens never move");
        assertEq(A.allowance(alice, address(router)), type(uint256).max, "alice's allowance never moves");
        assertEq(A.balanceOf(caller), 0, "the caller paid exactly amount");
        assertRouterEmpty();
    }

    /// Permit2 cannot be named as the input token (the router may hold
    /// Permit2 allowances; the selector would not match anyway).
    function test_permit2AsTokenIn_refused() public {
        UvRouter.SwapParams memory p = params1(v2Hop(address(B)), 1, alice);
        vm.prank(alice);
        vm.expectRevert(UvRouter.BadToken.selector);
        router.swapWithAllowance(address(permit2), 1, p, block.timestamp);
    }

    /// A Permit2 approval for the router (Permit2's AllowanceTransfer) is
    /// still unreachable: swapWithAllowance only ever calls the input token.
    function test_permit2AllowanceToRouter_unreachableThroughAllowancePath() public {
        // alice approved Permit2 for A in setUp; give the router a Permit2
        // allowance as well.
        (bool ok,) = address(permit2).call(
            abi.encodeWithSignature(
                "approve(address,address,uint160,uint48)", address(A), address(router), type(uint160).max, type(uint48).max
            )
        );
        assertTrue(ok);
        vm.prank(alice);
        (ok,) = address(permit2).call(
            abi.encodeWithSignature(
                "approve(address,address,uint160,uint48)", address(A), address(router), type(uint160).max, type(uint48).max
            )
        );
        assertTrue(ok);
        UvRouter.SwapParams memory p = params1(v2Hop(address(B)), 1, eve);
        vm.prank(eve);
        vm.expectRevert(abi.encodeWithSelector(UvRouter.TransferFailed.selector, address(A)));
        router.swapWithAllowance(address(A), 1e18, p, block.timestamp);
        assertEq(A.balanceOf(alice), 1e25);
    }

    // ------------------------------------------------------------------
    // Fee, caps, deadline, checks
    // ------------------------------------------------------------------

    function testFuzz_feeIsTheCallersArgument(uint256 feeBps, uint256 amount) public {
        feeBps = bound(feeBps, 0, MAX_FEE);
        amount = bound(amount, 1e12, 1e21);
        _approve(alice, address(A), amount);
        (uint256 rA, uint256 rB) = reserves(address(A), address(B));
        uint256 out = v2Out(amount, rA, rB);
        UvRouter.SwapParams memory p = params1(v2Hop(address(B)), 1, bob);
        p.feeBps = feeBps;
        uint256 got = _swapFrom(alice, address(A), amount, p);
        assertEq(B.balanceOf(feeTo), out * feeBps / 10_000);
        assertEq(got + B.balanceOf(feeTo), out);
        assertRouterEmpty();
    }

    /// Above MAX_FEE_BPS: refused before anything moves (no token, pool or
    /// Permit2 call at all).
    function testFuzz_feeAboveMax_noExternalCall(uint256 feeBps) public {
        feeBps = bound(feeBps, MAX_FEE + 1, type(uint256).max);
        _approve(alice, address(A), type(uint256).max);
        UvRouter.SwapParams memory p = params1(v2Hop(address(B)), 1, bob);
        p.feeBps = feeBps;
        vm.startStateDiffRecording();
        vm.prank(alice);
        try router.swapWithAllowance(address(A), 1e18, p, block.timestamp) {
            fail();
        } catch (bytes memory err) {
            assertEq(err, abi.encodeWithSelector(UvRouter.FeeTooHigh.selector, feeBps, MAX_FEE));
        }
        _assertNoCallOutsideRouter();
        assertEq(A.balanceOf(alice), 1e25);
    }

    /// Control for the probe above: on a valid swap it does see the token,
    /// the pair and no Permit2.
    function test_stateDiffProbe_seesTheTokenOnAValidSwap() public {
        _approve(alice, address(A), type(uint256).max);
        UvRouter.SwapParams memory p = params1(v2Hop(address(B)), 1, bob);
        vm.startStateDiffRecording();
        _swapFrom(alice, address(A), 1e18, p);
        (bool ok, bytes memory ret) = address(vm).call(abi.encodeWithSignature("stopAndReturnStateDiff()"));
        assertTrue(ok);
        assertTrue(_contains(ret, address(A)));
        assertTrue(_contains(ret, router.poolFor(address(A), v2Hop(address(B)))));
        assertFalse(_contains(ret, address(permit2)));
    }

    function _assertNoCallOutsideRouter() internal {
        // VmSafe.AccountAccess[]; only the router itself may appear.
        (bool ok, bytes memory ret) = address(vm).call(abi.encodeWithSignature("stopAndReturnStateDiff()"));
        assertTrue(ok);
        // Decode only what we need: count accesses whose `account` is not the
        // router. The ABI shape is stable in forge-std 1.9.x; we check by
        // searching for the addresses of the token and pool in the return
        // data, which is enough to prove they were not touched.
        address pair = router.poolFor(address(A), v2Hop(address(B)));
        assertFalse(_contains(ret, address(A)), "token A touched");
        assertFalse(_contains(ret, pair), "pair touched");
        assertFalse(_contains(ret, address(permit2)), "permit2 touched");
    }

    function _contains(bytes memory data, address a) internal pure returns (bool) {
        bytes32 w = bytes32(uint256(uint160(a)));
        for (uint256 i; i + 32 <= data.length; i += 32) {
            bytes32 x;
            assembly {
                x := mload(add(add(data, 32), i))
            }
            if (x == w) return true;
        }
        return false;
    }

    function test_caps_applyToTheAllowancePath() public {
        address[] memory toks = new address[](2);
        uint256[] memory caps = new uint256[](2);
        (toks[0], caps[0]) = (address(A), 1e20);
        (toks[1], caps[1]) = (address(weth), 5e18);
        router = deployRouter(MAX_FEE, toks, caps, 0);
        _approve(alice, address(A), type(uint256).max);
        UvRouter.SwapParams memory p = params1(v2Hop(address(B)), 1, alice);
        _swapFrom(alice, address(A), 1e20, p); // at the cap
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(UvRouter.OverCap.selector, 1e20 + 1, 1e20));
        router.swapWithAllowance(address(A), 1e20 + 1, p, block.timestamp);
        // Unlisted input (B), other cap 0: refused.
        MockERC20(address(B)).mint(alice, 1e18);
        _approve(alice, address(B), 1e18);
        p = params1(v2Hop(address(C)), 1, alice);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(UvRouter.OverCap.selector, 1e18, 0));
        router.swapWithAllowance(address(B), 1e18, p, block.timestamp);
        // WBNB through the allowance path has the same cap as native.
        vm.deal(alice, 1e20);
        vm.prank(alice);
        weth.deposit{value: 6e18}();
        _approve(alice, address(weth), type(uint256).max);
        p = params1(v2Hop(address(A)), 1, alice);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(UvRouter.OverCap.selector, 6e18, 5e18));
        router.swapWithAllowance(address(weth), 6e18, p, block.timestamp);
        _swapFrom(alice, address(weth), 5e18, p);
    }

    function testFuzz_caps(uint256 cap, uint256 amount) public {
        cap = bound(cap, 1, 1e22);
        amount = bound(amount, 1, 1e22);
        address[] memory toks = new address[](1);
        uint256[] memory caps = new uint256[](1);
        (toks[0], caps[0]) = (address(A), cap);
        router = deployRouter(MAX_FEE, toks, caps, 0);
        _approve(alice, address(A), type(uint256).max);
        UvRouter.SwapParams memory p = params1(v2Hop(address(B)), 1, alice);
        uint256 before = A.balanceOf(alice);
        vm.prank(alice);
        try router.swapWithAllowance(address(A), amount, p, block.timestamp) {
            assertLe(amount, cap);
            assertEq(before - A.balanceOf(alice), amount);
        } catch (bytes memory err) {
            if (amount > cap) assertEq(err, abi.encodeWithSelector(UvRouter.OverCap.selector, amount, cap));
            assertEq(A.balanceOf(alice), before);
        }
        assertRouterEmpty();
    }

    function test_deadline() public {
        _approve(alice, address(A), 1e18);
        UvRouter.SwapParams memory p = params1(v2Hop(address(B)), 1, alice);
        vm.prank(alice);
        vm.expectRevert(UvRouter.Expired.selector);
        router.swapWithAllowance(address(A), 1e18, p, block.timestamp - 1);
    }

    function test_sameChecksAsOtherPaths() public {
        _approve(alice, address(A), type(uint256).max);
        UvRouter.SwapParams memory p = params1(v2Hop(address(B)), 0, alice);
        vm.startPrank(alice);
        vm.expectRevert(UvRouter.ZeroMinOut.selector);
        router.swapWithAllowance(address(A), 1e18, p, block.timestamp);
        p.minOut = 1;
        vm.expectRevert(UvRouter.NoOutput.selector);
        router.swapWithAllowance(address(A), 0, p, block.timestamp);
        p.recipient = address(router);
        vm.expectRevert(UvRouter.BadRecipient.selector);
        router.swapWithAllowance(address(A), 1e18, p, block.timestamp);
        // A path back to the input token.
        p = params2(v2Hop(address(B)), v3Hop(0, 500, address(A)), 1, alice);
        vm.expectRevert(UvRouter.BadPath.selector);
        router.swapWithAllowance(address(A), 1e18, p, block.timestamp);
        // Unwrap needs WBNB out.
        p = params1(v2Hop(address(B)), 1, alice);
        p.unwrapNative = true;
        vm.expectRevert(UvRouter.BadPath.selector);
        router.swapWithAllowance(address(A), 1e18, p, block.timestamp);
        // Too little.
        p.unwrapNative = false;
        p.minOut = type(uint256).max;
        vm.expectPartialRevert(UvRouter.TooLittleReceived.selector);
        router.swapWithAllowance(address(A), 1e18, p, block.timestamp);
        vm.stopPrank();
        assertEq(A.balanceOf(alice), 1e25);
    }

    /// The function is not payable: BNB sent with it is refused.
    function test_notPayable() public {
        UvRouter.SwapParams memory p = params1(v2Hop(address(B)), 1, alice);
        vm.prank(alice);
        (bool ok,) = address(router).call{value: 1}(
            abi.encodeCall(UvRouter.swapWithAllowance, (address(A), 1e18, p, block.timestamp))
        );
        assertFalse(ok);
    }

    // ------------------------------------------------------------------
    // Odd tokens
    // ------------------------------------------------------------------

    /// Fee-on-transfer input: the caller is charged amountIn, the pool
    /// measures and swaps what arrived (95%), minOut holds on the output.
    function test_feeOnTransferInput_v2_swapsWhatArrived() public {
        uint256 amount = 1e21;
        _approve(alice, address(tax), amount);
        (uint256 rT, uint256 rB) = reserves(address(tax), address(B));
        uint256 arrived = amount - amount * 500 / 10_000;
        uint256 out = v2Out(arrived, rT, rB);
        UvRouter.SwapParams memory p = params1(v2Hop(address(B)), out - out * FEE_BPS / 10_000, alice);
        uint256 before = tax.balanceOf(alice);
        uint256 got = _swapFrom(alice, address(tax), amount, p);
        assertEq(got, out - out * FEE_BPS / 10_000);
        assertEq(before - tax.balanceOf(alice), amount);
        // One more than the honest output is refused.
        _approve(alice, address(tax), amount);
        p.minOut = got + 1;
        vm.prank(alice);
        vm.expectPartialRevert(UvRouter.TooLittleReceived.selector);
        router.swapWithAllowance(address(tax), amount, p, block.timestamp);
        assertRouterEmpty();
    }

    /// Fee-on-transfer input into a V3 first hop: the router holds what
    /// arrived and pays the pool that much, which the tax shrinks again on
    /// the way, so the pool's balance check fails (real V3 pools do the
    /// same). The whole swap reverts and the caller keeps its tokens. Taxed
    /// input needs a V2 first hop, on every entry point.
    function test_feeOnTransferInput_v3_revertsWhole() public {
        seedV3(v3p, address(tax), address(B), 500, 1, 1);
        uint256 amount = 1e20;
        _approve(alice, address(tax), amount);
        UvRouter.SwapParams memory p = params1(v3Hop(0, 500, address(B)), 1, alice);
        uint256 before = tax.balanceOf(alice);
        vm.prank(alice);
        vm.expectRevert(bytes("IIA"));
        router.swapWithAllowance(address(tax), amount, p, block.timestamp);
        assertEq(tax.balanceOf(alice), before);
        assertRouterEmpty();
    }

    function test_noReturnToken() public {
        NoReturnToken n = new NoReturnToken();
        seedV2(address(n), address(B), 1e24, 1e24);
        n.mint(alice, 1e20);
        vm.prank(alice);
        n.approve(address(router), 1e20);
        UvRouter.SwapParams memory p = params1(v2Hop(address(B)), 1, alice);
        assertGt(_swapFrom(alice, address(n), 1e20, p), 0);
        assertEq(n.balanceOf(alice), 0);
        assertEq(n.allowance(alice, address(router)), 0);
    }

    /// A token whose transferFrom returns false is refused.
    function test_falseReturningToken_refused() public {
        FalseToken f = new FalseToken();
        v2.createPair(address(f), address(B));
        UvRouter.SwapParams memory p = params1(v2Hop(address(B)), 1, alice);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(UvRouter.TransferFailed.selector, address(f)));
        router.swapWithAllowance(address(f), 1e18, p, block.timestamp);
    }

    // ------------------------------------------------------------------
    // Reentrancy
    // ------------------------------------------------------------------

    /// The input token's transferFrom re-enters every entry point and the
    /// V3 callback: all refused, the outer swap completes normally.
    function test_reentryFromInputTransferFrom_refused() public {
        UvRouter.SwapParams memory inner = params1(v2Hop(address(B)), 1, eve);
        bytes[3] memory calls = [
            abi.encodeCall(UvRouter.swapWithAllowance, (address(A), 1e18, inner, block.timestamp)),
            abi.encodeCall(UvRouter.swapNative, (params1(v2Hop(address(A)), 1, eve), block.timestamp)),
            abi.encodeCall(UvRouter.pancakeV3SwapCallback, (int256(1e18), int256(0), ""))
        ];
        bytes[3] memory want = [
            abi.encodeWithSelector(UvRouter.Reentrancy.selector),
            abi.encodeWithSelector(UvRouter.Reentrancy.selector),
            abi.encodeWithSelector(UvRouter.UnauthorizedCallback.selector)
        ];
        for (uint256 i; i < 3; ++i) {
            HookToken h = new HookToken();
            seedV2(address(h), address(B), 1e24, 1e24);
            seedV3(v3p, address(h), address(B), 500, 1, 1);
            h.mint(alice, 1e20);
            _approve(alice, address(h), 1e20);
            h.setHook(address(router), calls[i], address(router));
            UvRouter.SwapParams memory p = params1(i == 2 ? v3Hop(0, 500, address(B)) : v2Hop(address(B)), 1, alice);
            _swapFrom(alice, address(h), 1e20, p);
            assertFalse(h.hookResult(), "re-entry refused");
            assertEq(h.hookReturn(), want[i]);
            assertEq(h.balanceOf(address(router)), 0);
        }
        assertRouterEmpty();
    }

    /// The output token's transfer (during delivery) re-enters
    /// swapWithAllowance with alice's standing approval: refused.
    function test_reentryFromOutputToken_refused() public {
        HookToken h = new HookToken();
        seedV2(address(A), address(h), 1e24, 1e24);
        _approve(alice, address(A), type(uint256).max);
        h.setHook(
            address(router),
            abi.encodeCall(
                UvRouter.swapWithAllowance, (address(A), 1e18, params1(v2Hop(address(B)), 1, eve), block.timestamp)
            ),
            address(router)
        );
        UvRouter.SwapParams memory p = params1(v2Hop(address(h)), 1, alice);
        _swapFrom(alice, address(A), 1e18, p);
        assertFalse(h.hookResult());
        assertEq(h.hookReturn(), abi.encodeWithSelector(UvRouter.Reentrancy.selector));
        assertEq(1e25 - A.balanceOf(alice), 1e18, "only alice's own swap");
        assertEq(B.balanceOf(eve), 0);
    }

    // ------------------------------------------------------------------
    // Refunds and leftovers (A-01, B-1 rules)
    // ------------------------------------------------------------------

    /// A stalled last hop: the intermediate goes back to the caller less the
    /// fee; the unspent input (none here) would go back in full.
    function testFuzz_intermediateRefund_paysTheFee(uint256 feeBps) public {
        feeBps = bound(feeBps, 0, MAX_FEE);
        MiniV3Pool(router.poolFor(address(B), v3Hop(1, 3000, address(C)))).setMode(4);
        uint256 amount = 1e21;
        _approve(alice, address(A), amount);
        (uint256 rA, uint256 rB) = reserves(address(A), address(B));
        uint256 b = v2Out(amount, rA, rB);
        uint256 left = b - b / 2;
        UvRouter.SwapParams memory p = params2(v2Hop(address(B)), v3Hop(1, 3000, address(C)), 1, bob);
        p.feeBps = feeBps;
        uint256 got = _swapFrom(alice, address(A), amount, p);
        uint256 c = b / 2;
        assertEq(got, c - c * feeBps / 10_000);
        assertEq(B.balanceOf(feeTo), left * feeBps / 10_000);
        assertEq(B.balanceOf(alice), left - left * feeBps / 10_000);
        assertRouterEmpty();
    }

    /// Every route shape, partial fills included, leaves the router empty.
    function testFuzz_routerEmptyAfterAnyRoute(uint8 route, uint8 stall, uint256 amount, uint256 feeBps) public {
        amount = bound(amount, 1e9, 1e21);
        feeBps = bound(feeBps, 0, MAX_FEE);
        if (stall % 3 == 1) MiniV3Pool(router.poolFor(address(A), v3Hop(0, 500, address(B)))).setMode(4);
        if (stall % 3 == 2) MiniV3Pool(router.poolFor(address(B), v3Hop(1, 3000, address(C)))).setMode(4);
        _approve(alice, address(A), amount);
        UvRouter.SwapParams memory p;
        uint256 k = route % 4;
        if (k == 0) p = params1(v3Hop(0, 500, address(B)), 1, bob);
        else if (k == 1) p = params2(v3Hop(0, 500, address(B)), v3Hop(1, 3000, address(C)), 1, bob);
        else if (k == 2) p = params2(v2Hop(address(B)), v3Hop(1, 3000, address(C)), 1, bob);
        else p = params2(v3Hop(0, 500, address(B)), v2Hop(address(C)), 1, bob);
        p.feeBps = feeBps;
        uint256 before = A.balanceOf(alice);
        vm.prank(alice);
        try router.swapWithAllowance(address(A), amount, p, block.timestamp) {
            assertLe(before - A.balanceOf(alice), amount);
            assertEq(A.allowance(alice, address(router)), 0, "exactly amount pulled");
        } catch {
            assertEq(A.balanceOf(alice), before);
        }
        assertRouterEmpty();
    }
}

/// transferFrom returns false without moving anything.
contract FalseToken {
    function balanceOf(address) external pure returns (uint256) {
        return 0;
    }

    function transfer(address, uint256) external pure returns (bool) {
        return false;
    }

    function transferFrom(address, address, uint256) external pure returns (bool) {
        return false;
    }
}
