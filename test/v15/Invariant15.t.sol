// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {UvRouter15} from "../../src/v15/UvRouter15.sol";
import {UvExecutor15} from "../../src/v15/UvExecutor15.sol";
import {MockERC20, MiniAeroPool} from "../utils/Mocks.sol";
import {Local15} from "./utils/Local15.sol";
import {Route15, IV4, IInf} from "./utils/Route15.sol";
import {Test} from "forge-std/Test.sol";

/// Random routes over every pool shape: splits, chains, leftovers, native in and out, any fee in range.
contract Handler15 is Test {
    Local15Inv immutable w;
    UvRouter15 immutable router;
    UvExecutor15 immutable exec;
    address immutable weth;
    address immutable usd;
    address immutable tokA;

    uint256 public swaps;
    uint256 public tried;
    uint256 public bad;
    uint256 public spoofs;

    constructor(Local15Inv w_) {
        w = w_;
        router = w_.router15();
        exec = w_.exec15();
        weth = w_.wethAddr();
        usd = w_.usdAddr();
        tokA = w_.tokAAddr();
    }

    /// The step selling `tin` for `tout` on venue `v` (0..6), sending to `to`.
    function _leg(uint256 v, address tin, address tout, uint256 share, address to)
        internal
        view
        returns (UvExecutor15.Step memory)
    {
        if (v == 0) return Route15.v2(w.pairWethUsd15(), tin, tout, share, 2_500, to);
        if (v == 1) return Route15.solidly(w.aero15(), tin, tout, share, to);
        if (v == 2) return Route15.v3(w.v3Pool(), tin, tout, share, to);
        if (v == 3) return Route15.v3(w.algPool(), tin, tout, share, to);
        if (v == 4) return Route15.metric(w.metricPool(), tin, tout, tin < tout, share, to);
        if (v == 5) {
            (IV4.PoolKey memory k,,) = Route15.v4Key(tin, tout, 500, 10, address(0), share % 2 == 0, weth);
            return Route15.v4(w.pm15(), k, tin, tout, share, to);
        }
        (address c0, address c1) = weth < usd ? (weth, usd) : (usd, weth);
        return Route15.inf(
            w.vault15(),
            IInf.PoolKey(c0, c1, address(0), w.infCl15(), 500, bytes32(uint256(10) << 16)),
            tin,
            tout,
            share,
            false,
            to
        );
    }

    struct Ctx {
        address tin;
        uint256 amount;
        bool nativeIn;
        UvRouter15.SwapParams p;
    }

    function _build(uint256 seed, uint256 amount, uint256 fee) internal view returns (Ctx memory c) {
        bool wethIn = seed & 1 == 0;
        c.nativeIn = wethIn && (seed >> 1) & 1 == 1;
        bool nativeOut = !wethIn && (seed >> 2) & 1 == 1;
        bool viaA = (seed >> 3) & 3 == 0;
        uint256 n = 1 + (seed >> 5) % 3;
        c.tin = wethIn ? weth : usd;
        address tout = wethIn ? usd : weth;
        c.amount = wethIn ? bound(amount, 1e15, 20e18) : bound(amount, 1e6, 60_000e6);
        uint256 extra = viaA ? 1 : 0;
        UvExecutor15.Step[] memory s = new UvExecutor15.Step[](n + extra);
        if (viaA) {
            // tokA -> WETH first: the swap sells A, the WETH is an intermediate.
            (c.tin, tout, wethIn, c.nativeIn, nativeOut) = (tokA, usd, true, false, false);
            c.amount = bound(amount, 1e18, 30_000e18);
            s[0] = Route15.v3(w.solv3Pool(), tokA, weth, 10_000, address(exec));
        }
        _legs(seed, n, wethIn, s, extra);
        c.p = UvRouter15.SwapParams(tout, 1, w.user15(), nativeOut, fee, address(exec), abi.encode(s), bytes32(seed));
    }

    function _legs(uint256 seed, uint256 n, bool wethIn, UvExecutor15.Step[] memory s, uint256 extra) internal view {
        for (uint256 i; i < n; ++i) {
            uint256 share = i + 1 == n ? 10_000 : bound(seed >> (40 + 16 * i), 1, 9_999);
            // Now and then the last leg leaves some of the input unsold.
            if (i + 1 == n && (seed >> 100) % 5 == 0) share = 9_000;
            address to = (seed >> (120 + i)) & 1 == 0 ? address(router) : address(exec);
            s[i + extra] = _leg((seed >> (8 + 4 * i)) % 7, wethIn ? weth : usd, wethIn ? usd : weth, share, to);
        }
    }

    function swap(uint256 seed, uint256 amount, uint16 feePpm) external {
        tried++;
        uint256 fee = bound(feePpm, 0, 10_000);
        Ctx memory c = _build(seed, amount, fee);
        address user = w.user15();
        address out = c.p.tokenOut;
        address feeTo = router.feeRecipient();
        uint256 fb = MockERC20(out).balanceOf(feeTo);
        uint256 ub = c.p.unwrapNative ? user.balance : MockERC20(out).balanceOf(user);
        uint256 got;
        vm.prank(user);
        if (c.nativeIn) {
            try router.swapNative{value: c.amount}(c.p, block.timestamp) returns (uint256 r) {
                got = r;
            } catch {
                return;
            }
        } else {
            try router.swapWithAllowance(c.tin, c.amount, c.p, block.timestamp) returns (uint256 r) {
                got = r;
            } catch {
                return;
            }
        }
        swaps++;
        uint256 feePaid = MockERC20(out).balanceOf(feeTo) - fb;
        uint256 delivered = (c.p.unwrapNative ? user.balance : MockERC20(out).balanceOf(user)) - ub;
        if (delivered != got || got < c.p.minOut) bad++;
        // The fee is feePpm of everything the router paid out in tokenOut, rounded up.
        if (feePaid != ((got + feePaid) * fee + 999_999) / 1_000_000) bad++;
    }

    /// Anyone calling a callback outside a swap is refused.
    function spoof(uint256 a0, uint8 which) external {
        bytes memory d = which % 3 == 0
            ? abi.encodeWithSignature(
                "uniswapV3SwapCallback(int256,int256,bytes)", int256(bound(a0, 1, 1e30)), int256(0), ""
            )
            : which % 3 == 1
                ? abi.encodeCall(UvExecutor15.unlockCallback, (""))
                : abi.encodeCall(UvExecutor15.lockAcquired, (""));
        (bool ok,) = address(exec).call(d);
        if (ok) bad++;
        spoofs++;
    }
}

contract Local15Inv is Local15 {
    function router15() external view returns (UvRouter15) {
        return router;
    }

    function exec15() external view returns (UvExecutor15) {
        return exec;
    }

    function wethAddr() external view returns (address) {
        return address(weth);
    }

    function usdAddr() external view returns (address) {
        return address(usd);
    }

    function tokAAddr() external view returns (address) {
        return address(tokA);
    }

    function user15() external view returns (address) {
        return user;
    }

    function _minFee() internal pure override returns (uint256) {
        return 0;
    }

    function pairWethUsd15() external view returns (address) {
        return pairWethUsd;
    }

    function aero15() external view returns (address) {
        return aeroWethUsd;
    }

    function v3Pool() external view returns (address) {
        return address(v3WethUsd);
    }

    function algPool() external view returns (address) {
        return address(algWethUsd);
    }

    function metricPool() external view returns (address) {
        return address(metricWethUsd);
    }

    function solv3Pool() external view returns (address) {
        return address(solv3AWeth);
    }

    function pm15() external view returns (address) {
        return address(pm);
    }

    function vault15() external view returns (address) {
        return address(vault);
    }

    function infCl15() external view returns (address) {
        return address(infCl);
    }
}

/// After every call: nothing rests in the router or the executor, no APPROVE step left an allowance from
/// the executor (or any from the router), every swap paid its fee and delivered what it reported, and no
/// callback was honoured outside a swap.
contract Invariant15Test is Local15Inv {
    Handler15 h;

    function setUp() public {
        setUpWorld();
        h = new Handler15(this);
        vm.deal(address(h), 1_000_000 ether);
        vm.deal(user, 1_000_000 ether);
        targetContract(address(h));
        excludeSender(address(router));
        excludeSender(address(exec));
    }

    function invariant_nothing_rests() public view {
        assertClean();
    }

    function invariant_no_approve_allowance_survives() public view {
        address[9] memory spenders = [
            pairWethUsd,
            aeroWethUsd,
            address(v3WethUsd),
            address(algWethUsd),
            address(metricWethUsd),
            address(solv3AWeth),
            address(pm),
            address(vault),
            address(infCl)
        ];
        address[3] memory tokens = [address(weth), address(usd), address(tokA)];
        for (uint256 i; i < spenders.length; ++i) {
            for (uint256 j; j < tokens.length; ++j) {
                assertEq(MockERC20(tokens[j]).allowance(address(exec), spenders[i]), 0);
                assertEq(MockERC20(tokens[j]).allowance(address(router), spenders[i]), 0);
            }
        }
    }

    function invariant_fee_and_min_out() public view {
        assertEq(h.bad(), 0);
    }

    function afterInvariant() public view {
        // Most random routes are valid swaps; a few round a leg to nothing.
        assertGe(h.swaps() * 10, h.tried() * 9, "too many swaps failed");
    }
}
