// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {ISignatureTransfer} from "permit2/src/interfaces/ISignatureTransfer.sol";
import {UvRouter15} from "../../src/v15/UvRouter15.sol";
import {UvExecutor15} from "../../src/v15/UvExecutor15.sol";
import {MiniAeroPool, NoReturnToken, MockERC20} from "../utils/Mocks.sol";
import {Local15} from "./utils/Local15.sol";
import {Route15, IInf, IV4} from "./utils/Route15.sol";
import {PullVenue, PushVenue} from "./utils/Mocks15.sol";

/// One swap of every pool shape, splits, chains, native in and out, Permit2, fee and refunds.
contract Router15Test is Local15 {
    using Route15 for UvExecutor15.Step;

    function setUp() public {
        setUpWorld();
    }

    function _usdOut(uint256 wethIn) internal pure returns (uint256) {
        return wethIn * 3000e6 / 1e18;
    }

    function test_config() public view {
        assertEq(router.VERSION(), "1.5.0");
        assertEq(router.MIN_FEE_PPM(), FEE);
        assertEq(router.MAX_FEE_PPM(), 10_000);
        assertEq(address(router.WNATIVE()), address(weth));
        assertEq(address(router.PERMIT2()), permit2);
        assertEq(exec.ROUTER(), address(router));
        assertEq(router.owner(), owner);
        assertEq(router.feeRecipient(), feeTo);
        assertEq(router.WITNESS_TYPEHASH(), keccak256(bytes(router.WITNESS_TYPE())));
    }

    function test_constructor_refusals() public {
        address eoa = makeAddr("eoa");
        vm.expectRevert(UvRouter15.BadConfig.selector);
        new UvRouter15(eoa, address(weth), feeTo, owner, FEE);
        vm.expectRevert(UvRouter15.BadConfig.selector);
        new UvRouter15(permit2, eoa, feeTo, owner, FEE);
        vm.expectRevert(UvRouter15.BadConfig.selector);
        new UvRouter15(permit2, address(weth), address(0), owner, FEE);
        address next = vm.computeCreateAddress(address(this), vm.getNonce(address(this)));
        vm.expectRevert(UvRouter15.BadConfig.selector);
        new UvRouter15(permit2, address(weth), next, owner, FEE);
        vm.expectRevert(UvRouter15.BadConfig.selector);
        new UvRouter15(permit2, address(weth), feeTo, address(0), FEE);
        vm.expectRevert(UvRouter15.BadConfig.selector);
        new UvRouter15(permit2, address(weth), feeTo, owner, 10_001);
        vm.expectRevert(UvExecutor15.BadConfig.selector);
        new UvExecutor15(address(0), address(weth), permit2);
        vm.expectRevert(UvExecutor15.BadConfig.selector);
        new UvExecutor15(address(router), eoa, permit2);
        vm.expectRevert(UvExecutor15.BadConfig.selector);
        new UvExecutor15(address(router), address(weth), address(0));
    }

    /// A route that is not abi.encode(Step[]) is refused, and one cut short never runs.
    function test_malformed_route() public {
        UvRouter15.SwapParams memory p = params(
            address(usd),
            1,
            Route15.one(Route15.v3(address(v3WethUsd), address(weth), address(usd), 10_000, address(router)))
        );
        bytes memory good = p.route;
        p.route = "";
        vm.expectRevert(UvExecutor15.BadRoute.selector);
        swapAs(user, address(weth), 1e18, p);
        p.route = abi.encode(uint256(64), uint256(0));
        vm.expectRevert(UvExecutor15.BadRoute.selector);
        swapAs(user, address(weth), 1e18, p);
        p.route = abi.encode(uint256(32), type(uint256).max);
        vm.expectRevert(abi.encodeWithSelector(UvExecutor15.BadStep.selector, 0));
        swapAs(user, address(weth), 1e18, p);
        for (uint256 cut = 32; cut < good.length; cut += 32) {
            bytes memory r = new bytes(good.length - cut);
            for (uint256 i; i < r.length; ++i) {
                r[i] = good[i];
            }
            p.route = r;
            vm.expectRevert();
            swapAs(user, address(weth), 1e18, p);
        }
        // Array and step offsets pointing far away.
        for (uint256 w = 2; w < 4; ++w) {
            bytes memory r = bytes.concat(good);
            uint256 at = w == 2 ? 96 : 96 + 256;
            assembly {
                mstore(add(r, at), not(0))
            }
            p.route = r;
            vm.expectRevert();
            swapAs(user, address(weth), 1e18, p);
        }
        p.route = good;
        swapAs(user, address(weth), 1e18, p);
    }

    /// A contract caller may rewrite amountIn (byte 36) and minOut (byte 164) of a built call.
    function test_patch_offsets() public {
        UvRouter15.SwapParams memory p = _splitParams(6000);
        p.recipient = makeAddr("other");
        p.minOut = 2_900e6;
        bytes memory d = abi.encodeCall(UvRouter15.swapWithAllowance, (address(weth), 1e18, p, block.timestamp));
        assembly {
            mstore(add(d, 68), 700000000000000000)
            mstore(add(d, 196), 2030000000)
        }
        uint256 b = weth.balanceOf(user);
        vm.prank(user);
        (bool ok,) = address(router).call(d);
        assertTrue(ok);
        assertEq(b - weth.balanceOf(user), 0.7e18);
        assertGe(usd.balanceOf(p.recipient), 2_030e6);
    }

    function test_v2_pair() public {
        uint256 amount = 1e18;
        uint256 expect = v2Out(pairWethUsd, address(weth), amount);
        uint256 b = usd.balanceOf(user);
        uint256 got = swapAs(
            user,
            address(weth),
            amount,
            params(
                address(usd),
                1,
                Route15.one(Route15.v2(pairWethUsd, address(weth), address(usd), 10_000, V2_FEE_PPM, address(router)))
            )
        );
        assertEq(got, expect - feeOf(expect));
        assertEq(usd.balanceOf(user) - b, got);
        assertEq(usd.balanceOf(feeTo), feeOf(expect));
        assertClean();
    }

    function test_v2_fee_too_low_fails_on_the_pair() public {
        UvRouter15.SwapParams memory p = params(
            address(usd),
            1,
            Route15.one(Route15.v2(pairWethUsd, address(weth), address(usd), 10_000, 2_000, address(router)))
        );
        vm.expectRevert(bytes("K"));
        swapAs(user, address(weth), 1e18, p);
    }

    function test_solidly_pair() public {
        uint256 amount = 2e18;
        uint256 expect = MiniAeroPool(aeroWethUsd).getAmountOut(amount, address(weth));
        uint256 got = swapAs(
            user,
            address(weth),
            amount,
            params(
                address(usd),
                1,
                Route15.one(Route15.solidly(aeroWethUsd, address(weth), address(usd), 10_000, address(router)))
            )
        );
        assertEq(got, expect - feeOf(expect));
        assertClean();
    }

    function test_v3_shapes_each_callback_name() public {
        address[3] memory pools = [address(v3WethUsd), address(algWethUsd), address(metricWethUsd)];
        uint256[3] memory rate = [uint256(3000e6), 2990e6, 3010e6];
        for (uint256 i; i < 3; ++i) {
            UvExecutor15.Step memory s = i == 2
                ? Route15.metric(
                    pools[i], address(weth), address(usd), address(weth) < address(usd), 10_000, address(router)
                )
                : Route15.v3(pools[i], address(weth), address(usd), 10_000, address(router));
            uint256 got = swapAs(user, address(weth), 1e18, params(address(usd), 1, Route15.one(s)));
            assertEq(got, rate[i] - feeOf(rate[i]));
            assertClean();
        }
        uint256 a = swapAs(
            user,
            address(tokA),
            1500e18,
            params(
                address(weth),
                1,
                Route15.one(Route15.v3(address(solv3AWeth), address(tokA), address(weth), 10_000, address(router)))
            )
        );
        assertEq(a, 1e18 - feeOf(1e18));
        uint256 bOut = swapAs(
            user,
            address(tokB),
            2e18,
            params(
                address(usd),
                1,
                Route15.one(Route15.v3(address(pcsBUsd), address(tokB), address(usd), 10_000, address(router)))
            )
        );
        assertEq(bOut, 1e6 - feeOf(1e6));
        assertClean();
    }

    function test_v4_erc20_and_native() public {
        uint256 got = swapAs(
            user,
            address(weth),
            1e18,
            params(
                address(usd),
                1,
                Route15.one(
                    Route15.v4(
                        address(pm),
                        _k4(address(weth), address(usd), false),
                        address(weth),
                        address(usd),
                        10_000,
                        address(router)
                    )
                )
            )
        );
        assertEq(got, 3000e6 - feeOf(3000e6));
        // The pool's currency is native: WETH is unwrapped inside the lock.
        got = swapAs(
            user,
            address(weth),
            1e18,
            params(
                address(usd),
                1,
                Route15.one(
                    Route15.v4(
                        address(pm),
                        _k4(address(weth), address(usd), true),
                        address(weth),
                        address(usd),
                        10_000,
                        address(router)
                    )
                )
            )
        );
        assertEq(got, 3000e6 - feeOf(3000e6));
        // And out: USD -> native, wrapped, then paid out native.
        uint256 eb = user.balance;
        UvRouter15.SwapParams memory p = params(
            address(weth),
            1,
            Route15.one(
                Route15.v4(
                    address(pm),
                    _k4(address(usd), address(weth), true),
                    address(usd),
                    address(weth),
                    10_000,
                    address(router)
                )
            )
        );
        p.unwrapNative = true;
        got = swapAs(user, address(usd), 3000e6, p);
        assertEq(got, 1e18 - feeOf(1e18));
        assertEq(user.balance - eb, got);
        assertClean();
    }

    function _k4(address a, address b, bool native) internal view returns (IV4.PoolKey memory k) {
        (k,,) = Route15.v4Key(a, b, 500, 10, address(0), native, address(weth));
    }

    function _ik(address manager) internal view returns (IInf.PoolKey memory) {
        (address c0, address c1) =
            address(weth) < address(usd) ? (address(weth), address(usd)) : (address(usd), address(weth));
        return IInf.PoolKey(c0, c1, address(0), manager, 500, bytes32(uint256(10) << 16));
    }

    function test_infinity_cl_and_bin() public {
        UvExecutor15.Step memory s = Route15.inf(
            address(vault), _ik(address(infCl)), address(weth), address(usd), 10_000, false, address(router)
        );
        uint256 got = swapAs(user, address(weth), 1e18, params(address(usd), 1, Route15.one(s)));
        assertEq(got, 3000e6 - feeOf(3000e6));
        s = Route15.inf(
            address(vault), _ik(address(infBin)), address(weth), address(usd), 10_000, true, address(router)
        );
        got = swapAs(user, address(weth), 1e18, params(address(usd), 1, Route15.one(s)));
        assertEq(got, 3000e6 - feeOf(3000e6));
        assertClean();
    }

    function test_approve_step_pulls_exactly_and_resets() public {
        PullVenue v = new PullVenue();
        deal(address(usd), address(v), 1e30);
        UvExecutor15.Step memory s = Route15.call(
            address(v),
            address(weth),
            address(usd),
            10_000,
            true,
            exec.APPROVE(),
            68,
            abi.encodeCall(PullVenue.sell, (address(weth), address(usd), 0, address(router)))
        );
        uint256 got = swapAs(user, address(weth), 5, params(address(usd), 1, Route15.one(s)));
        assertEq(got, 10 - feeOf(10));
        assertEq(weth.allowance(address(exec), address(v)), 0);
        // A venue that takes nothing leaves no allowance behind either.
        v.setPull(0, true);
        swapAs(user, address(weth), 5, params(address(usd), 1, Route15.one(s)));
        assertEq(weth.allowance(address(exec), address(v)), 0);
        // One that tries to take more than approved fails.
        v.setPull(1, false);
        vm.expectRevert();
        swapAs(user, address(weth), 5, params(address(usd), 1, Route15.one(s)));
        assertClean();
    }

    /// The allowance is written a second time only when the venue left some of it.
    function test_approve_reset_only_when_left() public {
        PullVenue v = new PullVenue();
        deal(address(usd), address(v), 1e30);
        UvExecutor15.Step memory s = Route15.call(
            address(v),
            address(weth),
            address(usd),
            10_000,
            true,
            2,
            68,
            abi.encodeCall(PullVenue.sell, (address(weth), address(usd), 0, address(router)))
        );
        bytes memory zero = abi.encodeWithSelector(0x095ea7b3, address(v), 0);
        vm.expectCall(address(weth), zero, 1);
        swapAs(user, address(weth), 5, params(address(usd), 1, Route15.one(s)));
        assertEq(weth.allowance(address(exec), address(v)), 0);
        v.setPull(0, true);
        swapAs(user, address(weth), 5, params(address(usd), 1, Route15.one(s)));
        assertEq(weth.allowance(address(exec), address(v)), 0);
        assertClean();
    }

    function test_transfer_step_then_call() public {
        PushVenue v = new PushVenue(address(tokA), address(usd));
        deal(address(usd), address(v), 1e30);
        v.sync();
        UvExecutor15.Step memory s = Route15.call(
            address(v),
            address(tokA),
            address(usd),
            10_000,
            true,
            exec.TRANSFER(),
            0,
            abi.encodeCall(PushVenue.sellBase, (address(router)))
        );
        uint256 got = swapAs(user, address(tokA), 100, params(address(usd), 1, Route15.one(s)));
        assertEq(got, 300 - feeOf(300));
        assertClean();
    }

    /// 60% through V3, 40% through V2, both into the router.
    function test_split() public {
        uint256 amount = 10e18;
        uint256 a1 = amount * 6000 / 10_000;
        uint256 expect = _usdOut(a1) + v2Out(pairWethUsd, address(weth), amount - a1);
        uint256 got = swapAs(
            user,
            address(weth),
            amount,
            params(
                address(usd),
                1,
                Route15.two(
                    Route15.v3(address(v3WethUsd), address(weth), address(usd), 6000, address(router)),
                    Route15.v2(pairWethUsd, address(weth), address(usd), 10_000, V2_FEE_PPM, address(router))
                )
            )
        );
        assertEq(got, expect - feeOf(expect));
        assertClean();
    }

    /// A -> WETH (Solidly V3 shape) -> USD split over V4 and Aerodrome, the last via the executor.
    function test_chain_and_split() public {
        uint256 amount = 3000e18;
        address ex = address(exec);
        UvExecutor15.Step[] memory s = Route15.three(
            Route15.v3(address(solv3AWeth), address(tokA), address(weth), 10_000, ex),
            Route15.v4(
                address(pm), _k4(address(weth), address(usd), false), address(weth), address(usd), 5000, address(router)
            ),
            Route15.solidly(aeroWethUsd, address(weth), address(usd), 10_000, ex)
        );
        uint256 w = 2e18;
        uint256 expect = _usdOut(w / 2) + MiniAeroPool(aeroWethUsd).getAmountOut(w - w / 2, address(weth));
        uint256 got = swapAs(user, address(tokA), amount, params(address(usd), 1, s));
        assertEq(got, expect - feeOf(expect));
        assertClean();
    }

    /// A V3 hop paying straight into the next pair, which is then asked for what it holds above its reserve.
    function test_prepaid_pair() public {
        uint256 amount = 3000e18;
        uint256 w = 2e18;
        uint256 expect = v2Out(pairWethUsd, address(weth), w);
        uint256 got = swapAs(
            user,
            address(tokA),
            amount,
            params(
                address(usd),
                1,
                Route15.two(
                    Route15.v3(address(solv3AWeth), address(tokA), address(weth), 10_000, pairWethUsd),
                    Route15.v2Prepaid(pairWethUsd, address(weth), address(usd), V2_FEE_PPM, address(router))
                )
            )
        );
        assertEq(got, expect - feeOf(expect));
        assertClean();
    }

    /// A taxed input into a pair: the pair is asked for what actually arrived.
    function test_taxed_input() public {
        uint256 amount = 1000e18;
        // Taxed twice: payer to executor, executor to pair.
        uint256 arrived = amount * 9_700 / 10_000 * 9_700 / 10_000;
        uint256 expect = v2Out(pairTaxWeth, address(tax), arrived);
        uint256 got = swapAs(
            user,
            address(tax),
            amount,
            params(
                address(weth),
                1,
                Route15.one(Route15.v2(pairTaxWeth, address(tax), address(weth), 10_000, V2_FEE_PPM, address(router)))
            )
        );
        assertEq(got, expect - feeOf(expect));
        assertClean();
    }

    function test_native_in() public {
        uint256 b = usd.balanceOf(user);
        UvRouter15.SwapParams memory p = params(
            address(usd),
            1,
            Route15.one(Route15.v3(address(v3WethUsd), address(weth), address(usd), 10_000, address(router)))
        );
        vm.prank(user);
        uint256 got = router.swapNative{value: 1 ether}(p, block.timestamp);
        assertEq(got, 3000e6 - feeOf(3000e6));
        assertEq(usd.balanceOf(user) - b, got);
        assertClean();
    }

    /// The coin goes to the executor unwrapped; the router never holds the wrapped input.
    function test_native_in_wrapped_by_the_executor() public {
        UvRouter15.SwapParams memory p = params(
            address(usd),
            1,
            Route15.one(Route15.v3(address(v3WethUsd), address(weth), address(usd), 5_000, address(router)))
        );
        vm.expectCall(address(exec), 2 ether, abi.encodeWithSelector(UvExecutor15.run.selector), 1);
        vm.expectCall(address(weth), 2 ether, abi.encodeWithSignature("deposit()"), 1);
        uint256 b = weth.balanceOf(user);
        vm.prank(user);
        uint256 got = router.swapNative{value: 2 ether}(p, block.timestamp);
        assertEq(got, 3000e6 - feeOf(3000e6));
        assertEq(weth.balanceOf(user) - b, 1e18, "unsold half back as wrapped");
        assertClean();
    }

    function test_native_out_and_unwrap_step() public {
        // unwrapNative on delivery.
        UvRouter15.SwapParams memory p = params(
            address(weth),
            1,
            Route15.one(Route15.v3(address(v3WethUsd), address(usd), address(weth), 10_000, address(router)))
        );
        p.unwrapNative = true;
        uint256 eb = user.balance;
        uint256 got = swapAs(user, address(usd), 3000e6, p);
        assertEq(got, 1e18 - feeOf(1e18));
        assertEq(user.balance - eb, got);
        // An unwrap step and a native-paying venue mid-route: native is wrapped again before the sweep.
        UvExecutor15.Step[] memory s = Route15.three(
            Route15.v3(address(v3WethUsd), address(usd), address(weth), 10_000, address(exec)),
            Route15.unwrap(address(weth), 10_000),
            Route15.wrap(address(weth), 10_000)
        );
        s[2].tokenOut = address(weth);
        got = swapAs(user, address(usd), 3000e6, params(address(weth), 1, s));
        assertEq(got, 1e18 - feeOf(1e18));
        assertClean();
    }

    function test_native_refused_outside_a_swap() public {
        vm.deal(address(this), 1 ether);
        (bool ok,) = address(exec).call{value: 1}("");
        assertFalse(ok);
        (ok,) = address(router).call{value: 1}("");
        assertFalse(ok);
    }

    function test_permit2() public {
        UvRouter15.SwapParams memory p = params(
            address(weth),
            1,
            Route15.one(Route15.v3(address(v3WethUsd), address(usd), address(weth), 10_000, address(router)))
        );
        ISignatureTransfer.PermitTransferFrom memory permit = permitFor(address(usd), 3000e6, 7);
        bytes memory sig = sign(userKey, permit, p);
        address relayer = makeAddr("relayer");
        vm.prank(relayer);
        uint256 got = router.swapWithPermit2(permit, user, p, sig);
        assertEq(got, 1e18 - feeOf(1e18));
        // Replay fails (nonce used).
        vm.prank(relayer);
        vm.expectRevert();
        router.swapWithPermit2(permit, user, p, sig);
        assertClean();
    }

    function test_permit2_binds_every_field() public {
        UvRouter15.SwapParams memory p = params(
            address(weth),
            1,
            Route15.one(Route15.v3(address(v3WethUsd), address(usd), address(weth), 10_000, address(router)))
        );
        ISignatureTransfer.PermitTransferFrom memory permit = permitFor(address(usd), 3000e6, 8);
        bytes memory sig = sign(userKey, permit, p);
        for (uint256 k; k < 10; ++k) {
            UvRouter15.SwapParams memory q = params(
                address(weth),
                1,
                Route15.one(Route15.v3(address(v3WethUsd), address(usd), address(weth), 10_000, address(router)))
            );
            if (k == 0) q.minOut = 2;
            if (k == 1) q.recipient = makeAddr("thief");
            if (k == 2) q.feePpm = FEE + 1;
            if (k == 3) q.ref = bytes32(uint256(1));
            if (k == 4) q.executor = address(new UvExecutor15(address(router), address(weth), permit2));
            if (k == 5) q.route = abi.encodePacked(q.route, uint8(0));
            if (k == 6) q.route[q.route.length - 1] ^= 0x01;
            if (k == 7) q.tokenOut = address(tokA);
            if (k == 9) {
                q.route = abi.encode(
                    Route15.one(Route15.v3(address(algWethUsd), address(usd), address(weth), 10_000, address(router)))
                );
            }
            if (k == 8) q.unwrapNative = true;
            vm.expectRevert();
            router.swapWithPermit2(permit, user, q, sig);
        }
        router.swapWithPermit2(permit, user, p, sig);
    }

    function test_fee_bounds() public {
        UvRouter15.SwapParams memory p = params(
            address(usd),
            1,
            Route15.one(Route15.v3(address(v3WethUsd), address(weth), address(usd), 10_000, address(router)))
        );
        p.feePpm = FEE - 1;
        vm.expectRevert(abi.encodeWithSelector(UvRouter15.FeeOutOfRange.selector, FEE - 1));
        swapAs(user, address(weth), 1e18, p);
        p.feePpm = 10_001;
        vm.expectRevert(abi.encodeWithSelector(UvRouter15.FeeOutOfRange.selector, 10_001));
        swapAs(user, address(weth), 1e18, p);
        p.feePpm = 10_000;
        uint256 got = swapAs(user, address(weth), 1e18, p);
        assertEq(got, 3000e6 - 30e6);
    }

    /// Unsold input comes back as it went in; a leftover intermediate pays the fee.
    function test_refunds() public {
        uint256 ub = weth.balanceOf(user);
        UvExecutor15.Step memory half =
            Route15.v3(address(v3WethUsd), address(weth), address(usd), 5000, address(router));
        swapAs(user, address(weth), 2e18, params(address(usd), 1, Route15.one(half)));
        assertEq(ub - weth.balanceOf(user), 1e18, "half of the input refunded, no fee");
        assertEq(weth.balanceOf(feeTo), 0);

        // A -> WETH, then only 40% of the WETH sold: the other 60% comes back less the fee.
        UvExecutor15.Step[] memory s = Route15.two(
            Route15.v3(address(solv3AWeth), address(tokA), address(weth), 10_000, address(exec)),
            Route15.v3(address(v3WethUsd), address(weth), address(usd), 4000, address(router))
        );
        ub = weth.balanceOf(user);
        swapAs(user, address(tokA), 1500e18, params(address(usd), 1, s));
        uint256 left = 0.6e18;
        assertEq(weth.balanceOf(user) - ub, left - feeOf(left));
        assertEq(weth.balanceOf(feeTo), feeOf(left));
        assertClean();
    }

    function test_min_out() public {
        UvRouter15.SwapParams memory p = params(
            address(usd),
            0,
            Route15.one(Route15.v3(address(v3WethUsd), address(weth), address(usd), 10_000, address(router)))
        );
        vm.expectRevert(UvRouter15.ZeroMinOut.selector);
        swapAs(user, address(weth), 1e18, p);
        uint256 net = 3000e6 - feeOf(3000e6);
        p.minOut = net + 1;
        vm.expectRevert(abi.encodeWithSelector(UvRouter15.TooLittleReceived.selector, net, net + 1));
        swapAs(user, address(weth), 1e18, p);
        p.minOut = net;
        assertEq(swapAs(user, address(weth), 1e18, p), net);
    }

    function test_entry_refusals() public {
        UvRouter15.SwapParams memory p = params(
            address(usd),
            1,
            Route15.one(Route15.v3(address(v3WethUsd), address(weth), address(usd), 10_000, address(router)))
        );
        vm.prank(user);
        vm.expectRevert(UvRouter15.Expired.selector);
        router.swapWithAllowance(address(weth), 1e18, p, block.timestamp - 1);
        vm.prank(user);
        vm.expectRevert(UvRouter15.BadToken.selector);
        router.swapWithAllowance(permit2, 1e18, p, block.timestamp);
        vm.expectRevert(UvRouter15.NoOutput.selector);
        swapAs(user, address(weth), 0, p);
        address[3] memory bad = [address(0), address(router), address(exec)];
        for (uint256 i; i < 3; ++i) {
            p.recipient = bad[i];
            vm.expectRevert(UvRouter15.BadRecipient.selector);
            swapAs(user, address(weth), 1e18, p);
        }
        p.recipient = user;
        p.unwrapNative = true;
        vm.expectRevert(UvRouter15.BadPath.selector);
        swapAs(user, address(weth), 1e18, p);
        p.unwrapNative = false;
        p.tokenOut = address(weth);
        vm.expectRevert(UvRouter15.BadPath.selector);
        swapAs(user, address(weth), 1e18, p);
        p.tokenOut = address(usd);
        p.route = abi.encode(new UvExecutor15.Step[](0));
        vm.expectRevert(abi.encodeWithSelector(UvExecutor15.BadStep.selector, 0));
        swapAs(user, address(weth), 1e18, p);
        p.route = abi.encode(new UvExecutor15.Step[](17));
        vm.expectRevert(abi.encodeWithSelector(UvExecutor15.BadStep.selector, 0));
        swapAs(user, address(weth), 1e18, p);
    }

    function test_step_refusals() public {
        UvExecutor15.Step memory s =
            Route15.v3(address(v3WethUsd), address(weth), address(usd), 10_000, address(router));
        UvExecutor15.Step memory b;
        // Share out of range.
        b = Route15.v3(address(v3WethUsd), address(weth), address(usd), 10_001, address(router));
        _expectStep(b, abi.encodeWithSelector(UvExecutor15.BadStep.selector, 0));
        b = Route15.v3(address(v3WethUsd), address(weth), address(usd), 0, address(router));
        _expectStep(b, abi.encodeWithSelector(UvExecutor15.BadStep.selector, 0));
        // Patch outside the data, or into the selector.
        b = Route15.v3(address(v3WethUsd), address(weth), address(usd), 10_000, address(router));
        b.patch = uint16(b.data.length - 31);
        _expectStep(b, abi.encodeWithSelector(UvExecutor15.BadStep.selector, 0));
        b.patch = 3;
        _expectStep(b, abi.encodeWithSelector(UvExecutor15.BadStep.selector, 0));
        // Unknown pay kind.
        b = Route15.v3(address(v3WethUsd), address(weth), address(usd), 10_000, address(router));
        b.pay = 7;
        _expectStep(b, abi.encodeWithSelector(UvExecutor15.BadStep.selector, 0));
        // A target without code.
        b.pay = 3;
        b.target = makeAddr("eoa");
        _expectStep(b, abi.encodeWithSelector(UvExecutor15.BadTarget.selector, b.target));
        // A pair step with a patch, a native input or a fee of 100%.
        b = Route15.v2(pairWethUsd, address(weth), address(usd), 10_000, V2_FEE_PPM, address(router));
        b.patch = 4;
        _expectStep(b, abi.encodeWithSelector(UvExecutor15.BadStep.selector, 0));
        b = Route15.v2(pairWethUsd, address(weth), address(usd), 10_000, 1e6, address(router));
        _expectStep(b, abi.encodeWithSelector(UvExecutor15.BadStep.selector, 0));
        // A paid step with a native input.
        b = Route15.v3(address(v3WethUsd), address(0), address(usd), 10_000, address(router));
        _expectStep(b, abi.encodeWithSelector(UvExecutor15.BadStep.selector, 0));
        // A V3 step whose pool never calls back.
        v3WethUsd.setMode(3);
        _expectStep(s, abi.encodeWithSelector(UvExecutor15.CallbackUnused.selector, 0));
    }

    function _expectStep(UvExecutor15.Step memory s, bytes memory err) internal {
        UvRouter15.SwapParams memory p = params(address(usd), 1, Route15.one(s));
        vm.expectRevert(err);
        swapAs(user, address(weth), 1e18, p);
    }

    function test_paused() public {
        vm.prank(owner);
        router.setPaused(true);
        UvRouter15.SwapParams memory p = params(
            address(usd),
            1,
            Route15.one(Route15.v3(address(v3WethUsd), address(weth), address(usd), 10_000, address(router)))
        );
        vm.expectRevert(UvRouter15.Paused.selector);
        swapAs(user, address(weth), 1e18, p);
        vm.prank(user);
        vm.expectRevert(UvRouter15.Paused.selector);
        router.swapNative{value: 1}(p, block.timestamp);
    }

    function test_no_return_token() public {
        NoReturnToken nr = new NoReturnToken();
        address pair = v2f.createPair(address(nr), address(usd));
        nr.mint(pair, 1_000_000e18);
        deal(address(usd), pair, 1_000_000e6);
        (bool ok,) = pair.call(abi.encodeWithSignature("sync()"));
        assertTrue(ok);
        nr.mint(user, 100e18);
        vm.prank(user);
        nr.approve(address(router), type(uint256).max);
        uint256 expect = v2Out(pair, address(nr), 1e18);
        uint256 got = swapAs(
            user,
            address(nr),
            1e18,
            params(
                address(usd),
                1,
                Route15.one(Route15.v2(pair, address(nr), address(usd), 10_000, V2_FEE_PPM, address(router)))
            )
        );
        assertEq(got, expect - feeOf(expect));
        assertEq(nr.balanceOf(address(exec)), 0);
    }

    function _splitParams(uint256 share) internal view returns (UvRouter15.SwapParams memory) {
        return params(
            address(usd),
            1,
            Route15.two(
                Route15.v3(address(v3WethUsd), address(weth), address(usd), share, address(router)),
                Route15.v2(pairWethUsd, address(weth), address(usd), 10_000, V2_FEE_PPM, address(router))
            )
        );
    }

    function testFuzz_split_shares(uint16 share, uint96 amount) public {
        share = uint16(bound(share, 1, 9_999));
        uint256 a = bound(amount, 1e9, 50e18);
        uint256 a1 = a * share / 10_000;
        vm.assume(a1 != 0 && a1 * 3000e6 / 1e18 != 0 && v2Out(pairWethUsd, address(weth), a - a1) != 0);
        uint256 expect = a1 * 3000e6 / 1e18 + v2Out(pairWethUsd, address(weth), a - a1);
        uint256 got = swapAs(user, address(weth), a, _splitParams(share));
        assertEq(got, expect - feeOf(expect));
        assertClean();
    }

    function testFuzz_fee(uint16 feePpm, uint96 amount) public {
        uint256 f = bound(feePpm, FEE, 10_000);
        uint256 a = bound(amount, 1e9, 400e18);
        UvRouter15.SwapParams memory p = params(
            address(usd),
            1,
            Route15.one(Route15.v3(address(v3WethUsd), address(weth), address(usd), 10_000, address(router)))
        );
        p.feePpm = f;
        uint256 out = a * 3000e6 / 1e18;
        vm.assume(out > 0);
        uint256 fb = usd.balanceOf(feeTo);
        uint256 got = swapAs(user, address(weth), a, p);
        uint256 fee = usd.balanceOf(feeTo) - fb;
        assertEq(got + fee, out);
        assertGe(fee * 1_000_000, out * f);
        assertLt((fee - 1) * 1_000_000, out * f);
    }
}
