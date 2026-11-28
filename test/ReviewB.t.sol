// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {ISignatureTransfer} from "permit2/src/interfaces/ISignatureTransfer.sol";
import {UvRouter} from "../src/UvRouter.sol";
import {Local} from "./utils/Local.sol";
import {MockERC20, HookToken, MiniV2Pair, MiniV3Pool, MiniV3Deployer, TaxToken} from "./utils/Mocks.sol";

/// Recipient that forwards any BNB it gets to `sink` (so its balance never rises).
contract ForwardingRecipient {
    address payable public sink;

    constructor(address payable s) {
        sink = s;
    }

    receive() external payable {
        sink.transfer(msg.value);
    }
}

/// Recipient that re-enters the router when paid in BNB.
contract ReenteringRecipient {
    UvRouter public router;
    bytes public data;
    bool public tried;
    bool public ok;
    bytes public ret;

    constructor(UvRouter r) {
        router = r;
    }

    function arm(bytes calldata d) external payable {
        data = d;
    }

    receive() external payable {
        if (!tried) {
            tried = true;
            (ok, ret) = address(router).call{value: 0}(data);
        }
    }
}

/// Positive-rebase token: every transfer raises every balance by 0.1%
/// (shares x index), like the reflection/rebase tokens common on BSC.
contract RebaseToken {
    mapping(address => uint256) public shares;
    mapping(address => mapping(address => uint256)) public allowance;
    uint256 public index = 1e18;
    uint8 public constant decimals = 18;

    function balanceOf(address a) public view returns (uint256) {
        return shares[a] * index / 1e18;
    }

    function mint(address to, uint256 amt) external {
        shares[to] += amt * 1e18 / index;
    }

    function approve(address s, uint256 a) external returns (bool) {
        allowance[msg.sender][s] = a;
        return true;
    }

    function transfer(address to, uint256 a) external returns (bool) {
        _move(msg.sender, to, a);
        return true;
    }

    function transferFrom(address f, address to, uint256 a) external returns (bool) {
        if (allowance[f][msg.sender] != type(uint256).max) allowance[f][msg.sender] -= a;
        _move(f, to, a);
        return true;
    }

    function _move(address f, address to, uint256 a) internal {
        uint256 sh = (a * 1e18 + index - 1) / index;
        shares[f] -= sh;
        shares[to] += a * 1e18 / index;
        index = index * 1001 / 1000;
    }
}

/// Review B: one test per security property, ported from the
/// reviewer's suite. B-1 is fixed; its test now asserts the fix.
contract ReviewBTest is Local {
    bytes4 internal constant INVALID_SIGNER = bytes4(keccak256("InvalidSigner()"));
    bytes4 internal constant INVALID_NONCE = bytes4(keccak256("InvalidNonce()"));

    // =====================================================================
    // P1: a signature executes exactly what was signed, once
    // =====================================================================

    function _signed4()
        internal
        view
        returns (ISignatureTransfer.PermitTransferFrom memory permit, UvRouter.SwapParams memory p, bytes memory sig)
    {
        // A (V2) -> B (V3 pancake) -> C (V3 uni) : 3 hops covering every kind/venue.
        p.hops = new UvRouter.Hop[](3);
        p.hops[0] = v2Hop(address(weth)); // A -> WETH (V2)
        p.hops[1] = v3Hop(0, 2500, address(B)); // WETH -> B (pancake V3)
        p.hops[2] = v3Hop(1, 3000, address(C)); // B -> C (uniswap V3)
        p.tokenOut = address(C);
        p.minOut = 1;
        p.recipient = alice;
        p.feeBps = FEE_BPS;
        permit = permitFor(address(A), 1e20, 7);
        sig = sign(aliceKey, router, permit, p);
    }

    /// Fuzz: change any single signed field (13 of them) and the swap never
    /// executes; alice keeps her tokens; then the unchanged call works once.
    function testFuzz_B_p1_anyFieldChange_rejected(uint8 which, uint256 salt) public {
        (ISignatureTransfer.PermitTransferFrom memory permit, UvRouter.SwapParams memory p, bytes memory sig) =
            _signed4();
        ISignatureTransfer.PermitTransferFrom memory permit2_ = permitFor(address(A), 1e20, 7);
        UvRouter.SwapParams memory q;
        (q.tokenOut, q.minOut, q.recipient, q.unwrapNative, q.feeBps) =
            (p.tokenOut, p.minOut, p.recipient, p.unwrapNative, p.feeBps);
        address owner = alice;
        which = which % 15;
        // deep copy so the mutation does not alias p
        q.hops = new UvRouter.Hop[](p.hops.length);
        for (uint256 i; i < p.hops.length; ++i) {
            UvRouter.Hop memory x = p.hops[i];
            q.hops[i] = hop(x.kind, x.venue, x.fee, x.tokenOut);
        }
        if (which == 0) q.tokenOut = address(B);
        else if (which == 1) q.minOut = p.minOut + 1 + (salt % 1e18);
        else if (which == 2) q.recipient = eve;
        else if (which == 3) q.unwrapNative = true;
        else if (which == 4) q.hops[1].kind = 0;
        else if (which == 5) q.hops[2].venue = 0;
        else if (which == 6) q.hops[1].fee = 500;
        else if (which == 7) q.hops[0].tokenOut = address(B);
        else if (which == 8) {
            UvRouter.Hop[] memory two = new UvRouter.Hop[](2);
            two[0] = v3Hop(0, 500, address(B));
            two[1] = q.hops[2];
            q.hops = two;
        } else if (which == 9) permit2_.permitted.amount = permit.permitted.amount + 1;
        else if (which == 10) permit2_.permitted.token = address(B);
        else if (which == 11) permit2_.nonce = permit.nonce + 1;
        else if (which == 12) permit2_.deadline = permit.deadline + 1;
        else if (which == 13) owner = bob;
        else q.feeBps = salt % 2 == 0 ? 0 : p.feeBps + 1 + (salt % 40); // the fee, down or up (<= MAX)
        uint256 aBefore = A.balanceOf(alice);
        vm.prank(eve);
        (bool ok,) = address(router).call(abi.encodeCall(UvRouter.swapWithPermit2, (permit2_, owner, q, sig)));
        assertFalse(ok, "mutated call executed");
        assertEq(A.balanceOf(alice), aBefore);
        // The signed call still works, exactly once, for anyone who submits it.
        vm.prank(eve);
        uint256 got = router.swapWithPermit2(permit, alice, p, sig);
        assertGt(got, 0);
        assertEq(C.balanceOf(alice), got);
        vm.expectRevert(INVALID_NONCE);
        router.swapWithPermit2(permit, alice, p, sig);
        assertRouterEmpty();
    }

    /// Calldata with dirty high bits in a signed small-type field (hop kind,
    /// unwrap bool, recipient address) is rejected by the ABI decoder; it
    /// cannot hash one way and execute another.
    function test_B_p1_dirtyCalldataBits_rejected() public {
        (ISignatureTransfer.PermitTransferFrom memory permit, UvRouter.SwapParams memory p, bytes memory sig) =
            _signed4();
        bytes memory cd = abi.encodeCall(UvRouter.swapWithPermit2, (permit, alice, p, sig));
        // head: permit(4) owner(1) off_p(1) off_sig(1) = 7 words; p: tokenOut minOut recipient unwrap feeBps off_hops = 6; hops len = 1
        uint256 pBase = 4 + 32 * 7;
        uint256[3] memory wordsToDirty = [uint256(pBase + 32 * 2), pBase + 32 * 3, pBase + 32 * 7]; // recipient, unwrap, hops[0].kind
        for (uint256 k; k < 3; ++k) {
            bytes memory d = bytes.concat(cd);
            d[wordsToDirty[k]] = 0x01; // top byte
            (bool ok,) = address(router).call(d);
            assertFalse(ok, "dirty bits accepted");
        }
        // Sanity: the clean calldata does execute.
        (bool ok2,) = address(router).call(cd);
        assertTrue(ok2);
    }

    /// The contract's witness hash equals a by-hand EIP-712 encoding.
    function testFuzz_B_p1_witnessHash_matchesManual(
        address tokenOut,
        uint256 minOut,
        address rcpt,
        bool un,
        uint24 fee,
        uint256 feeBps
    ) public view {
        UvRouter.SwapParams memory p;
        p.tokenOut = tokenOut;
        p.minOut = minOut;
        p.recipient = rcpt;
        p.unwrapNative = un;
        p.feeBps = feeBps;
        p.hops = new UvRouter.Hop[](2);
        p.hops[0] = hop(1, 3, fee, address(0xBEEF));
        p.hops[1] = hop(0, 255, 0, tokenOut);
        // Fix round (A-06): the hops are a typed EIP-712 array, so the hash
        // of the `Hop[]` member is keccak256 of the concatenated hashStruct(Hop).
        bytes32 hth = keccak256("Hop(uint8 kind,uint8 venue,uint24 fee,address tokenOut)");
        bytes32 hopsHash = keccak256(
            bytes.concat(
                keccak256(abi.encode(hth, uint8(1), uint8(3), fee, address(0xBEEF))),
                keccak256(abi.encode(hth, uint8(0), uint8(255), uint24(0), tokenOut))
            )
        );
        bytes32 th = keccak256(
            "Swap(address tokenOut,uint256 minOut,address recipient,bool unwrapNative,uint256 feeBps,Hop[] hops)Hop(uint8 kind,uint8 venue,uint24 fee,address tokenOut)"
        );
        assertEq(router.witnessHash(p), keccak256(abi.encode(th, tokenOut, minOut, rcpt, un, feeBps, hopsHash)));
        assertEq(router.WITNESS_TYPEHASH(), th);
        assertEq(router.HOP_TYPEHASH(), hth);
    }

    // =====================================================================
    // P2: only derived pools; callback pays only the current pool, once, <= owed
    // =====================================================================

    /// While a V3 swap is live (_expectedPool set), the output token's
    /// transfer hook tries both callbacks: refused; the swap pays the pool exactly.
    function test_B_p2_spoofedCallbackDuringLiveSwap_refused() public {
        HookToken h = new HookToken();
        MiniV3Pool pool = MiniV3Pool(seedV3H(address(h)));
        h.setHook(address(router), abi.encodeCall(UvRouter.pancakeV3SwapCallback, (int256(1e18), int256(1e18), "")), address(pool));
        uint256 poolA = A.balanceOf(address(pool));
        uint256 got = swapAs(aliceKey, address(A), 1e18, 0, params1(v3Hop(0, 100, address(h)), 1, alice));
        assertFalse(h.hookResult());
        assertEq(h.hookReturn(), abi.encodeWithSelector(UvRouter.UnauthorizedCallback.selector));
        assertEq(A.balanceOf(address(pool)) - poolA, 1e18, "pool paid exactly amountIn");
        assertGt(got, 0);
        assertEq(A.balanceOf(address(h)), 0, "token got nothing");
        assertRouterEmpty();
    }

    function seedV3H(address h) internal returns (address pool) {
        pool = v3p.deploy(address(A), h, 100, 1, 1);
        A.mint(pool, 1e26);
        HookToken(h).mint(pool, 1e26);
    }

    /// Pool that fills half (price limit): it is paid exactly what it asked,
    /// the rest goes back to the payer.
    function test_B_p2_partialFill_paysOwedOnly() public {
        address pool = router.poolFor(address(A), v3Hop(0, 500, address(B)));
        MiniV3Pool(pool).setMode(4);
        uint256 before = A.balanceOf(pool);
        uint256 aliceA = A.balanceOf(alice);
        swapAs(aliceKey, address(A), 1e18, 0, params1(v3Hop(0, 500, address(B)), 1, alice));
        assertEq(A.balanceOf(pool) - before, 5e17);
        assertEq(aliceA - A.balanceOf(alice), 5e17);
        assertRouterEmpty();
    }

    /// Fuzz: no address other than the live pool can get paid by the callbacks.
    function testFuzz_B_p2_noOutsideCallback(address caller, int256 a, int256 b, bool uni) public {
        A.mint(address(router), 1e18); // something to steal
        vm.prank(caller);
        vm.expectRevert(UvRouter.UnauthorizedCallback.selector);
        if (uni) router.uniswapV3SwapCallback(a, b, "");
        else router.pancakeV3SwapCallback(a, b, "");
    }

    // =====================================================================
    // P3: recipient gets >= minOut by balance, unusual recipients
    // =====================================================================

    function testFuzz_B_p3_taxOut_neverBelowMinOut(uint256 amount, uint256 minOut) public {
        amount = bound(amount, 1e15, 1e22);
        B.mint(alice, amount);
        minOut = bound(minOut, 1, 1e24);
        UvRouter.SwapParams memory p = params1(v2Hop(address(tax)), minOut, alice);
        uint256 before = tax.balanceOf(alice);
        ISignatureTransfer.PermitTransferFrom memory permit = permitFor(address(B), amount, 0);
        bytes memory sig = sign(aliceKey, router, permit, p);
        try router.swapWithPermit2(permit, alice, p, sig) returns (uint256 got) {
            assertEq(tax.balanceOf(alice) - before, got);
            assertGe(got, minOut);
        } catch {}
        assertRouterEmpty();
    }

    /// Recipient = the fee recipient: the fee is not counted as received.
    function test_B_p3_recipientIsFeeRecipient() public {
        (uint256 rA, uint256 rB) = reserves(address(A), address(B));
        uint256 gross = v2Out(1e21, rA, rB);
        uint256 net = gross - gross * FEE_BPS / 10_000;
        UvRouter.SwapParams memory p = params1(v2Hop(address(B)), net + 1, feeTo);
        ISignatureTransfer.PermitTransferFrom memory permit = permitFor(address(A), 1e21, 0);
        bytes memory sig = sign(aliceKey, router, permit, p);
        vm.expectRevert(abi.encodeWithSelector(UvRouter.TooLittleReceived.selector, net, net + 1));
        router.swapWithPermit2(permit, alice, p, sig);
        p.minOut = net;
        sig = sign(aliceKey, router, permit, p);
        assertEq(router.swapWithPermit2(permit, alice, p, sig), net);
    }

    /// Recipient = the pair being traded on / the token contract: measured honestly.
    function test_B_p3_recipientIsPoolOrToken() public {
        address pair = v2.getPair(address(A), address(B));
        uint256 got = swapAs(aliceKey, address(A), 1e18, 0, params1(v2Hop(address(B)), 1, pair));
        assertGt(got, 0);
        got = swapAs(aliceKey, address(A), 1e18, 1, params1(v2Hop(address(B)), 1, address(B)));
        assertEq(B.balanceOf(address(B)), got);
        assertRouterEmpty();
    }

    /// Native out to a contract that forwards the BNB away: received = 0 -> revert.
    function test_B_p3_unwrapToForwarder_reverts() public {
        ForwardingRecipient fr = new ForwardingRecipient(payable(eve));
        UvRouter.SwapParams memory p = params1(v2Hop(address(weth)), 1, address(fr));
        p.unwrapNative = true;
        ISignatureTransfer.PermitTransferFrom memory permit = permitFor(address(A), 1e18, 0);
        bytes memory sig = sign(aliceKey, router, permit, p);
        vm.expectRevert(abi.encodeWithSelector(UvRouter.TooLittleReceived.selector, 0, 1));
        router.swapWithPermit2(permit, alice, p, sig);
    }

    /// unwrapNative with recipient = WBNB itself: WBNB's fallback re-wraps
    /// the BNB for the ROUTER, but WBNB's BNB balance is unchanged across the
    /// withdraw+send, so received = 0 and the swap reverts: nothing strands.
    function test_B_p5_unwrapToWbnb_reverts_nothingStranded() public {
        UvRouter.SwapParams memory p = params1(v2Hop(address(weth)), 1, address(weth));
        p.unwrapNative = true;
        ISignatureTransfer.PermitTransferFrom memory permit = permitFor(address(A), 1e21, 0);
        bytes memory sig = sign(aliceKey, router, permit, p);
        vm.expectRevert(abi.encodeWithSelector(UvRouter.TooLittleReceived.selector, 0, 1));
        router.swapWithPermit2(permit, alice, p, sig);
        assertRouterEmpty();
    }

    // =====================================================================
    // P4: reentrancy
    // =====================================================================

    /// tokenOut hook re-enters swapWithPermit2 with bob's valid signature
    /// during delivery: Reentrancy; bob's signature is untouched afterwards.
    function test_B_p4_tokenOutHook_reentersPermitPath_refused() public {
        HookToken h = new HookToken();
        address pair = v2.createPair(address(A), address(h));
        A.mint(pair, 1e24);
        h.mint(pair, 1e24);
        MiniV2Pair(pair).sync();
        ISignatureTransfer.PermitTransferFrom memory bp = permitFor(address(A), 1e18, 0);
        UvRouter.SwapParams memory bpParams = params1(v2Hop(address(B)), 1, bob);
        bytes memory bsig = sign(bobKey, router, bp, bpParams);
        h.setHook(address(router), abi.encodeCall(UvRouter.swapWithPermit2, (bp, bob, bpParams, bsig)), address(router));
        swapAs(aliceKey, address(A), 1e18, 0, params1(v2Hop(address(h)), 1, alice));
        assertFalse(h.hookResult());
        assertEq(h.hookReturn(), abi.encodeWithSelector(UvRouter.Reentrancy.selector));
        // bob's swap still runs (nonce not consumed by the failed attempt)
        router.swapWithPermit2(bp, bob, bpParams, bsig);
        assertRouterEmpty();
    }

    /// Input-token hook fires while the router pays the V3 pool: it tries the
    /// callback again (already cleared) -> refused, pool paid once.
    function test_B_p4_tokenInHook_secondCallback_refused() public {
        HookToken h = new HookToken();
        address pool = v3p.deploy(address(h), address(B), 100, 1, 1);
        h.mint(pool, 1e26);
        B.mint(pool, 1e26);
        h.mint(alice, 1e20);
        vm.prank(alice);
        h.approve(address(permit2), type(uint256).max);
        h.setHook(address(router), abi.encodeCall(UvRouter.pancakeV3SwapCallback, (int256(1e18), int256(1e18), "")), address(router));
        uint256 poolH = h.balanceOf(pool);
        swapAs(aliceKey, address(h), 1e18, 0, params1(v3Hop(0, 100, address(B)), 1, alice));
        assertFalse(h.hookResult());
        assertEq(h.hookReturn(), abi.encodeWithSelector(UvRouter.UnauthorizedCallback.selector));
        assertEq(h.balanceOf(pool) - poolH, 1e18);
        assertEq(h.balanceOf(address(router)), 0);
    }

    /// Native-out recipient re-enters swapNative from its receive(): Reentrancy.
    function test_B_p4_unwrapRecipient_reenters_refused() public {
        ReenteringRecipient rr = new ReenteringRecipient(router);
        rr.arm(abi.encodeCall(UvRouter.swapNative, (params1(v2Hop(address(A)), 1, address(rr)), block.timestamp)));
        UvRouter.SwapParams memory p = params1(v2Hop(address(weth)), 1, address(rr));
        p.unwrapNative = true;
        swapAs(aliceKey, address(A), 1e18, 0, p);
        assertTrue(rr.tried());
        assertFalse(rr.ok());
        assertEq(rr.ret(), abi.encodeWithSelector(UvRouter.Reentrancy.selector));
        assertRouterEmpty();
    }

    // =====================================================================
    // P5: no leftovers; one user's leftovers can't be taken by another
    // =====================================================================

    /// Fuzz over routes/amounts: after any successful call the router is empty
    /// and payer's input delta == amountIn - refund.
    function testFuzz_B_p5_routerEmptyAfterAnyRoute(uint256 amount, uint8 route, bool partialFill) public {
        amount = bound(amount, 1e12, 1e22);
        address pool = router.poolFor(address(A), v3Hop(0, 500, address(B)));
        if (partialFill) MiniV3Pool(pool).setMode(4);
        UvRouter.SwapParams memory p;
        route = route % 4;
        if (route == 0) p = params2(v3Hop(0, 500, address(B)), v2Hop(address(C)), 1, alice);
        else if (route == 1) p = params2(v2Hop(address(B)), v3Hop(1, 3000, address(C)), 1, alice);
        else if (route == 2) p = params2(v3Hop(0, 500, address(B)), v3Hop(1, 3000, address(C)), 1, alice);
        else p = params2(v2Hop(address(weth)), v3Hop(0, 2500, address(B)), 1, alice);
        try this.ext_swap(aliceKey, address(A), amount, p) {} catch {}
        assertRouterEmpty();
    }

    function ext_swap(uint256 key, address t, uint256 amt, UvRouter.SwapParams memory p) external returns (uint256) {
        return swapAs(key, t, amt, uint256(keccak256(abi.encode(amt, p.hops.length))), p);
    }

    /// FINDING B-1 (fixed): a rebasing/reflection output token that credits
    /// the router while it delivers used to leave a residue in the router,
    /// which the next swap selling that token collected. The router now
    /// sweeps tokenOut to the payer after delivering.
    function test_B1_rebasingTokenOut_residueRefundedToPayer() public {
        RebaseToken r = new RebaseToken();
        address pool = v3p.deploy(address(A), address(r), 100, 1, 1);
        A.mint(pool, 1e26);
        r.mint(pool, 1e26);
        // bob receives, alice pays: the residue must reach alice.
        uint256 got = swapAs(aliceKey, address(A), 1e21, 0, params1(v3Hop(0, 100, address(r)), 1, bob));
        assertEq(r.balanceOf(address(router)), 0, "router holds nothing");
        assertGt(r.balanceOf(alice), 0, "the residue went to the payer");
        assertGe(r.balanceOf(bob), got);
    }

    // =====================================================================
    // P6: caps and fee math
    // =====================================================================

    function testFuzz_B_p6_capsNativeEqualsWbnb(uint256 amount) public {
        address[] memory t = new address[](2);
        uint256[] memory c = new uint256[](2);
        (t[0], c[0]) = (address(weth), 15 ether);
        (t[1], c[1]) = (address(A), 1000 ether);
        router = deployRouter(MAX_FEE, t, c, 0);
        amount = bound(amount, 15 ether + 1, 1e24);
        UvRouter.SwapParams memory p = params1(v2Hop(address(A)), 1, alice);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(UvRouter.OverCap.selector, amount, 15 ether));
        router.swapNative{value: amount}(p, block.timestamp);
        // the same amount as a WBNB permit
        vm.deal(alice, amount);
        vm.startPrank(alice);
        weth.deposit{value: amount}();
        weth.approve(address(permit2), type(uint256).max);
        vm.stopPrank();
        ISignatureTransfer.PermitTransferFrom memory permit = permitFor(address(weth), amount, 0);
        bytes memory sig = sign(aliceKey, router, permit, p);
        vm.expectRevert(abi.encodeWithSelector(UvRouter.OverCap.selector, amount, 15 ether));
        router.swapWithPermit2(permit, alice, p, sig);
        // unlisted token refused when otherCap = 0
        permit = permitFor(address(B), 1, 0);
        sig = sign(aliceKey, router, permit, params1(v2Hop(address(C)), 1, alice));
        vm.expectRevert(abi.encodeWithSelector(UvRouter.OverCap.selector, 1, 0));
        router.swapWithPermit2(permit, alice, params1(v2Hop(address(C)), 1, alice), sig);
        // exactly the cap works, multi-hop
        permit = permitFor(address(A), 1000 ether, 1);
        p = params2(v2Hop(address(B)), v2Hop(address(C)), 1, alice);
        sig = sign(aliceKey, router, permit, p);
        router.swapWithPermit2(permit, alice, p, sig);
    }

    function testFuzz_B_p6_feeBoundedAndRoundedDown(uint256 amount, uint256 feeBps, uint256 maxFee) public {
        // Any deployment cap 0..100 and any signed fee up to it.
        maxFee = bound(maxFee, 0, 100);
        feeBps = bound(feeBps, 0, maxFee);
        amount = bound(amount, 1e3, 1e22);
        router = deployRouter(maxFee, new address[](0), new uint256[](0), CAP);
        (uint256 rA, uint256 rB) = reserves(address(A), address(B));
        uint256 gross = v2Out(amount, rA, rB);
        vm.assume(gross > 0);
        uint256 feeBefore = B.balanceOf(feeTo);
        UvRouter.SwapParams memory p = params1(v2Hop(address(B)), 1, alice);
        p.feeBps = feeBps;
        uint256 got = swapAs(aliceKey, address(A), amount, 0, p);
        uint256 fee = B.balanceOf(feeTo) - feeBefore;
        assertEq(fee, gross * feeBps / 10_000);
        assertEq(got + fee, gross);
        assertLe(fee * 100, gross);
    }

    function test_B_p6_feeAbove1pct_refused() public {
        UvRouter.V2Venue[] memory v2s = new UvRouter.V2Venue[](0);
        UvRouter.V3Venue[] memory v3s = new UvRouter.V3Venue[](0);
        address[] memory t = new address[](0);
        uint256[] memory c = new uint256[](0);
        vm.expectRevert(UvRouter.BadConfig.selector);
        new UvRouter(address(permit2), address(weth), 101, feeTo, v2s, v3s, t, c, CAP, noAero(), noCl());
        vm.expectRevert(UvRouter.BadConfig.selector);
        new UvRouter(address(permit2), address(weth), 1, address(0), v2s, v3s, t, c, CAP, noAero(), noCl());
    }

    // =====================================================================
    // P7: native paths; stray BNB / tokens
    // =====================================================================

    /// Forced BNB (selfdestruct/coinbase) sits in the router and no swap can
    /// move it: unwrap pays exactly `net`.
    function test_B_p7_forcedBnb_cannotBeExtracted() public {
        vm.deal(address(router), 5 ether);
        UvRouter.SwapParams memory p = params1(v2Hop(address(weth)), 1, eve);
        p.unwrapNative = true;
        uint256 eveBefore = eve.balance;
        uint256 got = swapAs(aliceKey, address(A), 1e18, 0, p);
        assertEq(eve.balance - eveBefore, got);
        assertEq(address(router).balance, 5 ether);
        // native-in swaps also only wrap msg.value
        vm.prank(alice);
        router.swapNative{value: 1e18}(params1(v2Hop(address(A)), 1, alice), block.timestamp);
        assertEq(address(router).balance, 5 ether);
    }

    function test_B_p7_nativeInWithUnwrap_refused() public {
        UvRouter.SwapParams memory p = params1(v2Hop(address(weth)), 1, alice);
        p.unwrapNative = true;
        vm.prank(alice);
        vm.expectRevert(UvRouter.BadPath.selector);
        router.swapNative{value: 1e18}(p, block.timestamp);
    }

    function test_B_p7_unwrapRequiresWbnbOut() public {
        UvRouter.SwapParams memory p = params1(v2Hop(address(B)), 1, alice);
        p.unwrapNative = true;
        ISignatureTransfer.PermitTransferFrom memory permit = permitFor(address(A), 1e18, 0);
        bytes memory sig = sign(aliceKey, router, permit, p);
        vm.expectRevert(UvRouter.BadPath.selector);
        router.swapWithPermit2(permit, alice, p, sig);
    }

    function test_B_p7_nativeRefundGoesToCallerAsWbnb() public {
        address pool = router.poolFor(address(weth), v3Hop(0, 2500, address(B)));
        MiniV3Pool(pool).setMode(4);
        vm.prank(alice);
        router.swapNative{value: 1e18}(params1(v3Hop(0, 2500, address(B)), 1, bob), block.timestamp);
        assertEq(weth.balanceOf(alice), 5e17);
        assertRouterEmpty();
    }
}
