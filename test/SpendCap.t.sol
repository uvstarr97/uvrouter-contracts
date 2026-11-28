// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {Vm} from "forge-std/Vm.sol";
import {console} from "forge-std/Test.sol";
import {UvRouter} from "../src/UvRouter.sol";
import {UvSpendCapEnforcer} from "../src/UvSpendCapEnforcer.sol";
import {Local} from "./utils/Local.sol";
import {HookToken} from "./utils/Mocks.sol";

/// Stands in for the DelegationManager: the hooks, then the delegator's call,
/// all reverting together (DF's default exec type).
contract MockManager {
    Vm constant vm = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));

    function redeem(UvSpendCapEnforcer e, bytes calldata terms, bytes32 h, address delegator, bytes calldata exec)
        external
    {
        e.beforeAllHook(terms, "", bytes32(0), exec, h, delegator, msg.sender);
        e.beforeHook(terms, "", bytes32(0), exec, h, delegator, msg.sender);
        vm.prank(delegator);
        (bool ok, bytes memory ret) = address(bytes20(exec[:20])).call(exec[52:]);
        if (!ok) {
            assembly {
                revert(add(ret, 32), mload(ret))
            }
        }
        e.afterHook(terms, "", bytes32(0), exec, h, delegator, msg.sender);
        e.afterAllHook(terms, "", bytes32(0), exec, h, delegator, msg.sender);
    }
}

contract SpendCapTest is Local {
    UvSpendCapEnforcer enforcer;
    MockManager dm;
    bytes32 constant H = keccak256("delegation 1");
    bytes32 constant SINGLE_DEFAULT = bytes32(0);
    uint256 constant CAP_A = 100 ether;

    event Spent(
        address indexed delegationManager,
        bytes32 indexed delegationHash,
        address indexed token,
        address delegator,
        uint256 amount,
        uint256 total
    );

    function setUp() public override {
        super.setUp();
        enforcer = new UvSpendCapEnforcer();
        dm = new MockManager();
        vm.startPrank(alice);
        A.approve(address(router), type(uint256).max);
        tax.approve(address(router), type(uint256).max);
        vm.stopPrank();
    }

    function _terms2(address t0, uint256 c0, address t1, uint256 c1) internal view returns (bytes memory) {
        UvSpendCapEnforcer.TokenCap[] memory l = new UvSpendCapEnforcer.TokenCap[](2);
        l[0] = UvSpendCapEnforcer.TokenCap(t0, c0);
        l[1] = UvSpendCapEnforcer.TokenCap(t1, c1);
        return abi.encode(UvSpendCapEnforcer.Terms({router: address(router), caps: l}));
    }

    function _terms() internal view returns (bytes memory) {
        return _terms2(address(A), CAP_A, address(tax), 50 ether);
    }

    function _exec(address tokenIn, uint256 amountIn) internal view returns (bytes memory) {
        UvRouter.SwapParams memory p = params1(v2Hop(address(B)), 1, alice);
        return abi.encodePacked(
            address(router),
            uint256(0),
            abi.encodeCall(UvRouter.swapWithAllowance, (tokenIn, amountIn, p, block.timestamp))
        );
    }

    function _hook(bytes memory terms, bytes32 h, bytes memory exec) internal {
        enforcer.beforeHook(terms, "", SINGLE_DEFAULT, exec, h, alice, address(this));
    }

    function _redeem(bytes32 h, address tokenIn, uint256 amountIn) internal {
        dm.redeem(enforcer, _terms(), h, alice, _exec(tokenIn, amountIn));
    }

    // ------------------------------------------------------------------
    // Counting
    // ------------------------------------------------------------------

    function test_withinCap_countsAndEmits() public {
        vm.expectEmit(address(enforcer));
        emit Spent(address(this), H, address(A), alice, 30 ether, 30 ether);
        _hook(_terms(), H, _exec(address(A), 30 ether));
        vm.expectEmit(address(enforcer));
        emit Spent(address(this), H, address(A), alice, 70 ether, 100 ether);
        _hook(_terms(), H, _exec(address(A), 70 ether));
        assertEq(enforcer.spent(address(this), H, address(A)), CAP_A);
    }

    function test_gas_beforeHook() public {
        bytes memory t = _terms();
        bytes memory e = _exec(address(A), 1 ether);
        uint256 g = gasleft();
        enforcer.beforeHook(t, "", SINGLE_DEFAULT, e, H, alice, address(this));
        console.log("gas beforeHook, first spend of a token (2 caps):", g - gasleft());
        g = gasleft();
        enforcer.beforeHook(t, "", SINGLE_DEFAULT, e, H, alice, address(this));
        console.log("gas beforeHook, later spend:", g - gasleft());
    }

    function test_exactCap_thenOneWeiMore_reverts() public {
        _hook(_terms(), H, _exec(address(A), CAP_A));
        vm.expectRevert(abi.encodeWithSelector(UvSpendCapEnforcer.OverCap.selector, address(A), CAP_A + 1, CAP_A));
        _hook(_terms(), H, _exec(address(A), 1));
    }

    function test_singleSwapOverCap_reverts() public {
        vm.expectRevert(abi.encodeWithSelector(UvSpendCapEnforcer.OverCap.selector, address(A), CAP_A + 1, CAP_A));
        _hook(_terms(), H, _exec(address(A), CAP_A + 1));
    }

    /// The whole point: alice's allowance to UvRouter is unlimited and her
    /// balance is 1e25, yet the delegation sells at most CAP_A of A.
    function test_unlimitedAllowance_capStillHolds() public {
        assertEq(A.allowance(alice, address(router)), type(uint256).max);
        uint256 before = A.balanceOf(alice);
        _redeem(H, address(A), 60 ether);
        _redeem(H, address(A), 40 ether);
        vm.expectRevert(abi.encodeWithSelector(UvSpendCapEnforcer.OverCap.selector, address(A), CAP_A + 1, CAP_A));
        _redeem(H, address(A), 1);
        assertEq(before - A.balanceOf(alice), CAP_A);
        assertEq(enforcer.spent(address(dm), H, address(A)), CAP_A);
    }

    function test_tokensCountedSeparately() public {
        _hook(_terms(), H, _exec(address(A), CAP_A));
        _hook(_terms(), H, _exec(address(tax), 50 ether));
        assertEq(enforcer.spent(address(this), H, address(A)), CAP_A);
        assertEq(enforcer.spent(address(this), H, address(tax)), 50 ether);
        vm.expectRevert(
            abi.encodeWithSelector(UvSpendCapEnforcer.OverCap.selector, address(tax), 50 ether + 1, 50 ether)
        );
        _hook(_terms(), H, _exec(address(tax), 1));
    }

    function test_delegationsCountedSeparately() public {
        bytes32 h2 = keccak256("delegation 2");
        _hook(_terms(), H, _exec(address(A), CAP_A));
        _hook(_terms(), h2, _exec(address(A), CAP_A));
        assertEq(enforcer.spent(address(this), h2, address(A)), CAP_A);
    }

    /// Another caller writes only under its own address: it can neither
    /// spend alice's budget nor reset it.
    function test_otherCaller_ownNamespace() public {
        _hook(_terms(), H, _exec(address(A), 60 ether));
        vm.prank(eve);
        enforcer.beforeHook(_terms(), "", SINGLE_DEFAULT, _exec(address(A), CAP_A), H, alice, eve);
        assertEq(enforcer.spent(eve, H, address(A)), CAP_A);
        assertEq(enforcer.spent(address(this), H, address(A)), 60 ether);
        _hook(_terms(), H, _exec(address(A), 40 ether));
    }

    /// A reverted execution rolls the counter back with it.
    function test_revertedExecution_rollsBack() public {
        _redeem(H, address(A), 30 ether);
        UvRouter.SwapParams memory p = params1(v2Hop(address(B)), type(uint128).max, alice);
        bytes memory exec = abi.encodePacked(
            address(router),
            uint256(0),
            abi.encodeCall(UvRouter.swapWithAllowance, (address(A), 70 ether, p, block.timestamp))
        );
        vm.expectPartialRevert(UvRouter.TooLittleReceived.selector);
        dm.redeem(enforcer, _terms(), H, alice, exec);
        assertEq(enforcer.spent(address(dm), H, address(A)), 30 ether);
        _redeem(H, address(A), 70 ether);
        assertEq(enforcer.spent(address(dm), H, address(A)), CAP_A);
    }

    function test_overflow_reverts() public {
        bytes memory t = _terms2(address(A), type(uint256).max, address(tax), 1);
        _hook(t, H, _exec(address(A), type(uint256).max));
        vm.expectRevert(abi.encodeWithSignature("Panic(uint256)", 0x11));
        _hook(t, H, _exec(address(A), 1));
    }

    /// Fee-on-transfer input: the cap counts amountIn, which is exactly what
    /// leaves alice (the pool gets 5% less).
    function test_feeOnTransfer_countsUserOutflow() public {
        uint256 before = tax.balanceOf(alice);
        _redeem(H, address(tax), 50 ether);
        assertEq(before - tax.balanceOf(alice), 50 ether);
        assertEq(enforcer.spent(address(dm), H, address(tax)), 50 ether);
    }

    /// A relocated SwapParams does not move tokenIn or amountIn: they are
    /// fixed head words, and the router pulls exactly the counted amount.
    function test_nonCanonicalEncoding_countsWhatTheRouterPulls() public {
        UvRouter.SwapParams memory p = params1(v2Hop(address(B)), 1, alice);
        bytes memory c = abi.encodeCall(UvRouter.swapWithAllowance, (address(A), 10 ether, p, block.timestamp));
        // SwapParams offset 0x80 -> 0xa0, with a junk word in between.
        bytes memory moved = bytes.concat(
            _slice(c, 0, 68), bytes32(uint256(0xa0)), _slice(c, 100, 132), bytes32(0), _slice(c, 132, c.length)
        );
        uint256 before = A.balanceOf(alice);
        dm.redeem(enforcer, _terms(), H, alice, abi.encodePacked(address(router), uint256(0), moved));
        assertEq(before - A.balanceOf(alice), 10 ether);
        assertEq(enforcer.spent(address(dm), H, address(A)), 10 ether);
    }

    /// An address word with dirty high bits: refused, as UvRouter refuses it.
    function test_dirtyTokenWord_refused() public {
        bytes memory c = _exec(address(A), 1 ether);
        c[56] = 0x01;
        vm.expectRevert();
        _hook(_terms(), H, c);
        vm.prank(alice);
        (bool ok,) = address(router).call(_slice(c, 52, c.length));
        assertFalse(ok);
    }

    /// A re-entrant redemption from inside the swap sees the counter already
    /// raised by the outer one (the hook writes before the execution runs).
    function test_reentrantRedemption_seesOuterSpend() public {
        HookToken hk = new HookToken();
        seedV2(address(hk), address(B), 1e24, 1e24);
        hk.mint(alice, 1e24);
        vm.prank(alice);
        hk.approve(address(router), type(uint256).max);
        bytes memory t = _terms2(address(hk), 100 ether, address(A), 1);
        bytes memory inner = abi.encodeCall(MockManager.redeem, (enforcer, t, H, alice, _exec(address(hk), 50 ether)));
        hk.setHook(address(dm), inner, address(router));
        dm.redeem(enforcer, t, H, alice, _exec(address(hk), 60 ether));
        assertFalse(hk.hookResult());
        assertEq(
            hk.hookReturn(),
            abi.encodeWithSelector(UvSpendCapEnforcer.OverCap.selector, address(hk), 110 ether, 100 ether)
        );
        assertEq(enforcer.spent(address(dm), H, address(hk)), 60 ether);
    }

    // ------------------------------------------------------------------
    // What is refused
    // ------------------------------------------------------------------

    function test_modes_onlySingleDefault() public {
        bytes memory e = _exec(address(A), 1 ether);
        // batch, try, delegatecall
        bytes32[3] memory bad = [bytes32(uint256(1) << 248), bytes32(uint256(1) << 240), bytes32(uint256(0xff) << 248)];
        for (uint256 i; i < bad.length; ++i) {
            vm.expectRevert(UvSpendCapEnforcer.BadMode.selector);
            enforcer.beforeHook(_terms(), "", bad[i], e, H, alice, address(this));
        }
        // Mode selector and payload bytes are not checked (as the floor).
        enforcer.beforeHook(_terms(), "", bytes32(uint256(1)), e, H, alice, address(this));
    }

    function test_executionShape() public {
        UvRouter.SwapParams memory p = params1(v2Hop(address(B)), 1, alice);
        bytes memory c = abi.encodeCall(UvRouter.swapWithAllowance, (address(A), 1 ether, p, block.timestamp));
        bytes[6] memory bad = [
            abi.encodePacked(eve, uint256(0), c),
            abi.encodePacked(address(router), uint256(1), c),
            abi.encodePacked(address(router), uint256(0), abi.encodeCall(UvRouter.swapNative, (p, block.timestamp))),
            abi.encodePacked(address(router), uint256(0), bytes4(0x12345678), _slice(c, 4, c.length)),
            _slice(abi.encodePacked(address(router), uint256(0), c), 0, 119),
            abi.encodePacked(address(router), uint256(0))
        ];
        for (uint256 i; i < bad.length; ++i) {
            vm.expectRevert(UvSpendCapEnforcer.BadExecution.selector);
            _hook(_terms(), H, bad[i]);
        }
        _hook(_terms(), H, _slice(abi.encodePacked(address(router), uint256(0), c), 0, 120));
    }

    function test_swapWithPermit2_refused() public {
        bytes memory e =
            abi.encodePacked(address(router), uint256(0), UvRouter.swapWithPermit2.selector, new bytes(512));
        vm.expectRevert(UvSpendCapEnforcer.BadExecution.selector);
        _hook(_terms(), H, e);
    }

    function test_unlistedToken_refused() public {
        vm.expectRevert(abi.encodeWithSelector(UvSpendCapEnforcer.TokenNotListed.selector, address(B)));
        _hook(_terms(), H, _exec(address(B), 1));
    }

    function test_badTerms() public {
        UvSpendCapEnforcer.TokenCap[] memory none = new UvSpendCapEnforcer.TokenCap[](0);
        bytes[4] memory bad = [
            abi.encode(UvSpendCapEnforcer.Terms({router: address(router), caps: none})),
            _terms2(address(A), 1, address(A), 2),
            _terms2(address(A), 1, address(tax), 0),
            abi.encode(UvSpendCapEnforcer.Terms({router: address(0), caps: _one(address(A), 1)}))
        ];
        for (uint256 i; i < bad.length; ++i) {
            vm.expectRevert(UvSpendCapEnforcer.BadTerms.selector);
            _hook(bad[i], H, _exec(address(A), 1));
        }
        vm.expectRevert();
        _hook(hex"1234", H, _exec(address(A), 1));
    }

    function test_tooManyTokens_refused() public {
        UvSpendCapEnforcer.TokenCap[] memory l = new UvSpendCapEnforcer.TokenCap[](17);
        for (uint256 i; i < l.length; ++i) l[i] = UvSpendCapEnforcer.TokenCap({token: address(uint160(0x1000 + i)), cap: 1});
        vm.expectRevert(UvSpendCapEnforcer.BadTerms.selector);
        _hook(abi.encode(UvSpendCapEnforcer.Terms({router: address(router), caps: l})), H, _exec(address(A), 1));
    }

    function test_otherHooks_noState() public {
        bytes memory e = _exec(address(A), CAP_A);
        enforcer.beforeAllHook(_terms(), "", SINGLE_DEFAULT, e, H, alice, address(this));
        enforcer.afterHook(_terms(), "", SINGLE_DEFAULT, e, H, alice, address(this));
        enforcer.afterAllHook(_terms(), "", SINGLE_DEFAULT, e, H, alice, address(this));
        assertEq(enforcer.spent(address(this), H, address(A)), 0);
    }

    // ------------------------------------------------------------------
    // Fuzz
    // ------------------------------------------------------------------

    /// Any sequence: each spend passes iff the running total stays at or under the cap.
    function testFuzz_sequence(uint256 cap, uint256[8] memory amounts) public {
        cap = bound(cap, 1, 1e30);
        bytes memory t = _terms2(address(A), cap, address(tax), 1);
        uint256 total;
        for (uint256 i; i < amounts.length; ++i) {
            uint256 a = bound(amounts[i], 0, cap);
            if (total + a > cap) {
                vm.expectRevert(abi.encodeWithSelector(UvSpendCapEnforcer.OverCap.selector, address(A), total + a, cap));
                _hook(t, H, _exec(address(A), a));
            } else {
                _hook(t, H, _exec(address(A), a));
                total += a;
            }
            assertEq(enforcer.spent(address(this), H, address(A)), total);
        }
    }

    function testFuzz_tokenOrderIrrelevant(uint256 c0, uint256 c1, uint256 amount) public {
        c0 = bound(c0, 1, 1e30);
        c1 = bound(c1, 1, 1e30);
        amount = bound(amount, 0, 2e30);
        bytes32 h2 = keccak256("other");
        bool ok = amount <= c1;
        if (!ok) vm.expectRevert();
        _hook(_terms2(address(A), c0, address(tax), c1), H, _exec(address(tax), amount));
        if (!ok) vm.expectRevert();
        _hook(_terms2(address(tax), c1, address(A), c0), h2, _exec(address(tax), amount));
    }

    // ------------------------------------------------------------------

    function _one(address t, uint256 c) internal pure returns (UvSpendCapEnforcer.TokenCap[] memory l) {
        l = new UvSpendCapEnforcer.TokenCap[](1);
        l[0] = UvSpendCapEnforcer.TokenCap(t, c);
    }

    function _slice(bytes memory b, uint256 from, uint256 to) internal pure returns (bytes memory r) {
        r = new bytes(to - from);
        for (uint256 i; i < r.length; ++i) {
            r[i] = b[from + i];
        }
    }
}
