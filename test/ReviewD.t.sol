// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {VmSafe} from "forge-std/Vm.sol";
import {ISignatureTransfer} from "permit2/src/interfaces/ISignatureTransfer.sol";
import {UvRouter} from "../src/UvRouter.sol";
import {Local} from "./utils/Local.sol";
import {MockERC20, MiniV3Pool, MiniV2Pair} from "./utils/Mocks.sol";

interface IERC20D {
    function balanceOf(address) external view returns (uint256);
    function allowance(address, address) external view returns (uint256);
    function approve(address, uint256) external returns (bool);
    function transfer(address, uint256) external returns (bool);
    function transferFrom(address, address, uint256) external returns (bool);
}

/// Review D (v1.1 swapWithAllowance), independent tests.
contract ReviewDTest is Local {
    bytes4 constant SEL_TRANSFER = 0xa9059cbb;
    bytes4 constant SEL_TRANSFER_FROM = 0x23b872dd;
    bytes4 constant SEL_BALANCE_OF = 0x70a08231;
    bytes4 constant SEL_GET_RESERVES = 0x0902f1ac;
    bytes4 constant SEL_V2_SWAP = 0x022c0d9f;
    bytes4 constant SEL_V3_SWAP = 0x128acb08;
    bytes4 constant SEL_DEPOSIT = 0xd0e30db0;
    bytes4 constant SEL_WITHDRAW = 0x2e1a7d4d;
    bytes4 constant SEL_PERMIT_WITNESS = bytes4(
        keccak256(
            "permitWitnessTransferFrom(((address,uint256),uint256,uint256),(address,uint256),address,bytes32,string,bytes)"
        )
    );

    function _route(uint256 k, address tokenIn, address recipient) internal view returns (UvRouter.SwapParams memory p) {
        if (tokenIn == address(A)) {
            k = k % 6;
            if (k == 0) p = params1(v2Hop(address(B)), 1, recipient);
            else if (k == 1) p = params1(v3Hop(0, 500, address(B)), 1, recipient);
            else if (k == 2) p = params2(v2Hop(address(B)), v3Hop(1, 3000, address(C)), 1, recipient);
            else if (k == 3) p = params2(v3Hop(0, 500, address(B)), v2Hop(address(C)), 1, recipient);
            else if (k == 4) p = params2(v3Hop(0, 500, address(B)), v3Hop(1, 3000, address(C)), 1, recipient);
            else {
                p = params1(v2Hop(address(weth)), 1, recipient);
                p.unwrapNative = true;
            }
        } else if (tokenIn == address(weth)) {
            k = k % 3;
            if (k == 0) p = params1(v2Hop(address(A)), 1, recipient);
            else if (k == 1) p = params1(v3Hop(0, 2500, address(B)), 1, recipient);
            else p = params2(v3Hop(0, 2500, address(B)), v2Hop(address(C)), 1, recipient);
        } else {
            // tax token: only a V2 pair with B exists.
            k = k % 2;
            if (k == 0) p = params1(v2Hop(address(B)), 1, recipient);
            else p = params2(v2Hop(address(B)), v3Hop(1, 3000, address(C)), 1, recipient);
        }
    }

    // ------------------------------------------------------------------
    // Item 1: every external call the router makes, on every entry point.
    // transferFrom appears once, on swapWithAllowance only, from = caller,
    // to = first stop, amount = amountIn. Nothing outside the fixed selector
    // set is ever called, no delegatecall, no create.
    // ------------------------------------------------------------------

    struct Cx {
        uint8 entry;
        address caller;
        address tokenIn;
        address firstStop;
        uint256 amount;
        bool unwrap;
        address recipient;
    }

    Cx internal cx;

    function _run(UvRouter.SwapParams memory p) internal returns (bool ok) {
        if (cx.entry == 0) {
            vm.prank(alice);
            A.approve(address(router), cx.amount);
            vm.startStateDiffRecording();
            vm.prank(cx.caller);
            try router.swapWithAllowance(cx.tokenIn, cx.amount, p, block.timestamp) {
                ok = true;
            } catch {}
        } else if (cx.entry == 1) {
            ISignatureTransfer.PermitTransferFrom memory permit = permitFor(cx.tokenIn, cx.amount, 7);
            bytes memory sig = sign(aliceKey, router, permit, p);
            cx.caller = eve; // relayed
            vm.startStateDiffRecording();
            vm.prank(eve);
            try router.swapWithPermit2(permit, alice, p, sig) {
                ok = true;
            } catch {}
        } else {
            vm.startStateDiffRecording();
            vm.prank(cx.caller);
            try router.swapNative{value: cx.amount}(p, block.timestamp) {
                ok = true;
            } catch {}
        }
    }

    function testFuzz_D1_routerCallSurface(uint8 entry, uint8 route, uint256 amount, uint8 stall, bool toOther) public {
        amount = bound(amount, 1e15, 1e20); // large enough for a non-zero 6-decimals output
        entry = entry % 3;
        if (stall % 3 == 1) MiniV3Pool(router.poolFor(address(A), v3Hop(0, 500, address(B)))).setMode(4);
        if (stall % 3 == 2) MiniV3Pool(router.poolFor(address(B), v3Hop(1, 3000, address(C)))).setMode(4);
        // Standing unlimited approval of bob (bystander) to the router; Permit2 from setUp.
        vm.prank(bob);
        A.approve(address(router), type(uint256).max);
        uint256 bobBefore = A.balanceOf(bob);

        address tokenIn = entry == 2 ? address(weth) : address(A);
        UvRouter.SwapParams memory p = _route(route, tokenIn, toOther ? eve : alice);
        cx = Cx({
            entry: entry,
            caller: alice,
            tokenIn: tokenIn,
            firstStop: p.hops[0].kind == 0 ? router.poolFor(tokenIn, p.hops[0]) : address(router),
            amount: amount,
            unwrap: p.unwrapNative,
            recipient: p.recipient
        });
        bool ok = _run(p);
        (uint256 calls, uint256 pulls) = _checkAccesses(vm.stopAndReturnStateDiff());
        assertGt(calls, 0, "probe saw the router's calls");
        assertEq(pulls, entry == 0 ? 1 : 0, "one pull on the allowance path, none elsewhere");
        assertTrue(ok, "swap ran");
        assertEq(A.balanceOf(bob), bobBefore, "bystander untouched");
        assertEq(A.allowance(bob, address(router)), type(uint256).max);
        assertRouterEmpty();
    }

    function _checkAccesses(VmSafe.AccountAccess[] memory acc) internal view returns (uint256 calls, uint256 pulls) {
        for (uint256 i; i < acc.length; ++i) {
            if (acc[i].accessor != address(router)) continue;
            VmSafe.AccountAccessKind k = acc[i].kind;
            if (
                k == VmSafe.AccountAccessKind.Resume || k == VmSafe.AccountAccessKind.Balance
                    || k == VmSafe.AccountAccessKind.Extcodesize || k == VmSafe.AccountAccessKind.Extcodehash
                    || k == VmSafe.AccountAccessKind.Extcodecopy
            ) continue;
            assertTrue(
                k == VmSafe.AccountAccessKind.Call || k == VmSafe.AccountAccessKind.StaticCall, "only call/staticcall"
            );
            calls++;
            bytes memory d = acc[i].data;
            if (d.length == 0) {
                assertTrue(cx.unwrap && acc[i].account == cx.recipient, "empty call only to the recipient");
                continue;
            }
            bytes4 sel = bytes4(d);
            if (sel == SEL_TRANSFER_FROM) {
                pulls++;
                (address from, address to, uint256 amt) = abi.decode(_tail(d), (address, address, uint256));
                assertEq(cx.entry, 0, "transferFrom only on swapWithAllowance");
                assertEq(from, cx.caller, "from is msg.sender");
                assertEq(to, cx.firstStop, "to is the first stop");
                assertEq(amt, cx.amount, "exact amount");
                assertEq(acc[i].account, cx.tokenIn, "on tokenIn");
            } else if (sel == SEL_PERMIT_WITNESS) {
                assertEq(cx.entry, 1);
                assertEq(acc[i].account, address(permit2));
            } else {
                assertTrue(
                    sel == SEL_TRANSFER || sel == SEL_BALANCE_OF || sel == SEL_GET_RESERVES || sel == SEL_V2_SWAP
                        || sel == SEL_V3_SWAP || sel == SEL_DEPOSIT || sel == SEL_WITHDRAW,
                    "selector outside the fixed set"
                );
                assertTrue(acc[i].account != address(permit2), "permit2 only via permitWitnessTransferFrom");
            }
        }
    }

    function _tail(bytes memory d) internal pure returns (bytes memory t) {
        t = new bytes(d.length - 4);
        for (uint256 i; i < t.length; ++i) {
            t[i] = d[i + 4];
        }
    }

    // ------------------------------------------------------------------
    // Item 1: a malicious tokenIn (lying transferFrom/balanceOf, re-entering
    // from every token call) against a victim's standing approvals.
    // ------------------------------------------------------------------

    function _evilWorld() internal returns (EvilToken e, UvRouter.SwapParams memory inner) {
        e = new EvilToken();
        // Alice: unlimited ERC-20 approval to the router, to Permit2 (setUp), and a
        // Permit2 AllowanceTransfer approval for the router.
        vm.startPrank(alice);
        A.approve(address(router), type(uint256).max);
        (bool ok,) = address(permit2).call(
            abi.encodeWithSignature(
                "approve(address,address,uint160,uint48)", address(A), address(router), type(uint160).max, type(uint48).max
            )
        );
        assertTrue(ok);
        vm.stopPrank();
        // Eve's own pools for the evil token, funded by Eve.
        A.mint(eve, 3e18);
        address pair = v2.createPair(address(e), address(A));
        e.mint(pair, 1e24);
        vm.prank(eve);
        A.transfer(pair, 1e18);
        MiniV2Pair(pair).sync();
        address pool = v3p.deploy(address(e), address(A), 500, 1, 1);
        e.mint(pool, 1e26);
        vm.prank(eve);
        A.transfer(pool, 1e18);
        e.mint(eve, 1e24);

        inner = params1(v2Hop(address(B)), 1, eve);
        ISignatureTransfer.PermitTransferFrom memory permit = permitFor(address(A), 1e18, 99);
        e.addPayload(address(A), abi.encodeCall(IERC20D.transferFrom, (alice, eve, 1e18)));
        e.addPayload(address(router), abi.encodeCall(UvRouter.swapWithAllowance, (address(A), 1e18, inner, block.timestamp)));
        e.addPayload(
            address(router), abi.encodeCall(UvRouter.swapWithAllowance, (address(e), 1e18, inner, block.timestamp))
        );
        e.addPayload(address(router), abi.encodeCall(UvRouter.swapNative, (params1(v2Hop(address(A)), 1, eve), block.timestamp)));
        e.addPayload(address(router), abi.encodeCall(UvRouter.swapWithPermit2, (permit, alice, inner, new bytes(65))));
        e.addPayload(address(router), abi.encodeCall(UvRouter.pancakeV3SwapCallback, (int256(1e18), int256(0), "")));
        e.addPayload(address(router), abi.encodeCall(UvRouter.pancakeV3SwapCallback, (int256(0), int256(1e18), "")));
        e.addPayload(address(router), abi.encodeCall(UvRouter.uniswapV3SwapCallback, (int256(1e18), int256(1), "")));
        e.addPayload(
            address(permit2),
            abi.encodeWithSignature(
                "transferFrom(address,address,uint160,address)", alice, eve, uint160(1e18), address(A)
            )
        );
        // The router "as a token": make it call transferFrom on itself / on A through no path we know of.
        e.addPayload(address(router), abi.encodeCall(IERC20D.transferFrom, (alice, eve, 1e18)));
        e.addPayload(address(router), abi.encodeCall(IERC20D.transfer, (eve, 1e18)));
    }

    function _honestA() internal view returns (uint256 s) {
        s = A.balanceOf(alice) + A.balanceOf(bob) + A.balanceOf(v2.getPair(address(A), address(B)))
            + A.balanceOf(v2.getPair(address(A), address(weth)))
            + A.balanceOf(router.poolFor(address(A), v3Hop(0, 500, address(B))));
    }

    /// Eve calls with her evil token as tokenIn: every lie mode, V2 and V3
    /// first hop. No payload succeeds, no honest holder of A loses a wei,
    /// Alice's allowances stand.
    function testFuzz_D2_evilTokenIn_cannotReachStandingApprovals(uint8 lieMode, bool v3First, bool moves, uint256 amount)
        public
    {
        (EvilToken e,) = _evilWorld();
        amount = bound(amount, 1, 1e24);
        e.setLie(lieMode % 4, address(router), v3First ? router.poolFor(address(e), v3Hop(0, 500, address(A))) : v2.getPair(address(e), address(A)));
        e.setMoves(moves);
        uint256 honest = _honestA();
        uint256 aliceA = A.balanceOf(alice);
        UvRouter.SwapParams memory p =
            params1(v3First ? v3Hop(0, 500, address(A)) : v2Hop(address(A)), 1, eve);
        vm.prank(eve);
        try router.swapWithAllowance(address(e), amount, p, block.timestamp) {} catch {}
        assertEq(e.successes(), 0, "a payload went through");
        assertEq(A.balanceOf(alice), aliceA, "alice lost A");
        assertEq(_honestA(), honest, "honest A moved");
        assertEq(A.allowance(alice, address(router)), type(uint256).max);
        assertEq(A.balanceOf(address(router)), 0, "A left in the router");
        // Eve cannot end with more A than she and her own pools started with (3e18 in all).
        assertLe(A.balanceOf(eve), 3e18, "eve gained A from somewhere");
    }

    /// Alice's own swap into the evil token (as output, V2 and V3): the
    /// token re-enters from every transfer with her standing approval. She
    /// pays exactly amountIn.
    function testFuzz_D2_evilTokenOut_victimPaysOnlyAmountIn(bool v3, uint256 amount) public {
        (EvilToken e,) = _evilWorld();
        amount = bound(amount, 1e6, 5e17);
        e.setMoves(true);
        uint256 aliceA = A.balanceOf(alice);
        UvRouter.SwapParams memory p = params1(v3 ? v3Hop(0, 500, address(e)) : v2Hop(address(e)), 1, alice);
        vm.prank(alice);
        router.swapWithAllowance(address(A), amount, p, block.timestamp);
        assertGt(e.fired(), 0, "the hook ran");
        assertEq(e.successes(), 0, "a payload went through");
        assertEq(aliceA - A.balanceOf(alice), amount, "alice paid exactly amountIn");
        assertEq(A.balanceOf(address(router)), 0);
    }

    /// With the BSC shape (OTHER_TOKEN_CAP = 0) an unlisted tokenIn is refused
    /// before any external call, so a malicious tokenIn never runs there.
    function test_D2_unlistedTokenIn_refusedBeforeAnyCall() public {
        (EvilToken e,) = _evilWorld();
        address[] memory toks = new address[](1);
        uint256[] memory caps = new uint256[](1);
        (toks[0], caps[0]) = (address(A), 1e20);
        router = deployRouter(MAX_FEE, toks, caps, 0);
        UvRouter.SwapParams memory p = params1(v2Hop(address(A)), 1, eve);
        vm.startStateDiffRecording();
        vm.prank(eve);
        try router.swapWithAllowance(address(e), 1, p, block.timestamp) {
            fail();
        } catch (bytes memory err) {
            assertEq(err, abi.encodeWithSelector(UvRouter.OverCap.selector, 1, 0));
        }
        VmSafe.AccountAccess[] memory acc = vm.stopAndReturnStateDiff();
        for (uint256 i; i < acc.length; ++i) {
            assertTrue(acc[i].accessor != address(router), "the router touched another account before refusing");
        }
    }

    // ------------------------------------------------------------------
    // Item 1: integrator contracts with a standing unlimited approval.
    // ------------------------------------------------------------------

    /// A stranger calling the router directly cannot spend an integrator's
    /// standing unlimited approval or its stuck balance.
    function test_D3_strangerCannotSpendIntegratorApproval() public {
        GenericAgg agg = new GenericAgg();
        A.mint(address(agg), 5e18); // stuck balance
        vm.prank(address(agg));
        A.approve(address(router), type(uint256).max);
        UvRouter.SwapParams memory p = params1(v2Hop(address(B)), 1, eve);
        vm.prank(eve);
        vm.expectRevert(abi.encodeWithSelector(UvRouter.TransferFailed.selector, address(A)));
        router.swapWithAllowance(address(A), 5e18, p, block.timestamp);
        assertEq(A.balanceOf(address(agg)), 5e18);
    }

    /// Characterisation, not a UvRouter bug: an integrator that max-approves
    /// and forwards caller-chosen calldata lets a caller spend the
    /// integrator's own stray balance (amountIn in the calldata is larger
    /// than what the caller deposited). Same as for any DEX it approves.
    function test_D3_genericCallIntegrator_ownStrayBalanceIsSpendable() public {
        GenericAgg agg = new GenericAgg();
        A.mint(address(agg), 5e18); // stuck balance
        A.mint(eve, 1);
        vm.startPrank(eve);
        A.approve(address(agg), 1);
        UvRouter.SwapParams memory p = params1(v2Hop(address(B)), 1, eve);
        agg.exec(
            address(A),
            1,
            address(router),
            abi.encodeCall(UvRouter.swapWithAllowance, (address(A), 5e18 + 1, p, block.timestamp))
        );
        vm.stopPrank();
        assertEq(A.balanceOf(address(agg)), 0, "the integrator's stray balance was swapped to eve");
        assertGt(B.balanceOf(eve), 0);
    }

    /// Refunds on the allowance path go to msg.sender (the integrator), not
    /// to the end user or the recipient: unspent input and the intermediate.
    function test_D3_refundsLandAtTheIntegrator() public {
        GenericAgg agg = new GenericAgg();
        MiniV3Pool(router.poolFor(address(B), v3Hop(1, 3000, address(C)))).setMode(4); // half fill on hop 2
        vm.startPrank(alice);
        A.approve(address(agg), 1e18);
        UvRouter.SwapParams memory p = params2(v2Hop(address(B)), v3Hop(1, 3000, address(C)), 1, alice);
        agg.exec(
            address(A), 1e18, address(router), abi.encodeCall(UvRouter.swapWithAllowance, (address(A), 1e18, p, block.timestamp))
        );
        vm.stopPrank();
        assertGt(B.balanceOf(address(agg)), 0, "intermediate refund sits in the integrator");
        assertEq(B.balanceOf(alice), 0);
        assertRouterEmpty();
    }

    // ------------------------------------------------------------------
    // Items 2 and 3: the allowance path equals the Permit2 path in every
    // balance, return value and revert, for the same swap from the same
    // state. So every v1.0 rule (fee, minOut after fee, A-01, B-1, refunds)
    // carries over; the paths differ only in how the input is pulled.
    // ------------------------------------------------------------------

    function _balances(address tokenIn) internal view returns (uint256[] memory b) {
        address[5] memory toks = [address(A), address(B), address(C), address(weth), address(tax)];
        address[5] memory who = [alice, bob, feeTo, address(router), eve];
        b = new uint256[](5 * 5 + 5 + 1);
        uint256 n;
        for (uint256 i; i < 5; ++i) {
            for (uint256 j; j < 5; ++j) {
                b[n++] = IERC20D(toks[i]).balanceOf(who[j]);
            }
        }
        for (uint256 j; j < 5; ++j) {
            b[n++] = who[j].balance;
        }
        b[n] = IERC20D(tokenIn).balanceOf(router.poolFor(tokenIn, v2Hop(address(B))));
    }

    struct Res {
        bool ok;
        uint256 got;
        bytes32 err;
        bytes32 bal;
    }

    function _viaPermit2(address tokenIn, uint256 amount, UvRouter.SwapParams memory p) internal returns (Res memory r) {
        ISignatureTransfer.PermitTransferFrom memory permit = permitFor(tokenIn, amount, 1);
        bytes memory sig = sign(aliceKey, router, permit, p);
        vm.prank(eve); // relayed
        try router.swapWithPermit2(permit, alice, p, sig) returns (uint256 g) {
            (r.ok, r.got) = (true, g);
        } catch (bytes memory e) {
            r.err = keccak256(e);
        }
        r.bal = keccak256(abi.encode(_balances(tokenIn)));
    }

    function _viaAllowance(address tokenIn, uint256 amount, UvRouter.SwapParams memory p) internal returns (Res memory r) {
        vm.prank(alice);
        IERC20D(tokenIn).approve(address(router), amount);
        vm.prank(alice);
        try router.swapWithAllowance(tokenIn, amount, p, block.timestamp) returns (uint256 g) {
            (r.ok, r.got) = (true, g);
        } catch (bytes memory e) {
            r.err = keccak256(e);
        }
        r.bal = keccak256(abi.encode(_balances(tokenIn)));
    }

    uint256 public d4Ran;

    function testFuzz_D4_allowancePathEqualsPermit2Path(
        uint256 amount,
        uint8 route,
        uint8 stall,
        uint256 feeBps,
        bool toBob,
        bool taxIn,
        uint8 minMode
    ) public {
        amount = bound(amount, 1e9, 1e21);
        feeBps = bound(feeBps, 0, MAX_FEE + 1); // MAX_FEE + 1: both refuse
        if (stall % 3 == 1) MiniV3Pool(router.poolFor(address(A), v3Hop(0, 500, address(B)))).setMode(4);
        if (stall % 3 == 2) MiniV3Pool(router.poolFor(address(B), v3Hop(1, 3000, address(C)))).setMode(4);
        address tokenIn = taxIn ? address(tax) : address(A);
        UvRouter.SwapParams memory p = _route(route, tokenIn, toBob ? bob : alice);
        p.feeBps = feeBps;

        // Learn the output with minOut = 1, on the Permit2 path.
        uint256 snap = vm.snapshotState();
        uint256 got0 = _viaPermit2(tokenIn, amount, p).got;
        vm.revertToState(snap);
        if (minMode % 3 == 1 && got0 > 0) p.minOut = got0; // exactly the output: passes
        if (minMode % 3 == 2) p.minOut = got0 + 1; // one more: refused

        snap = vm.snapshotState();
        Res memory r1 = _viaPermit2(tokenIn, amount, p);
        vm.revertToState(snap);
        Res memory r2 = _viaAllowance(tokenIn, amount, p);

        assertEq(r1.ok, r2.ok, "one path ran, the other did not");
        assertEq(r1.got, r2.got, "received differs");
        assertEq(r1.err, r2.err, "revert data differs");
        assertEq(r1.bal, r2.bal, "balances differ");
        if (r2.ok) {
            assertEq(IERC20D(tokenIn).allowance(alice, address(router)), 0, "exact pull");
            assertGe(r2.got, p.minOut);
            assertTrue(minMode % 3 != 2, "minOut = output + 1 passed");
        } else {
            assertEq(IERC20D(tokenIn).balanceOf(alice), 1e25, "a refused swap took input");
        }
        if (feeBps > MAX_FEE) assertFalse(r2.ok);
        if (minMode % 3 == 1 && got0 > 0 && feeBps <= MAX_FEE) assertTrue(r2.ok, "minOut = output refused");
        assertRouterEmpty();
    }

    // ------------------------------------------------------------------
    // Item 2: odd input tokens.
    // ------------------------------------------------------------------

    /// transferFrom returns true and moves nothing: nothing to swap, the
    /// call reverts (V2 and V3 first hop). With stray tokenIn in the router
    /// only that same (lying) token is swapped: A-02, not a new loss.
    function test_D5_transferFromThatMovesNothing() public {
        EvilToken e = new EvilToken();
        e.setMoves(false);
        address pair = v2.createPair(address(e), address(B));
        e.mint(pair, 1e24);
        B.mint(pair, 1e24);
        MiniV2Pair(pair).sync();
        address pool = v3p.deploy(address(e), address(B), 500, 1, 1);
        e.mint(pool, 1e24);
        B.mint(pool, 1e24);
        // A stray honest balance in the router must not be reachable this way.
        B.mint(address(router), 7e18);
        uint256 poolsB = B.balanceOf(pair) + B.balanceOf(pool);
        vm.startPrank(eve);
        vm.expectRevert(UvRouter.NoOutput.selector);
        router.swapWithAllowance(address(e), 1e18, params1(v2Hop(address(B)), 1, eve), block.timestamp);
        vm.expectRevert(UvRouter.NoOutput.selector);
        router.swapWithAllowance(address(e), 1e18, params1(v3Hop(0, 500, address(B)), 1, eve), block.timestamp);
        vm.stopPrank();
        assertEq(B.balanceOf(pair) + B.balanceOf(pool), poolsB);
        assertEq(B.balanceOf(address(router)), 7e18);
    }

    /// An input token with a sender hook (ERC-777 style) whose holder is a
    /// contract: from inside the hook the caller front-runs its own swap on
    /// the first pair and re-enters. Re-entry is refused, and minOut is
    /// still checked on what the recipient got.
    function test_D5_senderHookToken_minOutAndLockHold() public {
        SenderHookToken t = new SenderHookToken();
        address pair = seedV2(address(t), address(B), 1e24, 1e24);
        HookedCaller c = new HookedCaller(router, t, MiniV2Pair(pair), B);
        t.mint(address(c), 2e21);
        uint256 honestOut = v2Out(1e21, 1e24, 1e24);
        uint256 min = honestOut - honestOut * FEE_BPS / 10_000;
        UvRouter.SwapParams memory p = params1(v2Hop(address(B)), min, bob);
        // Without the front-run the swap delivers exactly `min`.
        uint256 snap = vm.snapshotState();
        c.go(1e21, p, false);
        assertEq(B.balanceOf(bob), min);
        assertEq(c.reentryRefused(), true);
        vm.revertToState(snap);
        // With it, the output is lower and the whole call reverts.
        vm.expectPartialRevert(UvRouter.TooLittleReceived.selector);
        c.go(1e21, p, true);
        assertEq(B.balanceOf(bob), 0);
    }

    /// Deadline boundary and independence from who the recipient is.
    function testFuzz_D6_deadline(uint256 nowTs, uint256 deadline) public {
        nowTs = bound(nowTs, 1, type(uint64).max);
        vm.warp(nowTs);
        vm.prank(alice);
        A.approve(address(router), 1e18);
        UvRouter.SwapParams memory p = params1(v2Hop(address(B)), 1, alice);
        vm.prank(alice);
        if (deadline < nowTs) vm.expectRevert(UvRouter.Expired.selector);
        router.swapWithAllowance(address(A), 1e18, p, deadline);
    }
}

/// Fully attacker-controlled ERC-20: every transfer/transferFrom fires a
/// list of payloads (counting any that succeed), may move nothing, and may
/// lie in balanceOf.
contract EvilToken {
    mapping(address => uint256) public bal;
    address[] internal targets;
    bytes[] internal payloads;
    uint256 public successes;
    uint256 public fired;
    bool public moves = true;
    uint8 public lie; // 0 none, 1 router huge, 2 pool huge, 3 router zero
    address internal lieRouter;
    address internal liePool;
    bool internal busy;

    function mint(address to, uint256 a) external {
        bal[to] += a;
    }

    function setMoves(bool m) external {
        moves = m;
    }

    function setLie(uint8 l, address r, address p) external {
        (lie, lieRouter, liePool) = (l, r, p);
    }

    function addPayload(address t, bytes calldata d) external {
        targets.push(t);
        payloads.push(d);
    }

    function balanceOf(address who) external view returns (uint256) {
        if (lie == 1 && who == lieRouter) return 1e30;
        if (lie == 2 && who == liePool) return bal[who] + 1e30;
        if (lie == 3 && who == lieRouter) return 0;
        return bal[who];
    }

    function transfer(address to, uint256 a) external returns (bool) {
        _attack();
        _move(msg.sender, to, a);
        return true;
    }

    function transferFrom(address f, address to, uint256 a) external returns (bool) {
        _attack();
        _move(f, to, a);
        return true;
    }

    function _move(address f, address to, uint256 a) internal {
        if (!moves) return;
        if (a > bal[f]) a = bal[f];
        bal[f] -= a;
        bal[to] += a;
    }

    function _attack() internal {
        if (busy) return;
        busy = true;
        fired++;
        for (uint256 i; i < targets.length; ++i) {
            (bool ok,) = targets[i].call(payloads[i]);
            if (ok) successes++;
        }
        busy = false;
    }
}

/// Max-approves the target and forwards caller-chosen calldata, as a
/// generic-call aggregator does.
contract GenericAgg {
    function exec(address token, uint256 amount, address target, bytes calldata data) external {
        IERC20D(token).transferFrom(msg.sender, address(this), amount);
        if (IERC20D(token).allowance(address(this), target) < amount) IERC20D(token).approve(target, type(uint256).max);
        (bool ok, bytes memory ret) = target.call(data);
        if (!ok) {
            assembly {
                revert(add(ret, 32), mload(ret))
            }
        }
    }
}

interface ISenderHook {
    function tokensToSend(address to, uint256 amount) external;
}

/// ERC-20 that calls `from.tokensToSend` before moving balances, when
/// `from` is a contract.
contract SenderHookToken is MockERC20 {
    constructor() MockERC20("H777", 18) {}

    function transferFrom(address from, address to, uint256 amount) public override returns (bool) {
        if (from.code.length != 0 && msg.sender != from) ISenderHook(from).tokensToSend(to, amount);
        return super.transferFrom(from, to, amount);
    }
}

contract HookedCaller is ISenderHook {
    UvRouter immutable r;
    SenderHookToken immutable t;
    MiniV2Pair immutable pair;
    MockERC20 immutable out;
    bool frontRun;
    bool public reentryRefused;
    UvRouter.SwapParams internal saved;

    constructor(UvRouter r_, SenderHookToken t_, MiniV2Pair pair_, MockERC20 out_) {
        (r, t, pair, out) = (r_, t_, pair_, out_);
    }

    function go(uint256 amount, UvRouter.SwapParams calldata p, bool fr) external {
        frontRun = fr;
        saved = p;
        t.approve(address(r), type(uint256).max);
        r.swapWithAllowance(address(t), amount, p, block.timestamp);
    }

    function tokensToSend(address, uint256 amount) external {
        try r.swapWithAllowance(address(t), amount, saved, block.timestamp) {}
        catch (bytes memory e) {
            reentryRefused = bytes4(e) == UvRouter.Reentrancy.selector;
        }
        if (frontRun) {
            // Sell 1e20 of the token into the pair first, moving the price.
            t.transfer(address(pair), 1e20);
            (uint112 r0, uint112 r1,) = pair.getReserves();
            bool tIs0 = address(t) < address(out);
            (uint256 rIn, uint256 rOut) = tIs0 ? (uint256(r0), uint256(r1)) : (uint256(r1), uint256(r0));
            uint256 x = 1e20 * 9975;
            uint256 o = x * rOut / (rIn * 10_000 + x);
            pair.swap(tIs0 ? 0 : o, tIs0 ? o : 0, address(this), "");
        }
    }
}
