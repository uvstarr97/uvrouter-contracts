// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {Test, console} from "forge-std/Test.sol";
import {UvRouter14} from "../../src/v14/UvRouter14.sol";
import {UvExecutor14} from "../../src/v14/UvExecutor14.sol";
import {Config14} from "../../script/v14/Deploy14.s.sol";
import {Route14, IV4} from "./utils/Route14.sol";

interface IERC20F {
    function balanceOf(address) external view returns (uint256);
    function approve(address, uint256) external returns (bool);
    function transfer(address, uint256) external returns (bool);
}

interface IV4Quoter {
    struct QuoteExactSingleParams {
        IV4.PoolKey poolKey;
        bool zeroForOne;
        uint128 exactAmount;
        bytes hookData;
    }

    function quoteExactInputSingle(QuoteExactSingleParams memory params)
        external
        returns (uint256 amountOut, uint256 gasEstimate);
}

interface IPairF {
    function getReserves() external view returns (uint256, uint256, uint256);
    function getAmountOut(uint256, address) external view returns (uint256);
    function swap(uint256, uint256, address, bytes calldata) external;
}

/// Direct swaps against the same pools, independent of the executor: the reference outputs.
contract RefSwap {
    uint160 constant MIN_SQRT_PLUS_1 = 4295128740;
    uint160 constant MAX_SQRT_MINUS_1 = 1461446703485210103287273052203988822378723970341;
    address tin;

    function v3(address pool, address tIn, address tOut, uint256 amount, address to) external returns (uint256) {
        tin = tIn;
        uint256 b = IERC20F(tOut).balanceOf(to);
        bool z = tIn < tOut;
        (bool ok, bytes memory r) = pool.call(
            abi.encodeWithSelector(0x128acb08, to, z, int256(amount), z ? MIN_SQRT_PLUS_1 : MAX_SQRT_MINUS_1, bytes(""))
        );
        require(ok, string(r));
        return IERC20F(tOut).balanceOf(to) - b;
    }

    function metric(address pool, address tIn, address tOut, bool z, uint256 amount, address to) external returns (uint256) {
        tin = tIn;
        uint256 b = IERC20F(tOut).balanceOf(to);
        (bool ok, bytes memory r) = pool.call(
            abi.encodeWithSignature(
                "swap(address,bool,int128,uint128,bytes,bytes)", to, z, int128(int256(amount)), z ? 0 : type(uint128).max, "", ""
            )
        );
        require(ok, string(r));
        return IERC20F(tOut).balanceOf(to) - b;
    }

    function pair(address p, address tIn, address tOut, uint256 amount, uint256 feePpm, address to) external returns (uint256 out) {
        IERC20F(tIn).transfer(p, amount);
        (uint256 r0, uint256 r1,) = IPairF(p).getReserves();
        bool z = tIn < tOut;
        (uint256 rIn, uint256 rOut) = z ? (r0, r1) : (r1, r0);
        if (feePpm == type(uint256).max) {
            out = IPairF(p).getAmountOut(amount, tIn);
        } else {
            uint256 x = amount * (1e6 - feePpm);
            out = x * rOut / (rIn * 1e6 + x);
        }
        IPairF(p).swap(z ? 0 : out, z ? out : 0, to, "");
    }

    fallback() external {
        (int256 a0, int256 a1) = abi.decode(msg.data[4:68], (int256, int256));
        IERC20F(tin).transfer(msg.sender, uint256(a0 > 0 ? a0 : a1));
    }
}

/// A Base fork (BASE_RPC; skipped when unset) with UvRouter14 deployed as the deploy script does.
abstract contract ForkBase14 is Test {
    address constant USDC = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;
    address constant WETH = 0x4200000000000000000000000000000000000006;
    address constant CBBTC = 0xcbB7C0000aB88B473b1f5aFd9ef808440eed33Bf;
    address constant USDBC = 0xd9aAEc86B65D86f6A7B5B1b0c42FFA531710b6CA;
    address constant AERO = 0x940181a94A35A4569E4529A3CDfB74e38FD98631;
    address constant PM = 0x498581fF718922c3f8e6A244956aF099B2652b2b;
    IV4Quoter constant V4Q = IV4Quoter(0x0d5e0F971ED27FBfF6c2837bf31316121532048D);

    address constant UNI_V3 = 0xd0b53D9277642d899DF5C87A3966A349A798F224; // USDC/WETH 0.05%
    address constant PCS_V3 = 0x72AB388E2E2F6FaceF59E3C3FA2C4E29011c2D38; // USDC/WETH 0.01%
    address constant UNI_V2 = 0x88A43bbDF9D098eEC7bCEda4e2494615dfD9bB9C; // USDC/WETH
    address constant AERO_V = 0xcDAC0d6c6C59727a65F871236188350531885C43; // USDC/WETH volatile
    address constant AERO_S = 0x27a8Afa3Bd49406e48a074350fB7b2020c43B2bD; // USDC/USDbC stable
    address constant AERO_WA = 0x7f670f78B17dEC44d5Ef68a48740b6f8849cc2e6; // WETH/AERO volatile
    address constant SLIP = 0xb2cc224c1c9feE385f8ad6a55b4d94E92359DC59; // USDC/WETH spacing 100
    address constant SLIP_CB = 0x70aCDF2Ad0bf2402C957154f944c19Ef4e1cbAE1; // WETH/cbBTC spacing 100
    address constant ALG = 0x0E8AF367DbA0c9CB4674D38539eF3465A25a7237; // Algebra WETH/USDC
    address constant SOLV3 = 0x551a0e3D267bEa87048F08Cc94cc6035Ad99221b; // Solidly V3 WETH/USDC
    address constant METRIC = 0xdFe84e24765060a2437bf0D8bA223c9FA3921D00; // Metric WETH/USDC
    uint256 constant FEE = 5;
    uint256 constant V2_FEE_PPM = 3_000;
    uint256 constant QUOTED = type(uint256).max;

    UvRouter14 router;
    UvExecutor14 exec;
    RefSwap ref;
    address user = makeAddr("user");
    address feeTo = makeAddr("feeTo");
    bool live;

    function setUp() public virtual {
        string memory url = vm.envOr("BASE_RPC", string(""));
        if (bytes(url).length == 0) return;
        vm.createSelectFork(url, vm.envOr("BASE14_BLOCK", uint256(72_480_000)));
        live = true;
        (exec, router) = Config14.deploy(feeTo, address(this), address(this));
        Config14.check(router, feeTo, address(this));
        ref = new RefSwap();
        vm.deal(user, 100 ether);
        address[5] memory t = [USDC, WETH, CBBTC, USDBC, AERO];
        for (uint256 i; i < t.length; ++i) {
            deal(t[i], user, i == 1 ? 1_000e18 : i == 2 ? 100e8 : i == 4 ? 1_000_000e18 : 10_000_000e6);
            deal(t[i], address(ref), i == 1 ? 1_000e18 : i == 2 ? 100e8 : i == 4 ? 1_000_000e18 : 10_000_000e6);
            vm.startPrank(user);
            IERC20F(t[i]).approve(address(router), type(uint256).max);
            vm.stopPrank();
        }
    }

    modifier onlyLive() {
        if (!live) {
            vm.skip(true);
            return;
        }
        _;
    }

    function _fee(uint256 x) internal pure returns (uint256) {
        return (x * FEE + 9_999) / 10_000;
    }

    function _p(address out, UvExecutor14.Step[] memory s) internal view returns (UvRouter14.SwapParams memory) {
        return UvRouter14.SwapParams(out, 1, user, false, FEE, s, bytes32(0));
    }

    function _swap(address tin, uint256 amount, UvRouter14.SwapParams memory p) internal returns (uint256 got, uint256 gas) {
        vm.prank(user);
        uint256 g = gasleft();
        got = router.swapWithAllowance(tin, amount, p, block.timestamp);
        gas = g - gasleft();
    }

    function _clean() internal view {
        address[5] memory t = [USDC, WETH, CBBTC, USDBC, AERO];
        for (uint256 i; i < t.length; ++i) {
            assertEq(IERC20F(t[i]).balanceOf(address(router)), 0, "router residue");
            assertEq(IERC20F(t[i]).balanceOf(address(exec)), 0, "executor residue");
        }
        assertEq(address(router).balance, 0);
        assertEq(address(exec).balance, 0);
    }

    function _v4Key(address a, address b, bool native, uint24 fee, int24 ts) internal pure returns (IV4.PoolKey memory k) {
        (k,,) = Route14.v4Key(a, b, fee, ts, address(0), native, WETH);
    }

    function _quoteV4(IV4.PoolKey memory k, address tin, uint256 amount) internal returns (uint256 out) {
        address cIn = tin == k.currency0 || tin == k.currency1 ? tin : address(0);
        uint256 snap = vm.snapshotState();
        (out,) = V4Q.quoteExactInputSingle(IV4Quoter.QuoteExactSingleParams(k, cIn == k.currency0, uint128(amount), ""));
        vm.revertToState(snap);
    }

    /// One pool: the router's output equals the reference swap's, less the fee.
    function _single(UvExecutor14.Step memory s, address tin, address tout, uint256 amount, uint256 expect, string memory name)
        internal
        returns (uint256 gas)
    {
        uint256 got;
        (got, gas) = _swap(tin, amount, _p(tout, Route14.one(s)));
        assertEq(got, expect - _fee(expect), name);
        assertEq(IERC20F(tout).balanceOf(feeTo), _fee(expect), "fee");
        _clean();
        console.log(name, "gas", gas);
    }

    function _refV3(address pool, address tin, address tout, uint256 amount) internal returns (uint256 out) {
        uint256 snap = vm.snapshotState();
        out = ref.v3(pool, tin, tout, amount, address(ref));
        vm.revertToState(snap);
    }

    function _refPair(address pool, address tin, address tout, uint256 amount, uint256 feePpm) internal returns (uint256 out) {
        uint256 snap = vm.snapshotState();
        out = ref.pair(pool, tin, tout, amount, feePpm, address(ref));
        vm.revertToState(snap);
    }

}

/// UvRouter14 on real Base pools of every shape a route may use: each swap delivers exactly the
/// reference output of the same pools at the same state, less the fee.
contract ForkBase14Test is ForkBase14 {
    // ------------------------------------------------------------------ one pool of each kind

    function test_fork_uniswap_v3() public onlyLive {
        uint256 e = _refV3(UNI_V3, USDC, WETH, 1_000e6);
        _single(Route14.v3(UNI_V3, USDC, WETH, 10_000, address(router)), USDC, WETH, 1_000e6, e, "uniswap v3");
    }

    function test_fork_pancake_v3() public onlyLive {
        uint256 e = _refV3(PCS_V3, WETH, USDC, 0.5e18);
        _single(Route14.v3(PCS_V3, WETH, USDC, 10_000, address(router)), WETH, USDC, 0.5e18, e, "pancake v3");
    }

    function test_fork_slipstream() public onlyLive {
        uint256 e = _refV3(SLIP, WETH, USDC, 1e18);
        _single(Route14.v3(SLIP, WETH, USDC, 10_000, address(router)), WETH, USDC, 1e18, e, "slipstream");
    }

    function test_fork_algebra() public onlyLive {
        uint256 e = _refV3(ALG, USDC, WETH, 100e6);
        _single(Route14.v3(ALG, USDC, WETH, 10_000, address(router)), USDC, WETH, 100e6, e, "algebra");
    }

    function test_fork_solidly_v3() public onlyLive {
        uint256 e = _refV3(SOLV3, WETH, USDC, 0.1e18);
        _single(Route14.v3(SOLV3, WETH, USDC, 10_000, address(router)), WETH, USDC, 0.1e18, e, "solidly v3");
    }

    function test_fork_metric() public onlyLive {
        uint256 snap = vm.snapshotState();
        uint256 e = ref.metric(METRIC, WETH, USDC, true, 0.2e18, address(ref));
        vm.revertToState(snap);
        assertGt(e, 0);
        _single(Route14.metric(METRIC, WETH, USDC, true, 10_000, address(router)), WETH, USDC, 0.2e18, e, "metric");
        snap = vm.snapshotState();
        e = ref.metric(METRIC, USDC, WETH, false, 300e6, address(ref));
        vm.revertToState(snap);
        uint256 fb = IERC20F(WETH).balanceOf(feeTo);
        (uint256 got,) = _swap(USDC, 300e6, _p(WETH, Route14.one(Route14.metric(METRIC, USDC, WETH, false, 10_000, address(router)))));
        assertEq(got, e - _fee(e));
        assertEq(IERC20F(WETH).balanceOf(feeTo) - fb, _fee(e));
    }

    function test_fork_uniswap_v2() public onlyLive {
        uint256 e = _refPair(UNI_V2, WETH, USDC, 0.3e18, V2_FEE_PPM);
        _single(Route14.v2(UNI_V2, WETH, USDC, 10_000, V2_FEE_PPM, address(router)), WETH, USDC, 0.3e18, e, "uniswap v2");
    }

    function test_fork_aerodrome_volatile_and_stable() public onlyLive {
        uint256 e = _refPair(AERO_V, USDC, WETH, 2_000e6, QUOTED);
        _single(Route14.solidly(AERO_V, USDC, WETH, 10_000, address(router)), USDC, WETH, 2_000e6, e, "aerodrome volatile");
        e = _refPair(AERO_S, USDC, USDBC, 5_000e6, QUOTED);
        _single(Route14.solidly(AERO_S, USDC, USDBC, 10_000, address(router)), USDC, USDBC, 5_000e6, e, "aerodrome stable");
    }

    function test_fork_v4() public onlyLive {
        IV4.PoolKey memory k = _v4Key(WETH, USDC, true, 500, 10);
        uint256 q = _quoteV4(k, address(0), 1e18);
        _single(Route14.v4(PM, k, WETH, USDC, 10_000, address(router)), WETH, USDC, 1e18, q, "v4 native in");
        // USDC in, native out, delivered as native.
        q = _quoteV4(k, USDC, 2_000e6);
        UvRouter14.SwapParams memory p = _p(WETH, Route14.one(Route14.v4(PM, k, USDC, WETH, 10_000, address(router))));
        p.unwrapNative = true;
        uint256 e0 = user.balance;
        (uint256 got,) = _swap(USDC, 2_000e6, p);
        assertEq(got, q - _fee(q));
        assertEq(user.balance - e0, got);
        // ETH in by swapNative.
        q = _quoteV4(k, address(0), 0.5e18);
        p = _p(USDC, Route14.one(Route14.v4(PM, k, WETH, USDC, 10_000, address(router))));
        vm.prank(user);
        got = router.swapNative{value: 0.5e18}(p, block.timestamp);
        assertEq(got, q - _fee(q));
        _clean();
    }

    // ------------------------------------------------------------------ multi-pool routes

    /// USDC -> WETH split 50 / 30 / 20 over Uniswap V3, Slipstream and V4 (native pool).
    function test_fork_route_split3() public onlyLive {
        uint256 amount = 20_000e6;
        IV4.PoolKey memory k = _v4Key(WETH, USDC, true, 500, 10);
        uint256 a1 = amount * 5_000 / 10_000;
        uint256 a2 = (amount - a1) * 6_000 / 10_000;
        uint256 a3 = amount - a1 - a2;
        uint256 e = _refV3(UNI_V3, USDC, WETH, a1) + _refV3(SLIP, USDC, WETH, a2) + _quoteV4(k, USDC, a3);
        UvExecutor14.Step[] memory s = Route14.three(
            Route14.v3(UNI_V3, USDC, WETH, 5_000, address(router)),
            Route14.v3(SLIP, USDC, WETH, 6_000, address(router)),
            Route14.v4(PM, k, USDC, WETH, 10_000, address(router))
        );
        (uint256 got, uint256 gas) = _swap(USDC, amount, _p(WETH, s));
        assertEq(got, e - _fee(e));
        _clean();
        console.log("split3 gas", gas);
    }

    /// USDC -> WETH (Uniswap V3, paid straight into the next pair) -> AERO (Aerodrome volatile).
    function test_fork_route_chain_prepaid() public onlyLive {
        uint256 amount = 3_000e6;
        uint256 snap = vm.snapshotState();
        uint256 w = ref.v3(UNI_V3, USDC, WETH, amount, address(ref));
        uint256 e = ref.pair(AERO_WA, WETH, AERO, w, QUOTED, address(ref));
        vm.revertToState(snap);
        UvExecutor14.Step[] memory s = Route14.two(
            Route14.v3(UNI_V3, USDC, WETH, 10_000, AERO_WA), Route14.solidlyPrepaid(AERO_WA, WETH, AERO, address(router))
        );
        (uint256 got, uint256 gas) = _swap(USDC, amount, _p(AERO, s));
        assertEq(got, e - _fee(e));
        _clean();
        console.log("chain prepaid gas", gas);
    }

    /// The same chain with the WETH sent to the executor first: same output, one transfer more.
    function test_fork_prepaid_saves_a_transfer() public onlyLive {
        uint256 amount = 3_000e6;
        UvExecutor14.Step[] memory pre = Route14.two(
            Route14.v3(UNI_V3, USDC, WETH, 10_000, AERO_WA), Route14.solidlyPrepaid(AERO_WA, WETH, AERO, address(router))
        );
        UvExecutor14.Step[] memory via = Route14.two(
            Route14.v3(UNI_V3, USDC, WETH, 10_000, address(exec)), Route14.solidly(AERO_WA, WETH, AERO, 10_000, address(router))
        );
        uint256 snap = vm.snapshotState();
        (uint256 got0, uint256 gas0) = _swap(USDC, amount, _p(AERO, pre));
        vm.revertToState(snap);
        (uint256 got1, uint256 gas1) = _swap(USDC, amount, _p(AERO, via));
        assertEq(got0, got1);
        assertLt(gas0, gas1);
        console.log("prepaid saves gas", gas1 - gas0);
    }

    /// USDC -> WETH over Algebra 40% and Solidly V3 60%, then all of the WETH -> cbBTC on Slipstream.
    function test_fork_route_split_then_chain() public onlyLive {
        uint256 amount = 400e6;
        uint256 a1 = amount * 4_000 / 10_000;
        uint256 snap = vm.snapshotState();
        uint256 w = ref.v3(ALG, USDC, WETH, a1, address(ref)) + ref.v3(SOLV3, USDC, WETH, amount - a1, address(ref));
        uint256 e = ref.v3(SLIP_CB, WETH, CBBTC, w, address(ref));
        vm.revertToState(snap);
        UvExecutor14.Step[] memory s = Route14.three(
            Route14.v3(ALG, USDC, WETH, 4_000, address(exec)),
            Route14.v3(SOLV3, USDC, WETH, 10_000, address(exec)),
            Route14.v3(SLIP_CB, WETH, CBBTC, 10_000, address(router))
        );
        (uint256 got, uint256 gas) = _swap(USDC, amount, _p(CBBTC, s));
        assertEq(got, e - _fee(e));
        _clean();
        console.log("split then chain gas", gas);
    }

    /// Native ETH in, split over Metric and PancakeSwap V3, USDC out.
    function test_fork_route_native_metric_split() public onlyLive {
        uint256 amount = 0.4e18;
        uint256 a1 = amount * 2_500 / 10_000;
        uint256 snap = vm.snapshotState();
        uint256 e = ref.metric(METRIC, WETH, USDC, true, a1, address(ref)) + ref.v3(PCS_V3, WETH, USDC, amount - a1, address(ref));
        vm.revertToState(snap);
        UvExecutor14.Step[] memory s =
            Route14.two(Route14.metric(METRIC, WETH, USDC, true, 2_500, address(router)), Route14.v3(PCS_V3, WETH, USDC, 10_000, address(router)));
        vm.prank(user);
        uint256 got = router.swapNative{value: amount}(_p(USDC, s), block.timestamp);
        assertEq(got, e - _fee(e));
        _clean();
    }
}
