// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {ISignatureTransfer} from "permit2/src/interfaces/ISignatureTransfer.sol";
import {UvRouter} from "../src/UvRouter.sol";
import {Local} from "./utils/Local.sol";
import {
    MiniAeroFactory, MiniAeroPool, MiniCLFactory, MiniCLPool, HookToken, MockERC20, Clone
} from "./utils/Mocks.sol";

/// v1.2: Aerodrome classic (kinds 2, 3) and Slipstream CL (kind 4) on the local world.
contract V12Test is Local {
    // ------------------------------------------------------------------
    // Happy paths
    // ------------------------------------------------------------------

    function test_aeroVolatile_pricedByThePool() public {
        uint256 amount = 1e21;
        MiniAeroPool pool = MiniAeroPool(router.poolFor(address(A), aeroHop(false, address(B))));
        uint256 gross = pool.getAmountOut(amount, address(A));
        UvRouter.SwapParams memory p = params1(aeroHop(false, address(B)), 1, alice);
        uint256 got = swapAs(aliceKey, address(A), amount, 0, p);
        assertEq(got, gross - gross * FEE_BPS / 10_000);
        assertEq(B.balanceOf(feeTo), gross * FEE_BPS / 10_000);
        assertEq(A.balanceOf(alice), 1e25 - amount);
        assertRouterEmpty();
    }

    function test_aeroStable_isASeparatePool() public {
        address vol = router.poolFor(address(A), aeroHop(false, address(B)));
        address st = router.poolFor(address(A), aeroHop(true, address(B)));
        assertTrue(vol != st);
        assertTrue(MiniAeroPool(st).stable());
        assertFalse(MiniAeroPool(vol).stable());
        uint256 gross = MiniAeroPool(st).getAmountOut(1e20, address(A));
        assertEq(gross, 1e20 - 1e20 * 5 / 10_000, "stable fee from the factory");
        UvRouter.SwapParams memory p = params1(aeroHop(true, address(B)), gross - gross * FEE_BPS / 10_000, bob);
        assertEq(swapAs(aliceKey, address(A), 1e20, 0, p), gross - gross * FEE_BPS / 10_000);
        assertRouterEmpty();
    }

    function test_cl_uniswapCallback() public {
        B.mint(alice, 1e20);
        UvRouter.SwapParams memory p = params1(clHop(10, address(C)), 1, alice);
        uint256 got = swapAs(aliceKey, address(B), 1e20, 0, p);
        assertEq(got, 1e20 - 1e20 * FEE_BPS / 10_000);
        assertRouterEmpty();
    }

    /// Hand-offs between kinds: pair to pair (input pushed to the next pool) and through the router.
    function test_mixedPaths_pairToPairAndCallback() public {
        UvRouter.SwapParams memory p = params2(clHop(100, address(B)), aeroHop(false, address(weth)), 1, alice);
        assertGt(swapAs(aliceKey, address(A), 1e20, 0, p), 0);
        assertRouterEmpty();
        p = params2(v2Hop(address(B)), aeroHop(false, address(weth)), 1, alice);
        assertGt(swapAs(aliceKey, address(A), 1e20, 1, p), 0);
        assertRouterEmpty();
        p = params2(aeroHop(true, address(B)), clHop(10, address(C)), 1, alice);
        assertGt(swapAs(aliceKey, address(A), 1e20, 2, p), 0);
        assertRouterEmpty();
        p = params2(aeroHop(false, address(B)), v3Hop(1, 3000, address(C)), 1, alice);
        assertGt(swapAs(aliceKey, address(A), 1e20, 3, p), 0);
        assertRouterEmpty();
    }

    /// B recurs as an intermediate, which is allowed (only tokenIn may not recur).
    function test_fourKindsInOnePath() public {
        UvRouter.SwapParams memory p;
        p.hops = new UvRouter.Hop[](4);
        p.hops[0] = aeroHop(false, address(B));
        p.hops[1] = v2Hop(address(C));
        p.hops[2] = clHop(10, address(B));
        p.hops[3] = aeroHop(false, address(weth));
        p.tokenOut = address(weth);
        p.minOut = 1;
        p.recipient = alice;
        p.feeBps = FEE_BPS;
        p.unwrapNative = true;
        uint256 before = alice.balance;
        uint256 got = swapAs(aliceKey, address(A), 1e20, 0, p);
        assertEq(alice.balance - before, got);
        assertRouterEmpty();
    }

    /// The first Aerodrome pool is paid directly on both pull paths.
    function test_aeroFirstHop_inputGoesStraightToThePool() public {
        address pool = router.poolFor(address(A), aeroHop(false, address(B)));
        UvRouter.SwapParams memory p = params1(aeroHop(false, address(B)), 1, alice);
        vm.prank(alice);
        A.approve(address(router), 1e20);
        vm.expectCall(address(A), abi.encodeCall(A.transferFrom, (alice, pool, 1e20)));
        vm.prank(alice);
        router.swapWithAllowance(address(A), 1e20, p, block.timestamp);
        assertEq(A.allowance(alice, address(router)), 0);
        assertRouterEmpty();
    }

    function test_nativeIn_aero() public {
        UvRouter.SwapParams memory p = params1(aeroHop(false, address(B)), 1, alice);
        vm.prank(alice);
        assertGt(router.swapNative{value: 1e18}(p, block.timestamp), 0);
        assertRouterEmpty();
    }

    function test_partialClFill_refundsUnspentInput() public {
        MiniCLPool(router.poolFor(address(A), clHop(100, address(B)))).setMode(4);
        UvRouter.SwapParams memory p = params1(clHop(100, address(B)), 1, alice);
        swapAs(aliceKey, address(A), 1e20, 0, p);
        assertEq(A.balanceOf(alice), 1e25 - 5e19, "half came back, fee-free");
        assertRouterEmpty();
    }

    // ------------------------------------------------------------------
    // Pool derivation
    // ------------------------------------------------------------------

    function test_poolFor_matchesCloneFactories() public {
        address vol = router.poolFor(address(B), aeroHop(false, address(A)));
        assertEq(vol, _aeroPredict(address(aero), address(A), address(B), false));
        assertEq(MiniAeroPool(vol).factory(), address(aero));
        address c = router.poolFor(address(C), clHop(10, address(B)));
        assertEq(c, _clPredict(address(cl), address(B), address(C), 10));
        assertEq(MiniCLPool(c).factory(), address(cl));
    }

    function testFuzz_clPoolFor_isTheCloneAddress(uint24 ts) public {
        ts = uint24(bound(ts, 1, 2 ** 23 - 1));
        // forge-lint: disable-next-line(unsafe-typecast)
        address made = seedCL(address(A), address(C), int24(ts), 1, 1);
        assertEq(router.poolFor(address(A), clHop(ts, address(C))), made);
    }

    function test_badClAndAeroHops() public {
        UvRouter.SwapParams memory p = params1(clHop(0, address(B)), 1, alice);
        _expectNativeRevert(p, abi.encodeWithSelector(UvRouter.BadPath.selector));
        p = params1(clHop(2 ** 23, address(B)), 1, alice);
        _expectNativeRevert(p, abi.encodeWithSelector(UvRouter.BadPath.selector));
        p = params1(clHop(type(uint24).max, address(B)), 1, alice);
        _expectNativeRevert(p, abi.encodeWithSelector(UvRouter.BadPath.selector));
        p = params1(hop(2, 0, 1, address(B)), 1, alice);
        _expectNativeRevert(p, abi.encodeWithSelector(UvRouter.BadPath.selector));
        p = params1(hop(3, 0, 1, address(B)), 1, alice);
        _expectNativeRevert(p, abi.encodeWithSelector(UvRouter.BadPath.selector));
        p = params1(hop(2, 1, 0, address(B)), 1, alice);
        _expectNativeRevert(p, abi.encodeWithSelector(UvRouter.BadPath.selector));
        p = params1(hop(4, 1, 10, address(B)), 1, alice);
        _expectNativeRevert(p, abi.encodeWithSelector(UvRouter.BadPath.selector));
        p = params1(hop(5, 0, 0, address(B)), 1, alice);
        _expectNativeRevert(p, abi.encodeWithSelector(UvRouter.BadPath.selector));
        p = params1(hop(255, 0, 10, address(B)), 1, alice);
        _expectNativeRevert(p, abi.encodeWithSelector(UvRouter.BadPath.selector));
    }

    function test_noPoolAtDerivedCloneAddress() public {
        // No stable WETH/B pool and no CL WETH/B pool at spacing 10.
        UvRouter.SwapParams memory p = params1(aeroHop(true, address(B)), 1, alice);
        vm.prank(alice);
        vm.expectPartialRevert(UvRouter.NoPool.selector);
        router.swapNative{value: 1e18}(p, block.timestamp);
        p = params1(clHop(10, address(B)), 1, alice);
        vm.prank(alice);
        vm.expectPartialRevert(UvRouter.NoPool.selector);
        router.swapNative{value: 1e18}(p, block.timestamp);
    }

    /// A clone of the genuine implementation from an unconfigured factory is unreachable.
    function test_rogueFactories_unreachable() public {
        MiniAeroFactory ra = new MiniAeroFactory();
        address rp = ra.createPool(address(A), address(C), false);
        assertEq(ra.INIT_CODE_HASH() == aero.INIT_CODE_HASH(), false, "own implementation");
        vm.expectPartialRevert(UvRouter.NoPool.selector);
        router.poolFor(address(A), aeroHop(false, address(C)));
        assertTrue(rp.code.length > 0);

        // Same implementation, other deployer: a clone with the venue's own init hash.
        address clone = Clone.deploy(cl.poolImplementation(), keccak256(abi.encode(address(A), address(weth), int24(1))));
        assertTrue(clone != _clPredict(address(cl), address(A), address(weth), 1));
        vm.expectPartialRevert(UvRouter.NoPool.selector);
        router.poolFor(address(A), clHop(1, address(weth)));
        vm.prank(clone);
        vm.expectRevert(UvRouter.UnauthorizedCallback.selector);
        router.uniswapV3SwapCallback(1, 0, "");
    }

    // ------------------------------------------------------------------
    // Slipstream callback rules (same _expectedPool lifecycle as V3)
    // ------------------------------------------------------------------

    function test_clPoolAsksForMore_rejected() public {
        MiniCLPool(router.poolFor(address(A), clHop(100, address(B)))).setMode(1);
        _expectPermitRevert(params1(clHop(100, address(B)), 1, alice), UvRouter.BadCallbackAmount.selector);
    }

    function test_clPoolCallsBackTwice_rejected() public {
        MiniCLPool(router.poolFor(address(A), clHop(100, address(B)))).setMode(2);
        _expectPermitRevert(params1(clHop(100, address(B)), 1, alice), UvRouter.UnauthorizedCallback.selector);
    }

    function test_clPoolSkipsCallback_rejected() public {
        MiniCLPool(router.poolFor(address(A), clHop(100, address(B)))).setMode(3);
        _expectPermitRevert(params1(clHop(100, address(B)), 1, alice), UvRouter.UnauthorizedCallback.selector);
    }

    /// While the genuine CL pool pays out its output token H, H's hook calls the callback.
    function test_clMidSwapSpoofedCallback_rejected() public {
        HookToken h = new HookToken();
        address hp = seedCL(address(h), address(B), 50, 1, 1);
        B.mint(alice, 1e20);
        bool bIs0 = address(B) < address(h);
        (int256 d0, int256 d1) = bIs0 ? (int256(1e20), int256(0)) : (int256(0), int256(1e20));
        h.setHook(address(router), abi.encodeCall(UvRouter.uniswapV3SwapCallback, (d0, d1, "")), hp);
        swapAs(aliceKey, address(B), 1e20, 0, params1(clHop(50, address(h)), 1, alice));
        assertFalse(h.hookResult());
        assertEq(h.hookReturn(), abi.encodeWithSelector(UvRouter.UnauthorizedCallback.selector));
        assertRouterEmpty();
    }

    /// An Aerodrome pool that quotes more than its K allows makes the swap revert whole.
    function test_aeroPoolOverQuote_failsSafe() public {
        MiniAeroPool(router.poolFor(address(A), aeroHop(false, address(B)))).setLie(1e18);
        _expectPermitRevert(params1(aeroHop(false, address(B)), 1, alice), bytes4(0));
        assertEq(A.balanceOf(alice), 1e25);
    }

    function test_aeroTaxedInput_pricedOnArrival() public {
        address pool = seedAero(address(tax), address(B), false, 1e24, 1e24);
        (uint256 r0, uint256 r1,) = MiniAeroPool(pool).getReserves();
        uint256 arrived = 1e20 - 1e20 * 500 / 10_000;
        uint256 rIn = address(tax) < address(B) ? r0 : r1;
        uint256 rOut = address(tax) < address(B) ? r1 : r0;
        uint256 a = arrived - arrived * 30 / 10_000;
        uint256 gross = a * rOut / (rIn + a);
        UvRouter.SwapParams memory p = params1(aeroHop(false, address(B)), 1, alice);
        assertEq(swapAs(aliceKey, address(tax), 1e20, 0, p), gross - gross * FEE_BPS / 10_000);
        assertRouterEmpty();
    }

    // ------------------------------------------------------------------
    // Config
    // ------------------------------------------------------------------

    function test_constructor_rejectsZeroAeroOrClVenue() public {
        UvRouter.V2Venue[] memory v2s = new UvRouter.V2Venue[](0);
        UvRouter.V3Venue[] memory v3s = new UvRouter.V3Venue[](0);
        UvRouter.AeroVenue[] memory ae = new UvRouter.AeroVenue[](1);
        vm.expectRevert(UvRouter.BadConfig.selector);
        new UvRouter(address(permit2), address(weth), 5, feeTo, v2s, v3s, new address[](0), new uint256[](0), 1, ae, noCl());
        UvRouter.V3Venue[] memory c = new UvRouter.V3Venue[](1);
        vm.expectRevert(UvRouter.BadConfig.selector);
        new UvRouter(address(permit2), address(weth), 5, feeTo, v2s, v3s, new address[](0), new uint256[](0), 1, noAero(), c);
        vm.expectRevert(UvRouter.BadConfig.selector);
        new UvRouter(
            address(permit2), address(weth), 5, feeTo, v2s, v3s, new address[](0), new uint256[](0), 1, noAero(), new UvRouter.V3Venue[](257)
        );
    }

    function test_venueGetters() public view {
        assertEq(router.VERSION(), "1.2.0");
        (uint256 na, uint256 nc) = router.aeroClVenueCounts();
        assertEq(na, 1);
        assertEq(nc, 1);
        assertEq(router.aeroVenue(0).factory, address(aero));
        assertEq(router.aeroVenue(0).initCodeHash, aero.INIT_CODE_HASH());
        assertEq(router.clVenue(0).deployer, address(cl));
        (uint256 n2, uint256 n3) = router.venueCounts();
        assertEq(n2, 1);
        assertEq(n3, 2);
    }

    /// The witness type is unchanged: a v1.2 hop is hashed like any other.
    function test_witnessTypeUnchanged() public view {
        assertEq(
            router.WITNESS_TYPE(),
            "Swap(address tokenOut,uint256 minOut,address recipient,bool unwrapNative,uint256 feeBps,Hop[] hops)Hop(uint8 kind,uint8 venue,uint24 fee,address tokenOut)"
        );
    }

    // ------------------------------------------------------------------
    // Fuzz
    // ------------------------------------------------------------------

    function testFuzz_aeroAndCl_amounts(uint256 amount, uint8 route, uint256 feeBps) public {
        amount = bound(amount, 1e6, 1e23);
        feeBps = bound(feeBps, 0, MAX_FEE);
        route = route % 3;
        UvRouter.Hop memory h =
            route == 0 ? aeroHop(false, address(B)) : route == 1 ? aeroHop(true, address(B)) : clHop(100, address(B));
        UvRouter.SwapParams memory p = params1(h, 1, bob);
        p.feeBps = feeBps;
        address out = h.tokenOut;
        uint256 gross;
        if (route == 2) {
            gross = address(A) < address(B) ? amount * 2 : amount / 2;
        } else {
            address pool = router.poolFor(address(A), h);
            gross = MiniAeroPool(pool).getAmountOut(amount, address(A));
        }
        uint256 fee = gross * feeBps / 10_000;
        if (gross - fee == 0) return;
        p.minOut = gross - fee;
        uint256 got = swapAs(aliceKey, address(A), amount, 0, p);
        assertEq(got, gross - fee);
        assertEq(MockERC20(out).balanceOf(feeTo), fee);
        assertRouterEmpty();
    }

    function testFuzz_directClCallback_rejected(int256 d0, int256 d1) public {
        address pool = router.poolFor(address(A), clHop(100, address(B)));
        A.mint(address(router), 1e18);
        vm.prank(pool);
        vm.expectRevert(UvRouter.UnauthorizedCallback.selector);
        router.uniswapV3SwapCallback(d0, d1, "");
    }

    // ------------------------------------------------------------------

    function _aeroPredict(address f, address a, address b, bool stable) internal view returns (address) {
        (address t0, address t1) = a < b ? (a, b) : (b, a);
        return _create2(f, keccak256(abi.encodePacked(t0, t1, stable)), MiniAeroFactory(f).INIT_CODE_HASH());
    }

    function _clPredict(address f, address a, address b, int24 ts) internal view returns (address) {
        (address t0, address t1) = a < b ? (a, b) : (b, a);
        return _create2(f, keccak256(abi.encode(t0, t1, ts)), MiniCLFactory(f).INIT_CODE_HASH());
    }

    function _create2(address d, bytes32 salt, bytes32 h) internal pure returns (address) {
        return address(uint160(uint256(keccak256(abi.encodePacked(hex"ff", d, salt, h)))));
    }

    function _expectNativeRevert(UvRouter.SwapParams memory p, bytes memory err) internal {
        vm.prank(alice);
        vm.expectRevert(err);
        router.swapNative{value: 1e18}(p, block.timestamp);
    }

    function _expectPermitRevert(UvRouter.SwapParams memory p, bytes4 err) internal {
        ISignatureTransfer.PermitTransferFrom memory permit = permitFor(address(A), 1e18, 0);
        bytes memory sig = sign(aliceKey, router, permit, p);
        if (err == bytes4(0)) vm.expectRevert();
        else vm.expectRevert(err);
        router.swapWithPermit2(permit, alice, p, sig);
    }
}
