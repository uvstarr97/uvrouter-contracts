// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {ISignatureTransfer} from "permit2/src/interfaces/ISignatureTransfer.sol";
import {UvRouter} from "../src/UvRouter.sol";
import {Local} from "./utils/Local.sol";
import {MockERC20, HookToken, MiniV2Pair, MiniV3Pool, MiniV3Deployer} from "./utils/Mocks.sol";

/// Everything an attacker (eve) might try. Each test states the attack.
contract AttacksTest is Local {
    bytes4 internal constant INVALID_SIGNER = bytes4(keccak256("InvalidSigner()"));
    bytes4 internal constant INVALID_NONCE = bytes4(keccak256("InvalidNonce()"));

    // ------------------------------------------------------------------
    // Permit2 binding: eve holds alice's signature (mempool, leaked API log)
    // ------------------------------------------------------------------

    function _aliceSigned()
        internal
        view
        returns (ISignatureTransfer.PermitTransferFrom memory permit, UvRouter.SwapParams memory p, bytes memory sig)
    {
        p = params1(v2Hop(address(B)), 1e18, alice);
        permit = permitFor(address(A), 1e21, 0);
        sig = sign(aliceKey, router, permit, p);
    }

    /// Eve submits alice's signature unchanged: alice gets exactly what she
    /// signed for; eve gets nothing and only pays the gas.
    function test_relayedSignature_paysAliceNotEve() public {
        (ISignatureTransfer.PermitTransferFrom memory permit, UvRouter.SwapParams memory p, bytes memory sig) =
            _aliceSigned();
        vm.prank(eve);
        uint256 got = router.swapWithPermit2(permit, alice, p, sig);
        assertEq(B.balanceOf(alice), got);
        assertEq(B.balanceOf(eve), 0);
        assertRouterEmpty();
    }

    function test_changedRecipient_rejected() public {
        (ISignatureTransfer.PermitTransferFrom memory permit, UvRouter.SwapParams memory p, bytes memory sig) =
            _aliceSigned();
        p.recipient = eve;
        vm.prank(eve);
        vm.expectRevert(INVALID_SIGNER);
        router.swapWithPermit2(permit, alice, p, sig);
    }

    function test_changedMinOut_rejected() public {
        (ISignatureTransfer.PermitTransferFrom memory permit, UvRouter.SwapParams memory p, bytes memory sig) =
            _aliceSigned();
        p.minOut = 1;
        vm.expectRevert(INVALID_SIGNER);
        router.swapWithPermit2(permit, alice, p, sig);
    }

    /// Eve re-routes through a worse pool (to sandwich it) keeping minOut.
    function test_changedRoute_rejected() public {
        (ISignatureTransfer.PermitTransferFrom memory permit, UvRouter.SwapParams memory p, bytes memory sig) =
            _aliceSigned();
        p.hops[0] = v3Hop(0, 500, address(B));
        vm.expectRevert(INVALID_SIGNER);
        router.swapWithPermit2(permit, alice, p, sig);
        p = params1(v2Hop(address(B)), 1e18, alice);
        p.unwrapNative = true;
        vm.expectRevert(); // BadPath (B is not WBNB) or InvalidSigner: either way, no swap
        router.swapWithPermit2(permit, alice, p, sig);
    }

    function test_changedAmountOrToken_rejected() public {
        (ISignatureTransfer.PermitTransferFrom memory permit, UvRouter.SwapParams memory p, bytes memory sig) =
            _aliceSigned();
        permit.permitted.amount = 1e24;
        vm.expectRevert(INVALID_SIGNER);
        router.swapWithPermit2(permit, alice, p, sig);
        (permit,,) = _aliceSigned();
        permit.permitted.token = address(tax);
        p = params1(v2Hop(address(B)), 1e18, alice);
        vm.expectRevert(INVALID_SIGNER);
        router.swapWithPermit2(permit, alice, p, sig);
    }

    /// Eve claims to be the owner of alice's signature, or uses her own
    /// signature with alice named as the owner.
    function test_ownerSwap_rejected() public {
        (ISignatureTransfer.PermitTransferFrom memory permit, UvRouter.SwapParams memory p, bytes memory sig) =
            _aliceSigned();
        vm.expectRevert(INVALID_SIGNER);
        router.swapWithPermit2(permit, bob, p, sig); // bob also approved Permit2
        bytes memory bobSig = sign(bobKey, router, permit, p);
        vm.expectRevert(INVALID_SIGNER);
        router.swapWithPermit2(permit, alice, p, bobSig);
    }

    function test_replay_rejected() public {
        (ISignatureTransfer.PermitTransferFrom memory permit, UvRouter.SwapParams memory p, bytes memory sig) =
            _aliceSigned();
        router.swapWithPermit2(permit, alice, p, sig);
        vm.expectRevert(INVALID_NONCE);
        router.swapWithPermit2(permit, alice, p, sig);
    }

    /// A signature for one UvRouter deployment is useless on another
    /// (Permit2 binds the spender).
    function test_otherDeployment_rejected() public {
        (ISignatureTransfer.PermitTransferFrom memory permit, UvRouter.SwapParams memory p, bytes memory sig) =
            _aliceSigned();
        UvRouter other = deployRouter(MAX_FEE, new address[](0), new uint256[](0), CAP);
        vm.expectRevert(INVALID_SIGNER);
        other.swapWithPermit2(permit, alice, p, sig);
    }

    /// Alice has a standing Permit2 AllowanceTransfer approval to the router
    /// (she should not, but say she does): the router never calls the
    /// allowance path, so nobody can use it.
    function test_standingPermit2Allowance_isUnreachable() public {
        vm.prank(alice);
        (bool ok,) = address(permit2).call(
            abi.encodeWithSignature(
                "approve(address,address,uint160,uint48)", address(A), address(router), type(uint160).max, type(uint48).max
            )
        );
        assertTrue(ok);
        // Eve signs her own permit for a token she has none of, with alice's address...
        UvRouter.SwapParams memory p = params1(v2Hop(address(B)), 1, eve);
        ISignatureTransfer.PermitTransferFrom memory permit = permitFor(address(A), 1e21, 0);
        bytes memory eveSig = sign(uint256(keccak256("eve")), router, permit, p);
        vm.prank(eve);
        vm.expectRevert(INVALID_SIGNER);
        router.swapWithPermit2(permit, alice, p, eveSig);
        assertEq(A.balanceOf(alice), 1e25);
    }

    // ------------------------------------------------------------------
    // V3 callback spoofing
    // ------------------------------------------------------------------

    /// Anyone calling the callback directly, with any deltas.
    function testFuzz_directCallback_rejected(int256 d0, int256 d1, address caller) public {
        A.mint(address(router), 1e18); // even with tokens sitting in the router
        vm.prank(caller);
        vm.expectRevert(UvRouter.UnauthorizedCallback.selector);
        router.pancakeV3SwapCallback(d0, d1, "");
        vm.prank(caller);
        vm.expectRevert(UvRouter.UnauthorizedCallback.selector);
        router.uniswapV3SwapCallback(d0, d1, "");
    }

    /// Mid-swap spoof: while genuine pool HP is paying the router its output
    /// token H (the router is waiting for HP's callback, with tokens to pay
    /// it), H's hook calls the router's callback itself, asking to be paid.
    /// Only HP may call it, so it is refused. (A second genuine pool cannot
    /// call the router at all: pools call back their own caller, and the
    /// router only ever calls the pool it set as expected.)
    function test_midSwapSpoofedCallback_rejected() public {
        HookToken h = new HookToken();
        address hp = v3p.deploy(address(h), address(B), 500, 1, 1);
        h.mint(hp, 1e24);
        B.mint(hp, 1e24);
        B.mint(alice, 1e20);
        bool bIs0 = address(B) < address(h);
        (int256 d0, int256 d1) = bIs0 ? (int256(1e20), int256(0)) : (int256(0), int256(1e20));
        h.setHook(address(router), abi.encodeCall(UvRouter.pancakeV3SwapCallback, (d0, d1, "")), hp);
        UvRouter.SwapParams memory p = params1(v3Hop(0, 500, address(h)), 1, alice);
        swapAs(aliceKey, address(B), 1e20, 0, p);
        assertFalse(h.hookResult(), "the spoofed callback was refused");
        assertEq(h.hookReturn(), abi.encodeWithSelector(UvRouter.UnauthorizedCallback.selector));
        assertEq(B.balanceOf(address(h)), 0, "the spoofer got nothing");
        assertRouterEmpty();
    }

    function test_poolAsksForMore_rejected() public {
        MiniV3Pool(router.poolFor(address(A), v3Hop(0, 500, address(B)))).setMode(1); // ASK_DOUBLE
        UvRouter.SwapParams memory p = params1(v3Hop(0, 500, address(B)), 1, alice);
        ISignatureTransfer.PermitTransferFrom memory permit = permitFor(address(A), 1e18, 0);
        bytes memory sig = sign(aliceKey, router, permit, p);
        vm.expectRevert(UvRouter.BadCallbackAmount.selector);
        router.swapWithPermit2(permit, alice, p, sig);
    }

    function test_poolCallsBackTwice_rejected() public {
        MiniV3Pool(router.poolFor(address(A), v3Hop(0, 500, address(B)))).setMode(2); // CALLBACK_TWICE
        UvRouter.SwapParams memory p = params1(v3Hop(0, 500, address(B)), 1, alice);
        ISignatureTransfer.PermitTransferFrom memory permit = permitFor(address(A), 1e18, 0);
        bytes memory sig = sign(aliceKey, router, permit, p);
        vm.expectRevert(UvRouter.UnauthorizedCallback.selector);
        router.swapWithPermit2(permit, alice, p, sig);
    }

    function test_poolSkipsCallback_rejected() public {
        MiniV3Pool(router.poolFor(address(A), v3Hop(0, 500, address(B)))).setMode(3); // NO_CALLBACK
        UvRouter.SwapParams memory p = params1(v3Hop(0, 500, address(B)), 1, alice);
        ISignatureTransfer.PermitTransferFrom memory permit = permitFor(address(A), 1e18, 0);
        bytes memory sig = sign(aliceKey, router, permit, p);
        vm.expectRevert(UvRouter.UnauthorizedCallback.selector);
        router.swapWithPermit2(permit, alice, p, sig);
    }

    /// A pool from an UNconfigured deployer (same code, same init hash) is
    /// unreachable: hops carry no addresses, only venue indexes.
    function test_unconfiguredDeployer_unreachable() public {
        MiniV3Deployer rogue = new MiniV3Deployer(true);
        address rp = rogue.deploy(address(A), address(C), 500, 1, 1);
        // The router derives A/C@500 from venue 0's deployer: no pool there.
        assertTrue(router.poolFor.selector != 0);
        vm.expectPartialRevert(UvRouter.NoPool.selector);
        router.poolFor(address(A), v3Hop(0, 500, address(C)));
        // And its callback is refused.
        vm.prank(rp);
        vm.expectRevert(UvRouter.UnauthorizedCallback.selector);
        router.pancakeV3SwapCallback(1, 0, "");
    }

    // ------------------------------------------------------------------
    // Reentrancy
    // ------------------------------------------------------------------

    /// The output token re-enters swapNative while being delivered.
    function test_reentryFromToken_rejected() public {
        HookToken h = new HookToken();
        address pair = v2.createPair(address(A), address(h));
        A.mint(pair, 1e24);
        h.mint(pair, 1e24);
        MiniV2Pair(pair).sync();
        UvRouter.SwapParams memory inner = params1(v2Hop(address(A)), 1, eve);
        vm.deal(address(h), 1 ether);
        h.setHook(address(router), abi.encodeCall(UvRouter.swapNative, (inner, block.timestamp)), address(0));
        UvRouter.SwapParams memory p = params1(v2Hop(address(h)), 1, alice);
        swapAs(aliceKey, address(A), 1e18, 0, p);
        assertFalse(h.hookResult());
        assertEq(h.hookReturn(), abi.encodeWithSelector(UvRouter.Reentrancy.selector));
        assertRouterEmpty();
    }

    /// Plain BNB sent to the router is refused (only WBNB may send BNB).
    function test_strayBnb_refused() public {
        vm.prank(eve);
        vm.deal(eve, 1 ether);
        (bool ok,) = address(router).call{value: 1}("");
        assertFalse(ok);
    }

    // ------------------------------------------------------------------
    // Transfer-tax tokens: minOut is on what ARRIVES
    // ------------------------------------------------------------------

    /// Selling a 5%-tax token: the pair is priced on what it received.
    function test_taxIn_pricedOnArrival() public {
        uint256 amount = 1e21;
        (uint256 rT, uint256 rB) = reserves(address(tax), address(B));
        uint256 arrives = amount - amount * 500 / 10_000; // the tax on the pull
        uint256 gross = v2Out(arrives, rT, rB);
        UvRouter.SwapParams memory p = params1(v2Hop(address(B)), 1, alice);
        uint256 got = swapAs(aliceKey, address(tax), amount, 0, p);
        assertEq(got, gross - gross * FEE_BPS / 10_000);
        assertRouterEmpty();
    }

    /// Buying a 5%-tax token: the quote said X, the pool paid X, the
    /// recipient got less; minOut set from the pre-tax figure must fail.
    function test_taxOut_minOutOnReceived() public {
        B.mint(alice, 1e21);
        uint256 amount = 1e21;
        (uint256 rB, uint256 rT) = reserves(address(B), address(tax));
        uint256 gross = v2Out(amount, rB, rT);
        // Pair -> router taxed, router -> fee and recipient taxed again.
        uint256 atRouter = gross - gross * 500 / 10_000;
        uint256 fee = atRouter * FEE_BPS / 10_000;
        uint256 net = atRouter - fee;
        uint256 arrives = net - net * 500 / 10_000;
        UvRouter.SwapParams memory p = params1(v2Hop(address(tax)), gross - gross * FEE_BPS / 10_000, alice);
        ISignatureTransfer.PermitTransferFrom memory permit = permitFor(address(B), amount, 0);
        bytes memory sig = sign(aliceKey, router, permit, p);
        vm.expectRevert(abi.encodeWithSelector(UvRouter.TooLittleReceived.selector, arrives, p.minOut));
        router.swapWithPermit2(permit, alice, p, sig);
        // With minOut at what really arrives, it goes through.
        p.minOut = arrives;
        sig = sign(aliceKey, router, permit, p);
        assertEq(router.swapWithPermit2(permit, alice, p, sig), arrives);
        assertRouterEmpty();
    }
}
