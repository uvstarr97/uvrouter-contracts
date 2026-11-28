// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {UvRouter} from "../src/UvRouter.sol";
import {UvPriceFloorEnforcer} from "../src/UvPriceFloorEnforcer.sol";
import {Local} from "./utils/Local.sol";
import {MockERC20, MockFeed} from "./utils/Mocks.sol";

/// UvPriceFloorEnforcer on the local world: hooks called as the DelegationManager
/// calls them, then the execution run from the delegator.
contract PriceFloorTest is Local {
    UvPriceFloorEnforcer enforcer;
    MockFeed seq;
    MockFeed feedA; // $2
    MockFeed feedB; // $1
    MockFeed feedC; // $1, token C has 6 decimals
    MockFeed feedW; // $100
    uint256 constant GRACE = 3600;
    bytes32 constant SINGLE_DEFAULT = bytes32(0);

    function setUp() public override {
        super.setUp();
        vm.warp(1_800_000_000);
        seq = new MockFeed(0, 0);
        seq.setStartedAt(block.timestamp - 2 days);
        enforcer = new UvPriceFloorEnforcer(address(seq), GRACE);
        feedA = new MockFeed(8, 2e8);
        feedB = new MockFeed(8, 1e8);
        feedC = new MockFeed(18, 1e18);
        feedW = new MockFeed(8, 100e8);
        vm.prank(alice);
        A.approve(address(router), type(uint256).max);
    }

    function _terms(uint16 tol) internal view returns (bytes memory) {
        UvPriceFloorEnforcer.TokenFeed[] memory l = new UvPriceFloorEnforcer.TokenFeed[](4);
        l[0] = UvPriceFloorEnforcer.TokenFeed(address(A), address(feedA), 1200);
        l[1] = UvPriceFloorEnforcer.TokenFeed(address(B), address(feedB), 86_400);
        l[2] = UvPriceFloorEnforcer.TokenFeed(address(C), address(feedC), 86_400);
        l[3] = UvPriceFloorEnforcer.TokenFeed(address(weth), address(feedW), 1200);
        return abi.encode(
            UvPriceFloorEnforcer.Terms({router: address(router), toleranceBps: tol, tokens: l, recipients: _alice()})
        );
    }

    function _alice() internal view returns (address[] memory r) {
        r = new address[](1);
        r[0] = alice;
    }

    function _exec(address tokenIn, uint256 amountIn, UvRouter.SwapParams memory p)
        internal
        view
        returns (bytes memory)
    {
        return abi.encodePacked(
            address(router), uint256(0), abi.encodeCall(UvRouter.swapWithAllowance, (tokenIn, amountIn, p, block.timestamp))
        );
    }

    function _before(bytes memory terms, bytes32 mode, bytes memory exec) internal view {
        enforcer.beforeHook(terms, "", mode, exec, bytes32(0), alice, address(this));
    }

    /// The hooks as DF runs them, then the delegator's call.
    function _redeem(bytes memory terms, uint256 amountIn, UvRouter.SwapParams memory p) internal returns (uint256) {
        bytes memory exec = _exec(address(A), amountIn, p);
        enforcer.beforeAllHook(terms, "", SINGLE_DEFAULT, exec, bytes32(0), alice, address(this));
        _before(terms, SINGLE_DEFAULT, exec);
        vm.prank(alice);
        uint256 got = router.swapWithAllowance(address(A), amountIn, p, block.timestamp);
        enforcer.afterHook(terms, "", SINGLE_DEFAULT, exec, bytes32(0), alice, address(this));
        enforcer.afterAllHook(terms, "", SINGLE_DEFAULT, exec, bytes32(0), alice, address(this));
        return got;
    }

    // ------------------------------------------------------------------

    function test_floor_sameDecimals() public view {
        // 10 A at $2 for B at $1, 1%: 19.8 B.
        assertEq(enforcer.floor(_terms(100), address(A), address(B), 10e18), 19.8e18);
    }

    function test_floor_acrossDecimals() public view {
        // 1 WETH ($100) for C (6 decimals, feed 18 decimals) at 0.5%: 99.5 C.
        assertEq(enforcer.floor(_terms(50), address(weth), address(C), 1e18), 99.5e6);
        // And back: 99.5 C at $1 for WETH: 0.995 * 0.995 WETH.
        assertEq(enforcer.floor(_terms(50), address(C), address(weth), 99.5e6), 0.990025e18);
    }

    function test_honestSwapAtTheFloor_passes() public {
        uint256 amount = 1e20;
        uint256 f = enforcer.floor(_terms(100), address(A), address(B), amount);
        UvRouter.SwapParams memory p = params1(v2Hop(address(B)), f, alice);
        uint256 got = _redeem(_terms(100), amount, p);
        assertGe(got, f);
        assertRouterEmpty();
    }

    /// The stolen-key attack: minOut = 1 through a thin pool the attacker seeded.
    function test_thinPoolMinOutOne_refused() public {
        seedAero(address(A), address(C), false, 1e24, 1e6); // 1 C for a million A
        UvRouter.SwapParams memory p = params1(aeroHop(false, address(C)), 1, alice);
        bytes memory exec = _exec(address(A), 1e20, p);
        vm.expectRevert(abi.encodeWithSelector(UvPriceFloorEnforcer.BelowFloor.selector, 1, 1e20));
        _before(_terms(100), SINGLE_DEFAULT, exec);
    }

    /// A minOut at the floor through a thin pool: the enforcer passes, UvRouter refuses.
    function test_thinPoolAtTheFloor_routerRefuses() public {
        seedAero(address(A), address(C), false, 1e24, 1e6);
        uint256 f = enforcer.floor(_terms(100), address(A), address(C), 1e20);
        UvRouter.SwapParams memory p = params1(aeroHop(false, address(C)), f, alice);
        _before(_terms(100), SINGLE_DEFAULT, _exec(address(A), 1e20, p));
        vm.prank(alice);
        vm.expectPartialRevert(UvRouter.TooLittleReceived.selector);
        router.swapWithAllowance(address(A), 1e20, p, block.timestamp);
    }

    function test_unwrapNativeOut_pricedAsWeth() public view {
        UvRouter.SwapParams memory p = params1(v2Hop(address(weth)), 1, alice);
        p.unwrapNative = true;
        p.minOut = enforcer.floor(_terms(0), address(A), address(weth), 1e20);
        assertEq(p.minOut, 2e18);
        _before(_terms(0), SINGLE_DEFAULT, _exec(address(A), 1e20, p));
    }

    // ------------------------------------------------------------------
    // Refusals
    // ------------------------------------------------------------------

    function test_modes_onlySingleDefault() public {
        bytes memory exec = _exec(address(A), 1e18, params1(v2Hop(address(B)), 2e18, alice));
        _before(_terms(0), SINGLE_DEFAULT, exec);
        bytes32[4] memory bad = [bytes32(hex"01"), bytes32(hex"0001"), bytes32(hex"ff"), bytes32(hex"0101")];
        for (uint256 i; i < bad.length; ++i) {
            vm.expectRevert(UvPriceFloorEnforcer.BadMode.selector);
            _before(_terms(0), bad[i], exec);
        }
        // Mode selector and payload bytes are not the enforcer's concern.
        _before(_terms(0), bytes32(uint256(1)), exec);
    }

    function test_execution_onlySwapWithAllowanceOnTheRouter() public {
        UvRouter.SwapParams memory p = params1(v2Hop(address(B)), 2e18, alice);
        bytes memory call = abi.encodeCall(UvRouter.swapWithAllowance, (address(A), 1e18, p, block.timestamp));
        vm.expectRevert(UvPriceFloorEnforcer.BadExecution.selector);
        _before(_terms(0), SINGLE_DEFAULT, abi.encodePacked(address(0xbad), uint256(0), call));
        vm.expectRevert(UvPriceFloorEnforcer.BadExecution.selector);
        _before(_terms(0), SINGLE_DEFAULT, abi.encodePacked(address(router), uint256(1), call));
        bytes memory native = abi.encodeCall(UvRouter.swapNative, (p, block.timestamp));
        vm.expectRevert(UvPriceFloorEnforcer.BadExecution.selector);
        _before(_terms(0), SINGLE_DEFAULT, abi.encodePacked(address(router), uint256(0), native));
        bytes memory approve = abi.encodeWithSignature("approve(address,uint256)", address(this), 1);
        vm.expectRevert(UvPriceFloorEnforcer.BadExecution.selector);
        _before(_terms(0), SINGLE_DEFAULT, abi.encodePacked(address(router), uint256(0), approve));
        vm.expectRevert(UvPriceFloorEnforcer.BadExecution.selector);
        _before(_terms(0), SINGLE_DEFAULT, abi.encodePacked(address(router), uint256(0), bytes3(0)));
        vm.expectRevert(UvPriceFloorEnforcer.BadExecution.selector);
        _before(_terms(0), SINGLE_DEFAULT, "");
    }

    function test_badTerms() public {
        bytes memory exec = _exec(address(A), 1e18, params1(v2Hop(address(B)), 2e18, alice));
        vm.expectRevert(UvPriceFloorEnforcer.BadTerms.selector);
        _before(_terms(10_000), SINGLE_DEFAULT, exec);
        UvPriceFloorEnforcer.TokenFeed[] memory none;
        bytes memory noRouter = abi.encode(UvPriceFloorEnforcer.Terms(address(0), 0, none, _alice()));
        vm.expectRevert(UvPriceFloorEnforcer.BadTerms.selector);
        _before(noRouter, SINGLE_DEFAULT, exec);
        vm.expectRevert();
        _before(hex"1234", SINGLE_DEFAULT, exec);
    }

    function test_unlistedTokens_refused() public {
        MockERC20 x = new MockERC20("X", 18);
        vm.expectRevert(abi.encodeWithSelector(UvPriceFloorEnforcer.TokenNotListed.selector, address(x)));
        _before(_terms(0), SINGLE_DEFAULT, _exec(address(x), 1e18, params1(v2Hop(address(B)), 1e30, alice)));
        vm.expectRevert(abi.encodeWithSelector(UvPriceFloorEnforcer.TokenNotListed.selector, address(x)));
        _before(_terms(0), SINGLE_DEFAULT, _exec(address(A), 1e18, params1(v2Hop(address(x)), 1e30, alice)));
    }

    function test_badAnswers_refused() public {
        bytes memory exec = _exec(address(A), 1e18, params1(v2Hop(address(B)), 2e18, alice));
        feedA.set(0, block.timestamp);
        vm.expectRevert(abi.encodeWithSelector(UvPriceFloorEnforcer.BadPrice.selector, address(feedA)));
        _before(_terms(0), SINGLE_DEFAULT, exec);
        feedA.set(-1, block.timestamp);
        vm.expectRevert(abi.encodeWithSelector(UvPriceFloorEnforcer.BadPrice.selector, address(feedA)));
        _before(_terms(0), SINGLE_DEFAULT, exec);
        feedA.set(type(int256).min, block.timestamp);
        vm.expectRevert(abi.encodeWithSelector(UvPriceFloorEnforcer.BadPrice.selector, address(feedA)));
        _before(_terms(0), SINGLE_DEFAULT, exec);
    }

    function test_stalePrices_refused() public {
        bytes memory exec = _exec(address(A), 1e18, params1(v2Hop(address(B)), 2e18, alice));
        feedA.set(2e8, block.timestamp - 1200);
        _before(_terms(0), SINGLE_DEFAULT, exec); // exactly maxAge old
        feedA.set(2e8, block.timestamp - 1201);
        vm.expectRevert(
            abi.encodeWithSelector(UvPriceFloorEnforcer.StalePrice.selector, address(feedA), block.timestamp - 1201)
        );
        _before(_terms(0), SINGLE_DEFAULT, exec);
        feedA.set(2e8, 0);
        vm.expectRevert(abi.encodeWithSelector(UvPriceFloorEnforcer.StalePrice.selector, address(feedA), 0));
        _before(_terms(0), SINGLE_DEFAULT, exec);
        feedA.set(2e8, block.timestamp + 1);
        vm.expectRevert(
            abi.encodeWithSelector(UvPriceFloorEnforcer.StalePrice.selector, address(feedA), block.timestamp + 1)
        );
        _before(_terms(0), SINGLE_DEFAULT, exec);
        // The output side has its own maxAge.
        feedA.set(2e8, block.timestamp);
        feedB.set(1e8, block.timestamp - 86_401);
        vm.expectPartialRevert(UvPriceFloorEnforcer.StalePrice.selector);
        _before(_terms(0), SINGLE_DEFAULT, exec);
    }

    function test_sequencer() public {
        bytes memory exec = _exec(address(A), 1e18, params1(v2Hop(address(B)), 2e18, alice));
        seq.set(1, block.timestamp); // down
        vm.expectRevert(UvPriceFloorEnforcer.SequencerDown.selector);
        _before(_terms(0), SINGLE_DEFAULT, exec);
        seq.set(0, block.timestamp);
        seq.setStartedAt(block.timestamp - GRACE); // back up, still in the grace period
        vm.expectRevert(UvPriceFloorEnforcer.SequencerDown.selector);
        _before(_terms(0), SINGLE_DEFAULT, exec);
        seq.setStartedAt(0);
        vm.expectRevert(UvPriceFloorEnforcer.SequencerDown.selector);
        _before(_terms(0), SINGLE_DEFAULT, exec);
        seq.setStartedAt(block.timestamp - GRACE - 1);
        _before(_terms(0), SINGLE_DEFAULT, exec);
        // No sequencer feed (BSC): not checked.
        UvPriceFloorEnforcer e = new UvPriceFloorEnforcer(address(0), 0);
        seq.set(1, block.timestamp);
        e.beforeHook(_terms(0), "", SINGLE_DEFAULT, exec, bytes32(0), alice, address(this));
    }

    function test_tooManyDecimals_refused() public {
        MockFeed huge = new MockFeed(37, 1e37);
        UvPriceFloorEnforcer.TokenFeed[] memory l = new UvPriceFloorEnforcer.TokenFeed[](2);
        l[0] = UvPriceFloorEnforcer.TokenFeed(address(A), address(huge), 1200);
        l[1] = UvPriceFloorEnforcer.TokenFeed(address(B), address(feedB), 1200);
        bytes memory terms = abi.encode(UvPriceFloorEnforcer.Terms(address(router), 0, l, _alice()));
        vm.expectRevert(abi.encodeWithSelector(UvPriceFloorEnforcer.BadPrice.selector, address(huge)));
        _before(terms, SINGLE_DEFAULT, _exec(address(A), 1, params1(v2Hop(address(B)), 1, alice)));
    }

    /// A non-canonical encoding: SwapParams one word further on, with a decoy
    /// minOut where a canonical encoding would have it. The enforcer reads the
    /// minOut UvRouter uses.
    function test_nonCanonicalEncoding_readsWhatTheRouterReads() public {
        uint256 f = enforcer.floor(_terms(100), address(A), address(B), 1e20);
        UvRouter.SwapParams memory p = params1(v2Hop(address(B)), 1, alice);
        bytes memory canon = abi.encodeCall(UvRouter.swapWithAllowance, (address(A), 1e20, p, block.timestamp));
        // sel | tokenIn | amountIn | offset 0xc0 | deadline | decoy tokenOut | decoy minOut = floor | params
        bytes memory shifted = bytes.concat(_slice(canon, 0, 68), bytes32(uint256(0xc0)), _slice(canon, 100, 132));
        shifted = bytes.concat(shifted, bytes32(uint256(uint160(address(B)))), bytes32(f), _slice(canon, 132, canon.length));
        vm.expectRevert(abi.encodeWithSelector(UvPriceFloorEnforcer.BelowFloor.selector, 1, 1e20));
        _before(_terms(100), SINGLE_DEFAULT, abi.encodePacked(address(router), uint256(0), shifted));
        // UvRouter reads the same minOut (1).
        vm.prank(alice);
        (bool ok, bytes memory ret) = address(router).call(shifted);
        assertTrue(ok);
        assertGt(abi.decode(ret, (uint256)), 0);
    }

    // ------------------------------------------------------------------
    // Review round 4 regressions
    // ------------------------------------------------------------------

    /// F-1: a fair minOut to a recipient the terms do not list is refused.
    function test_F1_unlistedRecipient_refused() public {
        uint256 f = enforcer.floor(_terms(100), address(A), address(B), 1e20);
        bytes memory exec = _exec(address(A), 1e20, params1(v2Hop(address(B)), f, eve));
        vm.expectRevert(abi.encodeWithSelector(UvPriceFloorEnforcer.BadRecipient.selector, eve));
        _before(_terms(100), SINGLE_DEFAULT, exec);
        _before(_terms(100), SINGLE_DEFAULT, _exec(address(A), 1e20, params1(v2Hop(address(B)), f, alice)));
    }

    /// F-2: a decoy struct at the canonical offset names alice; the real one, which UvRouter pays, names eve.
    function test_F2_relocatedStruct_recipientFromTheRealStruct() public {
        uint256 f = enforcer.floor(_terms(100), address(A), address(B), 1e20);
        bytes memory cd = abi.encodeCall(
            UvRouter.swapWithAllowance, (address(A), 1e20, params1(v2Hop(address(B)), f, alice), block.timestamp)
        );
        bytes memory cr = abi.encodeCall(
            UvRouter.swapWithAllowance, (address(A), 1e20, params1(v2Hop(address(B)), f, eve), block.timestamp)
        );
        bytes memory decoyTail = _slice(cd, 132, cd.length);
        bytes memory relocated = bytes.concat(
            _slice(cd, 0, 68),
            bytes32(uint256(0x80 + decoyTail.length)),
            _slice(cd, 100, 132),
            decoyTail,
            _slice(cr, 132, cr.length)
        );
        assertEq(_slice(relocated, 196, 228), abi.encode(alice), "a fixed-offset pin would read alice");
        vm.expectRevert(abi.encodeWithSelector(UvPriceFloorEnforcer.BadRecipient.selector, eve));
        _before(_terms(100), SINGLE_DEFAULT, abi.encodePacked(address(router), uint256(0), relocated));
    }

    function test_emptyRecipients_refused() public {
        UvPriceFloorEnforcer.TokenFeed[] memory l = new UvPriceFloorEnforcer.TokenFeed[](0);
        bytes memory terms = abi.encode(UvPriceFloorEnforcer.Terms(address(router), 0, l, new address[](0)));
        vm.expectRevert(UvPriceFloorEnforcer.BadTerms.selector);
        _before(terms, SINGLE_DEFAULT, _exec(address(A), 1e18, params1(v2Hop(address(B)), 2e18, alice)));
    }

    /// F-4: toleranceBps at most 500, maxAge at most 2 days, in beforeHook and floor().
    function test_F4_capsOnToleranceAndMaxAge() public {
        bytes memory exec = _exec(address(A), 1e20, params1(v2Hop(address(B)), 198e18, alice));
        _before(_terms(500), SINGLE_DEFAULT, exec);
        vm.expectRevert(UvPriceFloorEnforcer.BadTerms.selector);
        _before(_terms(501), SINGLE_DEFAULT, exec);
        vm.expectRevert(UvPriceFloorEnforcer.BadTerms.selector);
        enforcer.floor(_terms(9999), address(A), address(B), 1e20);

        feedA.set(2e8, block.timestamp - 365 days);
        vm.expectRevert(UvPriceFloorEnforcer.BadTerms.selector);
        _before(_withMaxAge(type(uint32).max), SINGLE_DEFAULT, exec);
        vm.expectRevert(UvPriceFloorEnforcer.BadTerms.selector);
        _before(_withMaxAge(2 days + 1), SINGLE_DEFAULT, exec);
        feedA.set(2e8, block.timestamp - 2 days);
        _before(_withMaxAge(2 days), SINGLE_DEFAULT, exec);
    }

    /// F-6: each token once.
    function test_F6_duplicateToken_refused() public {
        UvPriceFloorEnforcer.TokenFeed[] memory l = new UvPriceFloorEnforcer.TokenFeed[](3);
        l[0] = UvPriceFloorEnforcer.TokenFeed(address(A), address(feedA), 1200);
        l[1] = UvPriceFloorEnforcer.TokenFeed(address(B), address(feedB), 1200);
        l[2] = UvPriceFloorEnforcer.TokenFeed(address(A), address(feedW), 1200);
        bytes memory terms = abi.encode(UvPriceFloorEnforcer.Terms(address(router), 0, l, _alice()));
        vm.expectRevert(UvPriceFloorEnforcer.BadTerms.selector);
        _before(terms, SINGLE_DEFAULT, _exec(address(A), 1e18, params1(v2Hop(address(B)), 2e18, alice)));
        vm.expectRevert(UvPriceFloorEnforcer.BadTerms.selector);
        enforcer.floor(terms, address(A), address(B), 1e18);
    }

    /// F-7: floor() refuses router 0 like beforeHook.
    function test_F7_floorRefusesRouterZero() public {
        UvPriceFloorEnforcer.TokenFeed[] memory l = new UvPriceFloorEnforcer.TokenFeed[](2);
        l[0] = UvPriceFloorEnforcer.TokenFeed(address(A), address(feedA), 1200);
        l[1] = UvPriceFloorEnforcer.TokenFeed(address(B), address(feedB), 1200);
        bytes memory terms = abi.encode(UvPriceFloorEnforcer.Terms(address(0), 100, l, _alice()));
        vm.expectRevert(UvPriceFloorEnforcer.BadTerms.selector);
        enforcer.floor(terms, address(A), address(B), 1e20);
    }

    function _withMaxAge(uint32 maxAge) internal view returns (bytes memory) {
        UvPriceFloorEnforcer.TokenFeed[] memory l = new UvPriceFloorEnforcer.TokenFeed[](2);
        l[0] = UvPriceFloorEnforcer.TokenFeed(address(A), address(feedA), maxAge);
        l[1] = UvPriceFloorEnforcer.TokenFeed(address(B), address(feedB), 1200);
        return abi.encode(UvPriceFloorEnforcer.Terms(address(router), 100, l, _alice()));
    }

    function test_otherHooks_doNothing() public view {
        enforcer.beforeAllHook("", "", bytes32(type(uint256).max), "", bytes32(0), address(0), address(0));
        enforcer.afterHook("", "", bytes32(type(uint256).max), "", bytes32(0), address(0), address(0));
        enforcer.afterAllHook("", "", bytes32(type(uint256).max), "", bytes32(0), address(0), address(0));
    }

    // ------------------------------------------------------------------
    // Fuzz
    // ------------------------------------------------------------------

    struct Case {
        uint256 amountIn;
        uint256 minOut;
        uint256 pIn;
        uint256 pOut;
        uint8 decIn;
        uint8 decOut;
        uint8 fIn;
        uint8 fOut;
        uint16 tol;
    }

    /// beforeHook passes exactly when value(minOut) >= value(amountIn) * (1 - tol),
    /// checked against an independent formula on full scales.
    function testFuzz_floorIsExact(Case memory c) public {
        c.amountIn = bound(c.amountIn, 1, 1e24);
        c.minOut = bound(c.minOut, 1, 1e24);
        c.pIn = bound(c.pIn, 1, 1e12);
        c.pOut = bound(c.pOut, 1, 1e12);
        c.decIn = uint8(bound(c.decIn, 0, 18));
        c.decOut = uint8(bound(c.decOut, 0, 18));
        c.fIn = uint8(bound(c.fIn, 0, 18));
        c.fOut = uint8(bound(c.fOut, 0, 18));
        c.tol = uint16(bound(c.tol, 0, 500));
        address ti = address(new MockERC20("I", c.decIn));
        address to = address(new MockERC20("O", c.decOut));
        UvPriceFloorEnforcer.TokenFeed[] memory l = new UvPriceFloorEnforcer.TokenFeed[](2);
        // forge-lint: disable-next-line(unsafe-typecast)
        l[0] = UvPriceFloorEnforcer.TokenFeed(ti, address(new MockFeed(c.fIn, int256(c.pIn))), 60);
        // forge-lint: disable-next-line(unsafe-typecast)
        l[1] = UvPriceFloorEnforcer.TokenFeed(to, address(new MockFeed(c.fOut, int256(c.pOut))), 60);
        bytes memory terms = abi.encode(UvPriceFloorEnforcer.Terms(address(router), c.tol, l, _alice()));
        UvRouter.SwapParams memory p = params1(v2Hop(to), c.minOut, alice);

        // value(x) = x * p / 10^(d + f); both sides scaled by 10^(dIn+fIn+dOut+fOut).
        uint256 lhs = c.minOut * c.pOut * 10 ** (uint256(c.decIn) + c.fIn) * 10_000;
        uint256 rhs = c.amountIn * c.pIn * 10 ** (uint256(c.decOut) + c.fOut) * (10_000 - c.tol);
        if (lhs < rhs) {
            vm.expectRevert(abi.encodeWithSelector(UvPriceFloorEnforcer.BelowFloor.selector, c.minOut, c.amountIn));
        }
        _before(terms, SINGLE_DEFAULT, _exec(ti, c.amountIn, p));
        // floor() is the least minOut that passes.
        uint256 f = enforcer.floor(terms, ti, to, c.amountIn);
        p.minOut = f;
        if (f > 0) _before(terms, SINGLE_DEFAULT, _exec(ti, c.amountIn, p));
        if (f > 1) {
            p.minOut = f - 1;
            vm.expectPartialRevert(UvPriceFloorEnforcer.BelowFloor.selector);
            _before(terms, SINGLE_DEFAULT, _exec(ti, c.amountIn, p));
        }
    }

    /// Whatever route and minOut the agent picks, a swap that gets past the
    /// enforcer and UvRouter delivered at least the floor.
    function testFuzz_passingSwapDeliversTheFloor(uint256 amount, uint256 minOut, uint8 route, uint16 tol) public {
        amount = bound(amount, 1e12, 1e22);
        tol = uint16(bound(tol, 0, 500));
        route %= 4;
        if (route == 3) seedAero(address(A), address(C), false, 1e24, 1e6);
        UvRouter.Hop memory h = route == 0
            ? v2Hop(address(B))
            : route == 1 ? aeroHop(false, address(B)) : route == 2 ? clHop(100, address(B)) : aeroHop(false, address(C));
        uint256 f = enforcer.floor(_terms(tol), address(A), h.tokenOut, amount);
        minOut = bound(minOut, 1, f * 2 + 1);
        UvRouter.SwapParams memory p = params1(h, minOut, alice);
        bytes memory exec = _exec(address(A), amount, p);
        try this.callBefore(_terms(tol), exec) {}
        catch {
            assertLt(minOut, f);
            return;
        }
        vm.prank(alice);
        try router.swapWithAllowance(address(A), amount, p, block.timestamp) returns (uint256 got) {
            assertGe(got, f);
        } catch {}
    }

    function callBefore(bytes memory terms, bytes memory exec) external view {
        _before(terms, SINGLE_DEFAULT, exec);
    }

    function _slice(bytes memory b, uint256 from, uint256 to) internal pure returns (bytes memory r) {
        r = new bytes(to - from);
        for (uint256 i; i < r.length; ++i) {
            r[i] = b[from + i];
        }
    }
}
