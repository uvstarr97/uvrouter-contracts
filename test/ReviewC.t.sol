// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {Vm} from "forge-std/Vm.sol";
import {ISignatureTransfer} from "permit2/src/interfaces/ISignatureTransfer.sol";
import {UvRouter} from "../src/UvRouter.sol";
import {Local} from "./utils/Local.sol";
import {MockERC20, MiniV3Pool} from "./utils/Mocks.sol";

interface VmEip712C {
    function eip712HashTypedData(string calldata jsonData) external pure returns (bytes32 digest);
}

/// EIP-1271 wallet approving exactly one digest (any signature bytes).
contract WalletC {
    bytes32 public ok;

    function set(bytes32 d) external {
        ok = d;
    }

    function approve(address token, address spender) external {
        MockERC20(token).approve(spender, type(uint256).max);
    }

    function isValidSignature(bytes32 d, bytes calldata) external view returns (bytes4) {
        return d == ok ? bytes4(0x1626ba7e) : bytes4(0xffffffff);
    }
}

/// Unwrap recipient that wraps what it receives and sends it back to the
/// router while the router is still inside the swap (tries to turn output
/// into a fee-free tokenOut "refund").
contract BounceRecipient {
    address immutable weth;
    address immutable router;

    constructor(address w, address r) {
        (weth, router) = (w, r);
    }

    receive() external payable {
        (bool ok,) = weth.call{value: msg.value}(abi.encodeWithSignature("deposit()"));
        require(ok);
        MockERC20(weth).transfer(router, msg.value);
    }
}

/// Review C: the per-swap signed fee.
contract ReviewCTest is Local {
    // ------------------------------------------------------------------
    // 1. The fee is bound by the signature
    // ------------------------------------------------------------------

    /// The type strings, rebuilt here from their parts (not copied from the
    /// contract): member order equals the order `witnessHash` encodes, the
    /// Permit2 tail lists referenced types alphabetically, and feeBps is a
    /// named uint256 member of Swap.
    function test_C1_typeStrings_builtFromParts() public view {
        string memory hopT = "Hop(uint8 kind,uint8 venue,uint24 fee,address tokenOut)";
        string memory swapT =
            "Swap(address tokenOut,uint256 minOut,address recipient,bool unwrapNative,uint256 feeBps,Hop[] hops)";
        string memory tp = "TokenPermissions(address token,uint256 amount)";
        assertEq(router.HOP_TYPE(), hopT);
        assertEq(router.HOP_TYPEHASH(), keccak256(bytes(hopT)));
        assertEq(router.WITNESS_TYPE(), string.concat(swapT, hopT));
        assertEq(router.WITNESS_TYPEHASH(), keccak256(bytes(string.concat(swapT, hopT))));
        assertEq(router.WITNESS_TYPE_STRING(), string.concat("Swap witness)", hopT, swapT, tp));
    }

    function _json(ISignatureTransfer.PermitTransferFrom memory pm, UvRouter.SwapParams memory p, address spender)
        internal
        view
        returns (string memory)
    {
        string memory hops;
        for (uint256 i; i < p.hops.length; ++i) {
            hops = string.concat(
                hops,
                i == 0 ? "" : ",",
                '{"kind":',
                vm.toString(uint256(p.hops[i].kind)),
                ',"venue":',
                vm.toString(uint256(p.hops[i].venue)),
                ',"fee":',
                vm.toString(uint256(p.hops[i].fee)),
                ',"tokenOut":"',
                vm.toString(p.hops[i].tokenOut),
                '"}'
            );
        }
        string memory types = string.concat(
            '{"EIP712Domain":[{"name":"name","type":"string"},{"name":"chainId","type":"uint256"},{"name":"verifyingContract","type":"address"}],',
            '"PermitWitnessTransferFrom":[{"name":"permitted","type":"TokenPermissions"},{"name":"spender","type":"address"},{"name":"nonce","type":"uint256"},{"name":"deadline","type":"uint256"},{"name":"witness","type":"Swap"}],',
            '"TokenPermissions":[{"name":"token","type":"address"},{"name":"amount","type":"uint256"}],',
            '"Swap":[{"name":"tokenOut","type":"address"},{"name":"minOut","type":"uint256"},{"name":"recipient","type":"address"},{"name":"unwrapNative","type":"bool"},{"name":"feeBps","type":"uint256"},{"name":"hops","type":"Hop[]"}],',
            '"Hop":[{"name":"kind","type":"uint8"},{"name":"venue","type":"uint8"},{"name":"fee","type":"uint24"},{"name":"tokenOut","type":"address"}]}'
        );
        string memory witness = string.concat(
            '{"tokenOut":"',
            vm.toString(p.tokenOut),
            '","minOut":"',
            vm.toString(p.minOut),
            '","recipient":"',
            vm.toString(p.recipient),
            '","unwrapNative":',
            p.unwrapNative ? "true" : "false",
            ',"feeBps":"',
            vm.toString(p.feeBps),
            '","hops":[',
            hops,
            "]}"
        );
        string memory message = string.concat(
            '{"permitted":{"token":"',
            vm.toString(pm.permitted.token),
            '","amount":"',
            vm.toString(pm.permitted.amount),
            '"},"spender":"',
            vm.toString(spender),
            '","nonce":"',
            vm.toString(pm.nonce),
            '","deadline":"',
            vm.toString(pm.deadline),
            '","witness":',
            witness,
            "}"
        );
        return string.concat(
            '{"types":',
            types,
            ',"primaryType":"PermitWitnessTransferFrom","domain":{"name":"Permit2","chainId":',
            vm.toString(block.chainid),
            ',"verifyingContract":"',
            vm.toString(address(permit2)),
            '"},"message":',
            message,
            "}"
        );
    }

    /// What a wallet computes from typed-data JSON (forge's own EIP-712
    /// implementation, with feeBps as a displayed uint256 member) is the
    /// digest the real Permit2 checks through UvRouter: a signature over the
    /// wallet-side hash executes, and charges exactly the displayed fee.
    function testFuzz_C1_walletTypedData_isWhatPermit2Checks(uint256 feeBps, uint256 amount, bool twoHops) public {
        feeBps = bound(feeBps, 0, MAX_FEE);
        amount = bound(amount, 1e15, 1e21);
        UvRouter.SwapParams memory p = twoHops
            ? params2(v3Hop(0, 500, address(B)), v2Hop(address(C)), 1, bob)
            : params1(v2Hop(address(B)), 1, bob);
        p.feeBps = feeBps;
        ISignatureTransfer.PermitTransferFrom memory pm = permitFor(address(A), amount, 77);
        bytes32 walletDigest = VmEip712C(address(vm)).eip712HashTypedData(_json(pm, p, address(router)));
        assertEq(walletDigest, permitDigest(router, pm, p), "wallet digest == contract digest");
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(aliceKey, walletDigest);
        MockERC20 out = MockERC20(p.tokenOut);
        vm.prank(eve);
        uint256 got = router.swapWithPermit2(pm, alice, p, abi.encodePacked(r, s, v));
        uint256 fee = out.balanceOf(feeTo);
        assertEq(fee, (got + fee) * feeBps / 10_000, "exactly the displayed fee");
        assertRouterEmpty();
    }

    /// A submitter replaces the signed fee by ANY other value (lower, higher,
    /// above the cap, 2^256-1): nothing moves, the signature stays usable,
    /// and the untouched call then charges the signed fee.
    function testFuzz_C1_submitterCannotChangeFee(uint256 signedFee, uint256 otherFee, address submitter) public {
        vm.assume(submitter != address(0));
        signedFee = bound(signedFee, 0, MAX_FEE);
        vm.assume(otherFee != signedFee);
        uint256 amount = 1e20;
        UvRouter.SwapParams memory p = params1(v2Hop(address(B)), 1, alice);
        p.feeBps = signedFee;
        ISignatureTransfer.PermitTransferFrom memory pm = permitFor(address(A), amount, 5);
        bytes memory sig = sign(aliceKey, router, pm, p);
        uint256 a0 = A.balanceOf(alice);

        p.feeBps = otherFee;
        vm.prank(submitter);
        if (otherFee > MAX_FEE) {
            vm.expectRevert(abi.encodeWithSelector(UvRouter.FeeTooHigh.selector, otherFee, MAX_FEE));
        } else {
            vm.expectRevert(bytes4(keccak256("InvalidSigner()")));
        }
        router.swapWithPermit2(pm, alice, p, sig);
        assertEq(A.balanceOf(alice), a0);
        assertEq(B.balanceOf(feeTo), 0);

        p.feeBps = signedFee;
        (uint256 rA, uint256 rB) = reserves(address(A), address(B));
        uint256 gross = v2Out(amount, rA, rB);
        vm.prank(submitter);
        uint256 got = router.swapWithPermit2(pm, alice, p, sig);
        assertEq(B.balanceOf(feeTo), gross * signedFee / 10_000);
        assertEq(got, gross - gross * signedFee / 10_000);
    }

    /// feeBps and minOut are both uint256 members: their values cannot be
    /// exchanged under one signature (each has its own position in the hash).
    function test_C1_feeAndMinOut_notInterchangeable() public {
        UvRouter.SwapParams memory p = params1(v2Hop(address(B)), 30, alice);
        p.feeBps = 7;
        ISignatureTransfer.PermitTransferFrom memory pm = permitFor(address(A), 1e20, 6);
        bytes memory sig = sign(aliceKey, router, pm, p);
        (p.minOut, p.feeBps) = (7, 30);
        vm.expectRevert(bytes4(keccak256("InvalidSigner()")));
        router.swapWithPermit2(pm, alice, p, sig);
    }

    /// EIP-1271 owner (Safe / 7702 account): the digest it approved carries
    /// the fee; a submitter changing the fee is refused by the wallet.
    function testFuzz_C1_eip1271_feeBound(uint256 signedFee, uint256 otherFee) public {
        signedFee = bound(signedFee, 0, MAX_FEE);
        otherFee = bound(otherFee, 0, MAX_FEE);
        vm.assume(otherFee != signedFee);
        WalletC w = new WalletC();
        A.mint(address(w), 1e20);
        w.approve(address(A), address(permit2));
        UvRouter.SwapParams memory p = params1(v2Hop(address(B)), 1, address(w));
        p.feeBps = signedFee;
        ISignatureTransfer.PermitTransferFrom memory pm = permitFor(address(A), 1e20, 1);
        w.set(permitDigest(router, pm, p));
        p.feeBps = otherFee;
        vm.prank(eve);
        vm.expectRevert(bytes4(keccak256("InvalidContractSignature()")));
        router.swapWithPermit2(pm, address(w), p, hex"c0ffee");
        p.feeBps = signedFee;
        vm.prank(eve);
        uint256 got = router.swapWithPermit2(pm, address(w), p, hex"c0ffee");
        uint256 fee = B.balanceOf(feeTo);
        assertEq(fee, (got + fee) * signedFee / 10_000);
    }

    // ------------------------------------------------------------------
    // 2. Cap, math, leftovers, minOut
    // ------------------------------------------------------------------

    /// feeBps > MAX_FEE_BPS: the router makes no external call at all (no
    /// Permit2, no token, no WBNB deposit) before it reverts.
    function testFuzz_C2_feeTooHigh_noExternalCallAtAll(uint256 feeBps, bool native) public {
        feeBps = bound(feeBps, MAX_FEE + 1, type(uint256).max);
        UvRouter.SwapParams memory p =
            native ? params1(v2Hop(address(A)), 1, alice) : params1(v2Hop(address(B)), 1, alice);
        p.feeBps = feeBps;
        ISignatureTransfer.PermitTransferFrom memory pm = permitFor(address(A), 1e20, 9);
        bytes memory sig = sign(aliceKey, router, pm, p);
        uint256 bnb = alice.balance;
        vm.startStateDiffRecording();
        vm.prank(alice);
        if (native) {
            try router.swapNative{value: 1 ether}(p, block.timestamp) {
                fail();
            } catch (bytes memory err) {
                assertEq(bytes4(err), UvRouter.FeeTooHigh.selector);
            }
        } else {
            try router.swapWithPermit2(pm, alice, p, sig) {
                fail();
            } catch (bytes memory err) {
                assertEq(bytes4(err), UvRouter.FeeTooHigh.selector);
            }
        }
        Vm.AccountAccess[] memory acc = vm.stopAndReturnStateDiff();
        bool entered;
        for (uint256 i; i < acc.length; ++i) {
            // Nothing was called, read or written FROM the router's frame
            // (no Permit2, no token, no WBNB deposit, no pool lookup).
            assertTrue(acc[i].accessor != address(router), "router made an external access");
            if (acc[i].account == address(router)) entered = true;
        }
        assertTrue(entered, "the router call was recorded");
        assertEq(alice.balance, bnb);
    }

    /// Output tokens of 0, 2, 6, 8, 18 and 24 decimals (pool sizes scaled to
    /// the decimals), any fee 0..MAX, V2 and V3: fee == floor(out * feeBps /
    /// 10000), fee + received == out, never above MAX of the output, never
    /// more than 1 base unit under the exact rate, router empty.
    function testFuzz_C2_feeMath_acrossDecimals(uint256 decSeed, uint256 amount, uint256 feeBps, bool useV3) public {
        uint8[6] memory decs = [0, 2, 6, 8, 18, 24];
        uint8 d = decs[decSeed % 6];
        feeBps = bound(feeBps, 0, MAX_FEE);
        amount = bound(amount, 1e9, 1e22);
        MockERC20 T = new MockERC20("T", d);
        // 1e6 whole T against 1e24 A in the pair; V3 at 10^d T per 1e18 A.
        seedV2(address(A), address(T), 1e24, 1e6 * 10 ** d);
        UvRouter.Hop memory h = v2Hop(address(T));
        if (useV3) {
            bool aIs0 = address(A) < address(T);
            (uint256 num, uint256 den) = aIs0 ? (10 ** d, uint256(1e18)) : (uint256(1e18), 10 ** d);
            address pool = v3p.deploy(address(A), address(T), 100, num, den);
            A.mint(pool, 1e26);
            T.mint(pool, 1e12 * 10 ** d);
            h = v3Hop(0, 100, address(T));
        }
        UvRouter.SwapParams memory p = params1(h, 1, bob);
        p.feeBps = feeBps;
        ISignatureTransfer.PermitTransferFrom memory pm = permitFor(address(A), amount, 3);
        bytes memory sig = sign(aliceKey, router, pm, p);
        try router.swapWithPermit2(pm, alice, p, sig) returns (uint256 got) {
            uint256 fee = T.balanceOf(feeTo);
            uint256 out = got + fee;
            assertEq(T.balanceOf(bob), got);
            assertEq(fee, out * feeBps / 10_000, "floor(out * feeBps / 1e4)");
            assertLe(fee * 10_000, out * MAX_FEE, "never above MAX");
            assertLt(out * feeBps - fee * 10_000, 10_000, "under by less than one unit");
            assertEq(T.balanceOf(address(router)), 0);
            assertRouterEmpty();
        } catch (bytes memory err) {
            // Only "too small to produce anything" may fail here.
            bytes4 sel = bytes4(err);
            assertTrue(sel == UvRouter.NoOutput.selector || sel == UvRouter.TooLittleReceived.selector, "unexpected");
        }
    }

    /// minOut is compared with what arrives AFTER the fee: signing the
    /// pre-fee output as minOut reverts whenever a fee is taken; net passes,
    /// net + 1 does not.
    function testFuzz_C2_minOut_isAfterFee(uint256 feeBps, uint256 amount) public {
        feeBps = bound(feeBps, 1, MAX_FEE);
        amount = bound(amount, 1e15, 1e21);
        (uint256 rA, uint256 rB) = reserves(address(A), address(B));
        uint256 gross = v2Out(amount, rA, rB);
        uint256 net = gross - gross * feeBps / 10_000;
        vm.assume(net < gross);
        UvRouter.SwapParams memory p = params1(v2Hop(address(B)), gross, alice);
        p.feeBps = feeBps;
        ISignatureTransfer.PermitTransferFrom memory pm = permitFor(address(A), amount, 0);
        bytes memory sig = sign(aliceKey, router, pm, p);
        vm.expectRevert(abi.encodeWithSelector(UvRouter.TooLittleReceived.selector, net, gross));
        router.swapWithPermit2(pm, alice, p, sig);
        p.minOut = net + 1;
        sig = sign(aliceKey, router, pm, p);
        vm.expectRevert(abi.encodeWithSelector(UvRouter.TooLittleReceived.selector, net, net + 1));
        router.swapWithPermit2(pm, alice, p, sig);
        p.minOut = net;
        sig = sign(aliceKey, router, pm, p);
        assertEq(router.swapWithPermit2(pm, alice, p, sig), net);
    }

    /// A-01 shape where the stalled token is ALSO the output token
    /// (A -> B -> C -> B, the B -> C pool fills half): the unswapped B is
    /// part of the measured output and pays the signed fee there; nothing
    /// reaches the fee-free tokenOut refund.
    function testFuzz_C2_leftoverEqualToTokenOut_paysSignedFee(uint256 feeBps) public {
        feeBps = bound(feeBps, 0, MAX_FEE);
        MiniV3Pool(router.poolFor(address(B), v3Hop(1, 3000, address(C)))).setMode(4);
        uint256 amount = 1e21;
        (uint256 rA, uint256 rB) = reserves(address(A), address(B));
        uint256 b = v2Out(amount, rA, rB);
        UvRouter.SwapParams memory p;
        p.hops = new UvRouter.Hop[](3);
        p.hops[0] = v2Hop(address(B));
        p.hops[1] = v3Hop(1, 3000, address(C));
        p.hops[2] = v2Hop(address(B));
        (p.tokenOut, p.minOut, p.recipient, p.feeBps) = (address(B), 1, bob, feeBps);
        uint256 aliceB = B.balanceOf(alice);
        uint256 got = swapAs(aliceKey, address(A), amount, 0, p);
        uint256 fee = B.balanceOf(feeTo);
        uint256 out = got + fee;
        assertGe(out, b - b / 2, "the stalled half is in the output");
        assertEq(fee, out * feeBps / 10_000);
        assertEq(B.balanceOf(alice), aliceB, "no fee-free B refund to the payer");
        assertEq(C.balanceOf(feeTo), 0);
        assertRouterEmpty();
    }

    /// Two intermediates left over at once (both V3 hops fill half): each
    /// refund pays the signed fee, the output pays it, nothing else goes to
    /// the fee recipient and the payer's fee-free refunds are only tokenIn.
    function testFuzz_C2_twoLeftoverIntermediates(uint256 feeBps) public {
        feeBps = bound(feeBps, 0, MAX_FEE);
        MiniV3Pool(router.poolFor(address(A), v3Hop(0, 500, address(B)))).setMode(4);
        MiniV3Pool(router.poolFor(address(B), v3Hop(1, 3000, address(C)))).setMode(4);
        UvRouter.SwapParams memory p = params2(v3Hop(0, 500, address(B)), v3Hop(1, 3000, address(C)), 1, bob);
        p.feeBps = feeBps;
        uint256 a0 = A.balanceOf(alice);
        uint256 amount = 1e20;
        uint256 got = swapAs(aliceKey, address(A), amount, 0, p);
        // Half the input was never swapped: back in full, no fee.
        assertEq(A.balanceOf(alice), a0 - amount + (amount - amount / 2));
        assertEq(A.balanceOf(feeTo), 0, "unspent input is never charged");
        uint256 bFee = B.balanceOf(feeTo);
        uint256 bLeft = B.balanceOf(alice) + bFee;
        assertGt(bLeft, 0);
        assertEq(bFee, bLeft * feeBps / 10_000, "intermediate refund at the signed rate");
        uint256 cFee = C.balanceOf(feeTo);
        assertEq(cFee, (got + cFee) * feeBps / 10_000);
        assertRouterEmpty();
    }

    /// B-1's fee-free tokenOut refund cannot carry output around the fee: an
    /// unwrap recipient that wraps and returns everything to the router
    /// mid-swap fails minOut (it kept nothing); with the fee already taken
    /// on the whole output there is nothing to dodge either way.
    function test_C2_tokenOutRefund_cannotDodgeFee() public {
        BounceRecipient r = new BounceRecipient(address(weth), address(router));
        UvRouter.SwapParams memory p = params1(v2Hop(address(weth)), 1, address(r));
        p.unwrapNative = true;
        p.feeBps = 50;
        ISignatureTransfer.PermitTransferFrom memory pm = permitFor(address(A), 1e21, 0);
        bytes memory sig = sign(aliceKey, router, pm, p);
        vm.expectRevert(abi.encodeWithSelector(UvRouter.TooLittleReceived.selector, 0, 1));
        router.swapWithPermit2(pm, alice, p, sig);
    }

    // ------------------------------------------------------------------
    // 3. Native path
    // ------------------------------------------------------------------

    /// swapNative: exactly msg.value leaves the caller, the fee is the
    /// caller's own argument on the whole output, nothing stays behind.
    function testFuzz_C3_native_valueAndFee(uint256 value, uint256 feeBps, bool v3) public {
        value = bound(value, 1e9, 1e20);
        feeBps = bound(feeBps, 0, MAX_FEE);
        UvRouter.SwapParams memory p =
            v3 ? params1(v3Hop(0, 2500, address(B)), 1, bob) : params1(v2Hop(address(A)), 1, bob);
        p.feeBps = feeBps;
        MockERC20 out = MockERC20(p.tokenOut);
        uint256 bnb = alice.balance;
        uint256 bob0 = out.balanceOf(bob);
        vm.prank(alice);
        uint256 got = router.swapNative{value: value}(p, block.timestamp);
        assertEq(alice.balance, bnb - value, "exactly msg.value");
        uint256 fee = out.balanceOf(feeTo);
        assertEq(out.balanceOf(bob) - bob0, got);
        assertEq(fee, (got + fee) * feeBps / 10_000);
        assertEq(weth.balanceOf(feeTo), 0, "no fee on the input side");
        assertRouterEmpty();
    }

    /// The Permit2 entry point takes no BNB (a stray value cannot be mixed
    /// into a signed swap), and a zero-value native call is refused.
    function test_C3_permitPathNotPayable_zeroValueRefused() public {
        UvRouter.SwapParams memory p = params1(v2Hop(address(B)), 1, alice);
        ISignatureTransfer.PermitTransferFrom memory pm = permitFor(address(A), 1e20, 0);
        bytes memory sig = sign(aliceKey, router, pm, p);
        vm.prank(alice);
        (bool ok,) = address(router).call{value: 1}(abi.encodeCall(UvRouter.swapWithPermit2, (pm, alice, p, sig)));
        assertFalse(ok, "swapWithPermit2 accepted value");
        UvRouter.SwapParams memory n = params1(v2Hop(address(A)), 1, alice);
        vm.prank(alice);
        vm.expectRevert(UvRouter.NoOutput.selector);
        router.swapNative{value: 0}(n, block.timestamp);
    }

    /// A signed (Permit2) swap cannot be replayed through the native path
    /// with another fee: swapNative only ever spends its own msg.value.
    function test_C3_nativeNeverTouchesPermit2() public {
        UvRouter.SwapParams memory n = params1(v2Hop(address(A)), 1, eve);
        n.feeBps = 0;
        uint256 a0 = weth.balanceOf(alice);
        vm.deal(eve, 1 ether);
        vm.expectCall(address(permit2), bytes(""), 0);
        vm.prank(eve);
        router.swapNative{value: 1 ether}(n, block.timestamp);
        assertEq(weth.balanceOf(alice), a0);
    }
}
