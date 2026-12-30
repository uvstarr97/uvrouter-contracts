// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {Test, console} from "forge-std/Test.sol";
import {ISignatureTransfer} from "permit2/src/interfaces/ISignatureTransfer.sol";
import {UvRouter15} from "../../src/v15/UvRouter15.sol";
import {UvExecutor15} from "../../src/v15/UvExecutor15.sol";
import {Config15} from "../../script/v15/Deploy15.s.sol";
import {PermitSigner} from "./utils/PermitSigner.sol";
import {Route15, IV4} from "./utils/Route15.sol";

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

    function pair(address p, address tIn, address tOut, uint256 amount, uint256 feePpm, address to)
        external
        returns (uint256 out)
    {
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

/// A Base fork (BASE_RPC; skipped when unset) with UvRouter15 deployed as the deploy script does.
abstract contract ForkBase15 is Test, PermitSigner {
    address constant USDC = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;
    address constant WETH = 0x4200000000000000000000000000000000000006;
    address constant CBBTC = 0xcbB7C0000aB88B473b1f5aFd9ef808440eed33Bf;
    address constant USDBC = 0xd9aAEc86B65D86f6A7B5B1b0c42FFA531710b6CA;
    address constant AERO = 0x940181a94A35A4569E4529A3CDfB74e38FD98631;
    address constant PM = 0x498581fF718922c3f8e6A244956aF099B2652b2b;
    IV4Quoter constant V4Q = IV4Quoter(0x0d5e0F971ED27FBfF6c2837bf31316121532048D);

    address constant UNI_V3 = 0xd0b53D9277642d899DF5C87A3966A349A798F224; // USDC/WETH 0.05%
    address constant UNI_V2 = 0x88A43bbDF9D098eEC7bCEda4e2494615dfD9bB9C; // USDC/WETH
    address constant AERO_V = 0xcDAC0d6c6C59727a65F871236188350531885C43; // USDC/WETH volatile
    address constant AERO_S = 0x27a8Afa3Bd49406e48a074350fB7b2020c43B2bD; // USDC/USDbC stable
    uint256 constant FEE = 500;
    uint256 constant V2_FEE_PPM = 3_000;
    uint256 constant QUOTED = type(uint256).max;

    UvRouter15 router;
    UvExecutor15 exec;
    RefSwap ref;
    address user = makeAddr("user");
    address feeTo = makeAddr("feeTo");
    bool live;

    function setUp() public virtual {
        string memory url = vm.envOr("BASE_RPC", string(""));
        if (bytes(url).length == 0) return;
        vm.createSelectFork(url, vm.envOr("BASE15_BLOCK", uint256(77_246_464)));
        live = true;
        (exec, router) = Config15.deploy(feeTo, address(this), FEE);
        Config15.check(router, exec, feeTo, address(this), FEE);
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
        return (x * FEE + 999_999) / 1_000_000;
    }

    function _p(address out, UvExecutor15.Step[] memory s) internal view returns (UvRouter15.SwapParams memory) {
        return UvRouter15.SwapParams(out, 1, user, false, FEE, address(exec), abi.encode(s), bytes32(0));
    }

    function _swap(address tin, uint256 amount, UvRouter15.SwapParams memory p)
        internal
        returns (uint256 got, uint256 gas)
    {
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

    function _v4Key(address a, address b, bool native, uint24 fee, int24 ts)
        internal
        pure
        returns (IV4.PoolKey memory k)
    {
        (k,,) = Route15.v4Key(a, b, fee, ts, address(0), native, WETH);
    }

    function _quoteV4(IV4.PoolKey memory k, address tin, uint256 amount) internal returns (uint256 out) {
        address cIn = tin == k.currency0 || tin == k.currency1 ? tin : address(0);
        uint256 snap = vm.snapshotState();
        (out,) = V4Q.quoteExactInputSingle(IV4Quoter.QuoteExactSingleParams(k, cIn == k.currency0, uint128(amount), ""));
        vm.revertToState(snap);
    }

    /// One pool: the router's output equals the reference swap's, less the fee.
    function _single(
        UvExecutor15.Step memory s,
        address tin,
        address tout,
        uint256 amount,
        uint256 expect,
        string memory name
    ) internal returns (uint256 gas) {
        uint256 got;
        (got, gas) = _swap(tin, amount, _p(tout, Route15.one(s)));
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

    function _refPair(address pool, address tin, address tout, uint256 amount, uint256 feePpm)
        internal
        returns (uint256 out)
    {
        uint256 snap = vm.snapshotState();
        out = ref.pair(pool, tin, tout, amount, feePpm, address(ref));
        vm.revertToState(snap);
    }
}

/// Swaps on real Base pools deliver exactly what a direct swap on the same pool pays, less the fee.
contract ForkBase15Test is ForkBase15 {
    function test_fork_uniswap_v3() public onlyLive {
        uint256 e = _refV3(UNI_V3, USDC, WETH, 1_000e6);
        _single(Route15.v3(UNI_V3, USDC, WETH, 10_000, address(router)), USDC, WETH, 1_000e6, e, "uniswap v3");
    }

    function test_fork_uniswap_v2() public onlyLive {
        uint256 e = _refPair(UNI_V2, WETH, USDC, 0.3e18, V2_FEE_PPM);
        _single(
            Route15.v2(UNI_V2, WETH, USDC, 10_000, V2_FEE_PPM, address(router)), WETH, USDC, 0.3e18, e, "uniswap v2"
        );
    }

    function test_fork_aerodrome_volatile_and_stable() public onlyLive {
        uint256 e = _refPair(AERO_V, USDC, WETH, 2_000e6, QUOTED);
        _single(
            Route15.solidly(AERO_V, USDC, WETH, 10_000, address(router)), USDC, WETH, 2_000e6, e, "aerodrome volatile"
        );
        e = _refPair(AERO_S, USDC, USDBC, 5_000e6, QUOTED);
        _single(
            Route15.solidly(AERO_S, USDC, USDBC, 10_000, address(router)), USDC, USDBC, 5_000e6, e, "aerodrome stable"
        );
    }

    function test_fork_v4() public onlyLive {
        IV4.PoolKey memory k = _v4Key(WETH, USDC, true, 500, 10);
        uint256 q = _quoteV4(k, address(0), 1e18);
        _single(Route15.v4(PM, k, WETH, USDC, 10_000, address(router)), WETH, USDC, 1e18, q, "v4 native in");
        // USDC in, native out, delivered as native.
        q = _quoteV4(k, USDC, 2_000e6);
        UvRouter15.SwapParams memory p = _p(WETH, Route15.one(Route15.v4(PM, k, USDC, WETH, 10_000, address(router))));
        p.unwrapNative = true;
        uint256 e0 = user.balance;
        (uint256 got,) = _swap(USDC, 2_000e6, p);
        assertEq(got, q - _fee(q));
        assertEq(user.balance - e0, got);
        // ETH in by swapNative.
        q = _quoteV4(k, address(0), 0.5e18);
        p = _p(USDC, Route15.one(Route15.v4(PM, k, WETH, USDC, 10_000, address(router))));
        vm.prank(user);
        got = router.swapNative{value: 0.5e18}(p, block.timestamp);
        assertEq(got, q - _fee(q));
        _clean();
    }

    /// Fee 0 on a router deployed with minimum 0: the whole output, and the fee recipient untouched.
    function test_fork_zero_fee() public onlyLive {
        (UvExecutor15 e0, UvRouter15 r0) = Config15.deploy(feeTo, address(this), 0);
        Config15.check(r0, e0, feeTo, address(this), 0);
        uint256 e = _refV3(UNI_V3, WETH, USDC, 1e18);
        UvRouter15.SwapParams memory p = _p(USDC, Route15.one(Route15.v3(UNI_V3, WETH, USDC, 10_000, address(r0))));
        (p.feePpm, p.executor) = (0, address(e0));
        vm.prank(user);
        assertEq(r0.swapNative{value: 1 ether}(p, block.timestamp), e);
        assertEq(IERC20F(USDC).balanceOf(feeTo), 0);
        // The other router's executor is refused.
        p.executor = address(exec);
        vm.prank(user);
        vm.expectRevert(UvRouter15.BadExecutor.selector);
        r0.swapNative{value: 1 ether}(p, block.timestamp);
    }

    /// A signed swap through the deployed Permit2, sent by somebody else; altered or repeated it fails.
    function test_fork_permit2() public onlyLive {
        (address signer, uint256 key) = makeAddrAndKey("UvRouter15 fork test signer");
        assertEq(signer.code.length, 0, "signer has code");
        deal(USDC, signer, 1_000e6);
        vm.prank(signer);
        IERC20F(USDC).approve(Config15.PERMIT2, type(uint256).max);
        uint256 e = _refV3(UNI_V3, USDC, WETH, 1_000e6);
        UvRouter15.SwapParams memory p = _p(WETH, Route15.one(Route15.v3(UNI_V3, USDC, WETH, 10_000, address(router))));
        ISignatureTransfer.PermitTransferFrom memory permit = ISignatureTransfer.PermitTransferFrom(
            ISignatureTransfer.TokenPermissions(USDC, 1_000e6), 7, block.timestamp + 600
        );
        bytes memory sig = _sign(router, key, permit, router.witnessHash(p));
        p.minOut = 2;
        vm.expectRevert();
        router.swapWithPermit2(permit, signer, p, sig);
        p.minOut = 1;
        assertEq(router.swapWithPermit2(permit, signer, p, sig), e - _fee(e));
        assertEq(IERC20F(USDC).balanceOf(signer), 0);
        vm.expectRevert();
        router.swapWithPermit2(permit, signer, p, sig);
        _clean();
    }
}
