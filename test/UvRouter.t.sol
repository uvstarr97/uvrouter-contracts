// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {ISignatureTransfer} from "permit2/src/interfaces/ISignatureTransfer.sol";
import {UvRouter} from "../src/UvRouter.sol";
import {Local} from "./utils/Local.sol";
import {MockERC20, NoReturnToken, MiniV2Pair, MiniV3Pool} from "./utils/Mocks.sol";

/// Unit and fuzz tests on the local world (no network).
contract UvRouterTest is Local {
    // ------------------------------------------------------------------
    // Happy paths
    // ------------------------------------------------------------------

    function test_v2SingleHop_exactConstantProductMinusFee() public {
        uint256 amount = 1e21;
        (uint256 rA, uint256 rB) = reserves(address(A), address(B));
        uint256 gross = v2Out(amount, rA, rB);
        uint256 fee = gross * FEE_BPS / 10_000;
        UvRouter.SwapParams memory p = params1(v2Hop(address(B)), gross - fee, alice);
        uint256 got = swapAs(aliceKey, address(A), amount, 0, p);
        assertEq(got, gross - fee);
        assertEq(B.balanceOf(alice), gross - fee);
        assertEq(B.balanceOf(feeTo), fee);
        assertEq(A.balanceOf(alice), 1e25 - amount);
        assertRouterEmpty();
    }

    function test_v3SingleHop_pancakeCallback() public {
        // A/B pool: 2 B per A (A < B or not, the pool prices token1 per token0).
        uint256 amount = 1e18;
        UvRouter.SwapParams memory p = params1(v3Hop(0, 500, address(B)), 1, alice);
        uint256 got = swapAs(aliceKey, address(A), amount, 0, p);
        uint256 gross = address(A) < address(B) ? amount * 2 : amount / 2;
        assertEq(got, gross - gross * FEE_BPS / 10_000);
        assertRouterEmpty();
    }

    function test_v3SingleHop_uniswapCallback() public {
        B.mint(alice, 1e20);
        UvRouter.SwapParams memory p = params1(v3Hop(1, 3000, address(C)), 1, bob);
        uint256 got = swapAs(aliceKey, address(B), 1e20, 0, p);
        assertEq(got, 1e20 - 1e20 * FEE_BPS / 10_000);
        assertEq(C.balanceOf(bob), got, "recipient may differ from payer");
        assertRouterEmpty();
    }

    function test_multiHop_v2_then_v2_chainsPairToPair() public {
        // A -V2-> B -V2-> C: B goes straight from the A/B pair to the B/C pair.
        uint256 amount = 1e21;
        (uint256 rA, uint256 rB) = reserves(address(A), address(B));
        uint256 b = v2Out(amount, rA, rB);
        (uint256 rB2, uint256 rC) = reserves(address(B), address(C));
        uint256 c = v2Out(b, rB2, rC);
        UvRouter.SwapParams memory p = params2(v2Hop(address(B)), v2Hop(address(C)), 1, alice);
        uint256 got = swapAs(aliceKey, address(A), amount, 0, p);
        assertEq(got, c - c * FEE_BPS / 10_000);
        assertRouterEmpty();
    }

    function test_multiHop_v3_then_v2_and_v2_then_v3() public {
        UvRouter.SwapParams memory p = params2(v3Hop(0, 500, address(B)), v2Hop(address(C)), 1, alice);
        assertGt(swapAs(aliceKey, address(A), 1e20, 0, p), 0);
        assertRouterEmpty();
        p = params2(v2Hop(address(B)), v3Hop(1, 3000, address(C)), 1, alice);
        assertGt(swapAs(aliceKey, address(A), 1e20, 1, p), 0);
        assertRouterEmpty();
    }

    function test_nativeIn_v2() public {
        // BNB -> WBNB -V2-> A.
        UvRouter.SwapParams memory p = params1(v2Hop(address(A)), 1, alice);
        vm.prank(alice);
        uint256 got = router.swapNative{value: 1e18}(p, block.timestamp);
        assertEq(A.balanceOf(alice), 1e25 + got);
        assertRouterEmpty();
    }

    function test_nativeIn_v3() public {
        UvRouter.SwapParams memory p = params1(v3Hop(0, 2500, address(B)), 1, alice);
        vm.prank(alice);
        uint256 got = router.swapNative{value: 1e18}(p, block.timestamp);
        assertGt(got, 0);
        assertRouterEmpty();
    }

    function test_nativeOut_unwrap() public {
        UvRouter.SwapParams memory p = params1(v2Hop(address(weth)), 1, bob);
        p.unwrapNative = true;
        uint256 before = bob.balance;
        uint256 got = swapAs(aliceKey, address(A), 1e21, 0, p);
        assertEq(bob.balance - before, got);
        assertGt(weth.balanceOf(feeTo), 0, "fee kept as WBNB");
        assertRouterEmpty();
    }

    function test_noReturnToken_isHandled() public {
        NoReturnToken n = new NoReturnToken();
        address pair = v2.createPair(address(n), address(B));
        n.mint(pair, 1e24);
        B.mint(pair, 1e24);
        MiniV2Pair(pair).sync();
        n.mint(alice, 1e20);
        vm.prank(alice);
        n.approve(address(permit2), type(uint256).max);
        UvRouter.SwapParams memory p = params1(v2Hop(address(B)), 1, alice);
        assertGt(swapAs(aliceKey, address(n), 1e20, 0, p), 0);
    }

    function test_zeroFeeSwap_sendsNothingToFeeRecipient() public {
        UvRouter.SwapParams memory p = params1(v2Hop(address(B)), 1, alice);
        p.feeBps = 0;
        swapAs(aliceKey, address(A), 1e20, 0, p);
        assertEq(B.balanceOf(feeTo), 0);
        // A router deployed with MAX_FEE_BPS = 0 takes no fee at all, and
        // refuses any swap that asks for one.
        router = deployRouter(0, new address[](0), new uint256[](0), CAP);
        swapAs(aliceKey, address(A), 1e20, 1, p);
        assertEq(B.balanceOf(feeTo), 0);
        p.feeBps = 1;
        ISignatureTransfer.PermitTransferFrom memory permit = permitFor(address(A), 1e20, 2);
        bytes memory sig = sign(aliceKey, router, permit, p);
        vm.expectRevert(abi.encodeWithSelector(UvRouter.FeeTooHigh.selector, 1, 0));
        router.swapWithPermit2(permit, alice, p, sig);
    }

    // ------------------------------------------------------------------
    // minOut, deadline, recipient, path checks
    // ------------------------------------------------------------------

    function test_minOut_isEnforcedOnWhatArrives() public {
        uint256 amount = 1e21;
        (uint256 rA, uint256 rB) = reserves(address(A), address(B));
        uint256 net = v2Out(amount, rA, rB);
        net -= net * FEE_BPS / 10_000;
        UvRouter.SwapParams memory p = params1(v2Hop(address(B)), net + 1, alice);
        ISignatureTransfer.PermitTransferFrom memory permit = permitFor(address(A), amount, 0);
        bytes memory sig = sign(aliceKey, router, permit, p);
        vm.expectRevert(abi.encodeWithSelector(UvRouter.TooLittleReceived.selector, net, net + 1));
        router.swapWithPermit2(permit, alice, p, sig);
    }

    function test_zeroMinOut_refused() public {
        UvRouter.SwapParams memory p = params1(v2Hop(address(B)), 0, alice);
        ISignatureTransfer.PermitTransferFrom memory permit = permitFor(address(A), 1e18, 0);
        bytes memory sig = sign(aliceKey, router, permit, p);
        vm.expectRevert(UvRouter.ZeroMinOut.selector);
        router.swapWithPermit2(permit, alice, p, sig);
    }

    function test_permitDeadline_enforcedByPermit2() public {
        UvRouter.SwapParams memory p = params1(v2Hop(address(B)), 1, alice);
        ISignatureTransfer.PermitTransferFrom memory permit = permitFor(address(A), 1e18, 0);
        bytes memory sig = sign(aliceKey, router, permit, p);
        vm.warp(permit.deadline + 1);
        vm.expectRevert(abi.encodeWithSignature("SignatureExpired(uint256)", permit.deadline));
        router.swapWithPermit2(permit, alice, p, sig);
    }

    function test_nativeDeadline() public {
        UvRouter.SwapParams memory p = params1(v2Hop(address(A)), 1, alice);
        vm.prank(alice);
        vm.expectRevert(UvRouter.Expired.selector);
        router.swapNative{value: 1e18}(p, block.timestamp - 1);
    }

    function test_badRecipients() public {
        UvRouter.SwapParams memory p = params1(v2Hop(address(B)), 1, address(0));
        vm.prank(alice);
        vm.expectRevert(UvRouter.BadRecipient.selector);
        router.swapNative{value: 1}(p, block.timestamp);
        p.recipient = address(router);
        vm.prank(alice);
        vm.expectRevert(UvRouter.BadRecipient.selector);
        router.swapNative{value: 1}(p, block.timestamp);
    }

    function test_badPaths() public {
        UvRouter.SwapParams memory p = params1(v2Hop(address(B)), 1, alice);
        // Empty path.
        p.hops = new UvRouter.Hop[](0);
        _expectNativeRevert(p, abi.encodeWithSelector(UvRouter.BadPath.selector));
        // tokenOut not the last hop's.
        p = params1(v2Hop(address(B)), 1, alice);
        p.tokenOut = address(C);
        _expectNativeRevert(p, abi.encodeWithSelector(UvRouter.BadPath.selector));
        // Too many hops.
        p.hops = new UvRouter.Hop[](5);
        _expectNativeRevert(p, abi.encodeWithSelector(UvRouter.BadPath.selector));
        // Unknown kind.
        p = params1(hop(5, 0, 0, address(A)), 1, alice); // v1.2: kinds 2-4 are Aerodrome/Slipstream
        _expectNativeRevert(p, abi.encodeWithSelector(UvRouter.BadPath.selector));
        // V2 hop with a fee, V3 hop without one.
        p = params1(hop(0, 0, 3000, address(A)), 1, alice);
        _expectNativeRevert(p, abi.encodeWithSelector(UvRouter.BadPath.selector));
        p = params1(hop(1, 0, 0, address(B)), 1, alice);
        _expectNativeRevert(p, abi.encodeWithSelector(UvRouter.BadPath.selector));
        // Venue index out of range (v1.2: BadPath, was panic 0x32).
        p = params1(hop(0, 7, 0, address(A)), 1, alice);
        _expectNativeRevert(p, abi.encodeWithSelector(UvRouter.BadPath.selector));
        // Unwrap with a non-WBNB output.
        p = params1(v2Hop(address(A)), 1, alice);
        p.unwrapNative = true;
        _expectNativeRevert(p, abi.encodeWithSelector(UvRouter.BadPath.selector));
        // Selling a token for itself.
        p = params1(v2Hop(address(weth)), 1, alice);
        _expectNativeRevert(p, abi.encodeWithSelector(UvRouter.BadPath.selector));
    }

    function test_noPoolAtDerivedAddress() public {
        // No V2 pair for A/C exists: the derived address has no code.
        UvRouter.SwapParams memory p = params1(v2Hop(address(C)), 1, alice);
        ISignatureTransfer.PermitTransferFrom memory permit = permitFor(address(A), 1e18, 0);
        bytes memory sig = sign(aliceKey, router, permit, p);
        vm.expectPartialRevert(UvRouter.NoPool.selector);
        router.swapWithPermit2(permit, alice, p, sig);
        // Same for a fee tier with no V3 pool.
        p = params1(v3Hop(0, 100, address(B)), 1, alice);
        sig = sign(aliceKey, router, permit, p);
        vm.expectPartialRevert(UvRouter.NoPool.selector);
        router.swapWithPermit2(permit, alice, p, sig);
    }

    function test_poolFor_matchesFactories() public view {
        assertEq(router.poolFor(address(A), v2Hop(address(B))), v2.getPair(address(A), address(B)));
        assertEq(router.poolFor(address(B), v2Hop(address(A))), v2.getPair(address(A), address(B)));
    }

    function _expectNativeRevert(UvRouter.SwapParams memory p, bytes memory err) internal {
        vm.prank(alice);
        vm.expectRevert(err);
        router.swapNative{value: 1e18}(p, block.timestamp);
    }

    // ------------------------------------------------------------------
    // Caps (bound a bug's blast radius)
    // ------------------------------------------------------------------

    function test_caps_perTokenAndOther() public {
        address[] memory toks = new address[](1);
        uint256[] memory caps = new uint256[](1);
        toks[0] = address(A);
        caps[0] = 1e20;
        router = deployRouter(MAX_FEE, toks, caps, 0);
        UvRouter.SwapParams memory p = params1(v2Hop(address(B)), 1, alice);
        swapAs(aliceKey, address(A), 1e20, 0, p); // at the cap: fine
        ISignatureTransfer.PermitTransferFrom memory permit = permitFor(address(A), 1e20 + 1, 1);
        bytes memory sig = sign(aliceKey, router, permit, p);
        vm.expectRevert(abi.encodeWithSelector(UvRouter.OverCap.selector, 1e20 + 1, 1e20));
        router.swapWithPermit2(permit, alice, p, sig);
        // Not listed, other cap 0: refused outright (also native, i.e. WBNB).
        p = params1(v2Hop(address(A)), 1, alice);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(UvRouter.OverCap.selector, 1, 0));
        router.swapNative{value: 1}(p, block.timestamp);
    }

    function test_constructor_rejectsBadConfig() public {
        UvRouter.V2Venue[] memory v2s = new UvRouter.V2Venue[](0);
        UvRouter.V3Venue[] memory v3s = new UvRouter.V3Venue[](0);
        address[] memory none = new address[](0);
        uint256[] memory noCaps = new uint256[](0);
        vm.expectRevert(UvRouter.BadConfig.selector);
        new UvRouter(address(permit2), address(weth), 101, feeTo, v2s, v3s, none, noCaps, 1, noAero(), noCl());
        vm.expectRevert(UvRouter.BadConfig.selector);
        new UvRouter(address(permit2), address(weth), 5, address(0), v2s, v3s, none, noCaps, 1, noAero(), noCl());
        vm.expectRevert(UvRouter.BadConfig.selector);
        new UvRouter(address(0xdead), address(weth), 5, feeTo, v2s, v3s, none, noCaps, 1, noAero(), noCl());
        vm.expectRevert(UvRouter.BadConfig.selector);
        new UvRouter(address(permit2), address(weth), 5, feeTo, v2s, v3s, new address[](1), noCaps, 1, noAero(), noCl());
        address[] memory dup = new address[](2);
        uint256[] memory dupCaps = new uint256[](2);
        (dup[0], dup[1], dupCaps[0], dupCaps[1]) = (address(A), address(A), 1, 1);
        vm.expectRevert(UvRouter.BadConfig.selector);
        new UvRouter(address(permit2), address(weth), 5, feeTo, v2s, v3s, dup, dupCaps, 1, noAero(), noCl());
        // 100 bps is the ceiling and is allowed.
        new UvRouter(address(permit2), address(weth), 100, feeTo, v2s, v3s, none, noCaps, 1, noAero(), noCl());
    }

    function test_feeAndConfigAreFixed() public view {
        // There is no setter for any of these (see SECURITY.md for the
        // `forge inspect UvRouter methodIdentifiers` surface check).
        assertEq(router.MAX_FEE_BPS(), MAX_FEE);
        assertEq(router.FEE_BPS_CEILING(), 100);
        assertEq(router.FEE_RECIPIENT(), feeTo);
        (uint256 n2, uint256 n3) = router.venueCounts();
        assertEq(n2, 1);
        assertEq(n3, 2);
    }

    // ------------------------------------------------------------------
    // Refunds
    // ------------------------------------------------------------------

    function test_partialV3Fill_refundsUnspentInput() public {
        MiniV3Pool pool = MiniV3Pool(router.poolFor(address(A), v3Hop(0, 500, address(B))));
        pool.setMode(4); // PARTIAL: takes half
        uint256 before = A.balanceOf(alice);
        UvRouter.SwapParams memory p = params1(v3Hop(0, 500, address(B)), 1, alice);
        swapAs(aliceKey, address(A), 1e18, 0, p);
        assertEq(before - A.balanceOf(alice), 1e18 / 2, "only the filled half is spent");
        assertRouterEmpty();
    }

    function test_donatedDust_isPassedOnNotStuck() public {
        A.mint(address(router), 123);
        UvRouter.SwapParams memory p = params1(v3Hop(0, 500, address(B)), 1, alice);
        swapAs(aliceKey, address(A), 1e18, 0, p);
        assertRouterEmpty();
    }

    // ------------------------------------------------------------------
    // Fuzz
    // ------------------------------------------------------------------

    /// Any amount, any fee in [0, 100], any minOut: either the swap reverts
    /// with TooLittleReceived, or alice receives exactly the constant-product
    /// amount less the fee (rounded down), the fee recipient the fee, and
    /// the router keeps nothing.
    function testFuzz_v2_amounts_fees_minOut(uint256 amount, uint256 feeBps, uint256 minOut) public {
        amount = bound(amount, 1e6, 1e25);
        feeBps = bound(feeBps, 0, MAX_FEE);
        (uint256 rA, uint256 rB) = reserves(address(A), address(B));
        uint256 gross = v2Out(amount, rA, rB);
        vm.assume(gross > 0);
        uint256 fee = gross * feeBps / 10_000;
        minOut = bound(minOut, 1, gross);
        UvRouter.SwapParams memory p = params1(v2Hop(address(B)), minOut, alice);
        p.feeBps = feeBps;
        ISignatureTransfer.PermitTransferFrom memory permit = permitFor(address(A), amount, 0);
        bytes memory sig = sign(aliceKey, router, permit, p);
        if (gross - fee < minOut) {
            vm.expectRevert(abi.encodeWithSelector(UvRouter.TooLittleReceived.selector, gross - fee, minOut));
            router.swapWithPermit2(permit, alice, p, sig);
            assertEq(A.balanceOf(alice), 1e25, "nothing spent");
        } else {
            assertEq(router.swapWithPermit2(permit, alice, p, sig), gross - fee);
            assertEq(B.balanceOf(feeTo), fee);
            assertLe(fee * 10_000, gross * MAX_FEE, "fee never above MAX_FEE_BPS");
        }
        assertRouterEmpty();
    }

    function testFuzz_v3_multiHop(uint256 amount, uint8 route) public {
        amount = bound(amount, 1, 1e24);
        UvRouter.SwapParams memory p;
        route %= 3;
        if (route == 0) p = params2(v3Hop(0, 500, address(B)), v3Hop(1, 3000, address(C)), 1, alice);
        else if (route == 1) p = params2(v3Hop(0, 500, address(B)), v2Hop(address(C)), 1, alice);
        else p = params2(v2Hop(address(B)), v3Hop(1, 3000, address(C)), 1, alice);
        ISignatureTransfer.PermitTransferFrom memory permit = permitFor(address(A), amount, 0);
        bytes memory sig = sign(aliceKey, router, permit, p);
        try router.swapWithPermit2(permit, alice, p, sig) returns (uint256 got) {
            assertEq(C.balanceOf(alice), got);
            assertEq(A.balanceOf(alice), 1e25 - amount);
        } catch {
            // Dust amounts round to zero output somewhere: must revert cleanly.
            assertEq(A.balanceOf(alice), 1e25);
        }
        assertRouterEmpty();
    }

    function testFuzz_native_inAndOut(uint256 value) public {
        value = bound(value, 1e9, 1e22); // alice holds 1e24 wei
        UvRouter.SwapParams memory p = params1(v2Hop(address(A)), 1, alice);
        vm.prank(alice);
        uint256 got = router.swapNative{value: value}(p, block.timestamp);
        // And straight back to BNB.
        vm.prank(alice);
        A.approve(address(permit2), type(uint256).max);
        p = params1(v2Hop(address(weth)), 1, alice);
        p.unwrapNative = true;
        uint256 before = alice.balance;
        uint256 back = swapAs(aliceKey, address(A), got, 0, p);
        assertEq(alice.balance - before, back);
        assertLt(back, value, "round trip costs fees");
        assertRouterEmpty();
    }

    // ------------------------------------------------------------------
    // Per-swap fee (signed, bounded by MAX_FEE_BPS)
    // ------------------------------------------------------------------

    /// Any fee above MAX_FEE_BPS is refused before anything moves, on both
    /// paths, even when the payer signed it.
    function testFuzz_feeAboveMax_reverts(uint256 feeBps, bool native) public {
        feeBps = bound(feeBps, MAX_FEE + 1, type(uint256).max);
        if (native) {
            UvRouter.SwapParams memory n = params1(v2Hop(address(A)), 1, alice);
            n.feeBps = feeBps;
            uint256 bnb = alice.balance;
            vm.prank(alice);
            vm.expectRevert(abi.encodeWithSelector(UvRouter.FeeTooHigh.selector, feeBps, MAX_FEE));
            router.swapNative{value: 1e18}(n, block.timestamp);
            assertEq(alice.balance, bnb);
        } else {
            UvRouter.SwapParams memory p = params1(v2Hop(address(B)), 1, alice);
            p.feeBps = feeBps;
            ISignatureTransfer.PermitTransferFrom memory permit = permitFor(address(A), 1e20, 0);
            bytes memory sig = sign(aliceKey, router, permit, p);
            vm.expectRevert(abi.encodeWithSelector(UvRouter.FeeTooHigh.selector, feeBps, MAX_FEE));
            router.swapWithPermit2(permit, alice, p, sig);
            assertEq(A.balanceOf(alice), 1e25);
        }
        assertRouterEmpty();
    }

    /// The fee is part of the signed witness: a submitter who changes it (up
    /// or down, within the cap) gets Permit2's InvalidSigner and nothing
    /// moves; the signed fee is the one charged, exactly.
    function testFuzz_feeIsBoundBySignature(uint256 signedFee, uint256 otherFee, uint256 amount) public {
        signedFee = bound(signedFee, 0, MAX_FEE);
        otherFee = bound(otherFee, 0, MAX_FEE);
        vm.assume(otherFee != signedFee);
        amount = bound(amount, 1e12, 1e22);
        UvRouter.SwapParams memory p = params1(v2Hop(address(B)), 1, alice);
        p.feeBps = signedFee;
        ISignatureTransfer.PermitTransferFrom memory permit = permitFor(address(A), amount, 3);
        bytes memory sig = sign(aliceKey, router, permit, p);
        bytes32 signedWitness = router.witnessHash(p);
        p.feeBps = otherFee;
        assertTrue(router.witnessHash(p) != signedWitness, "the fee is hashed");
        vm.prank(eve);
        vm.expectRevert(abi.encodeWithSignature("InvalidSigner()"));
        router.swapWithPermit2(permit, alice, p, sig);
        assertEq(A.balanceOf(alice), 1e25, "nothing spent");

        p.feeBps = signedFee;
        (uint256 rA, uint256 rB) = reserves(address(A), address(B));
        uint256 gross = v2Out(amount, rA, rB);
        vm.prank(eve);
        uint256 got = router.swapWithPermit2(permit, alice, p, sig);
        assertEq(B.balanceOf(feeTo), gross * signedFee / 10_000, "the signed fee, exactly");
        assertEq(got, gross - gross * signedFee / 10_000);
        assertRouterEmpty();
    }

    /// Native path: the caller passes the fee itself (the API's quoted one);
    /// 0 and MAX_FEE_BPS both work and are charged exactly.
    function testFuzz_nativeFee_isTheCallersArgument(uint256 feeBps, uint256 value) public {
        feeBps = bound(feeBps, 0, MAX_FEE);
        value = bound(value, 1e12, 1e21);
        (uint256 rW, uint256 rA) = reserves(address(weth), address(A));
        uint256 gross = v2Out(value, rW, rA);
        UvRouter.SwapParams memory p = params1(v2Hop(address(A)), 1, bob);
        p.feeBps = feeBps;
        vm.prank(alice);
        uint256 got = router.swapNative{value: value}(p, block.timestamp);
        assertEq(A.balanceOf(feeTo), gross * feeBps / 10_000);
        assertEq(got, gross - gross * feeBps / 10_000);
        assertRouterEmpty();
    }

    /// A-01 with a per-swap fee: a leftover intermediate pays the SIGNED fee,
    /// whatever it is, never a fixed one.
    function testFuzz_intermediateRefund_paysTheSignedFee(uint256 feeBps) public {
        feeBps = bound(feeBps, 0, MAX_FEE);
        MiniV3Pool(router.poolFor(address(B), v3Hop(1, 3000, address(C)))).setMode(4);
        uint256 amount = 1e21;
        (uint256 rA, uint256 rB) = reserves(address(A), address(B));
        uint256 b = v2Out(amount, rA, rB);
        uint256 left = b - b / 2;
        UvRouter.SwapParams memory p = params2(v2Hop(address(B)), v3Hop(1, 3000, address(C)), 1, bob);
        p.feeBps = feeBps;
        uint256 got = swapAs(aliceKey, address(A), amount, 0, p);
        uint256 c = b / 2;
        assertEq(got, c - c * feeBps / 10_000);
        assertEq(B.balanceOf(feeTo), left * feeBps / 10_000);
        assertEq(B.balanceOf(alice), left - left * feeBps / 10_000);
        assertRouterEmpty();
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

    function test_swappedEvent_carriesTheFeeRate() public {
        uint256 amount = 1e21;
        (uint256 rA, uint256 rB) = reserves(address(A), address(B));
        uint256 gross = v2Out(amount, rA, rB);
        UvRouter.SwapParams memory p = params1(v2Hop(address(B)), 1, alice);
        p.feeBps = 30;
        uint256 fee = gross * 30 / 10_000;
        vm.expectEmit(address(router));
        emit Swapped(alice, alice, address(A), address(B), amount, gross - fee, 30, fee);
        swapAs(aliceKey, address(A), amount, 0, p);
    }

    /// Audit C-1: UvRouter must come out of the legacy pipeline, not via-IR.
    /// solc writes settings.viaIR into the metadata only when it is on.
    function test_build_uvRouterIsNotViaIr() public view {
        string memory art = vm.readFile("out/UvRouter.sol/UvRouter.json");
        if (vm.keyExistsJson(art, ".metadata.settings.viaIR")) {
            assertFalse(vm.parseJsonBool(art, ".metadata.settings.viaIR"), "UvRouter built via-IR");
        }
        assertEq(vm.parseJsonString(art, ".metadata.compiler.version"), "0.8.38+commit.1835d247");
    }
}
