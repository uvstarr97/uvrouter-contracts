// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {console} from "forge-std/Test.sol";
import {ISignatureTransfer} from "permit2/src/interfaces/ISignatureTransfer.sol";
import {UvRouter} from "../src/UvRouter.sol";
import {BscConfig} from "../script/BscConfig.sol";
import {PermitSigner} from "./utils/Base.sol";
import {Local} from "./utils/Local.sol";
import {MockERC20, MiniV3Pool} from "./utils/Mocks.sol";

interface IERC20A {
    function balanceOf(address) external view returns (uint256);
    function approve(address, uint256) external returns (bool);
    function transfer(address, uint256) external returns (bool);
}

interface IUniV3FactoryA {
    function createPool(address, address, uint24) external returns (address);
}

interface IUniV3PoolA {
    function initialize(uint160) external;
    function mint(address, int24, int24, uint128, bytes calldata) external returns (uint256, uint256);
}

/// Review A, ported from the reviewer's PoC suite.
/// Fork PoCs: BSC_RPC=https://bsc-rpc.publicnode.com forge test --match-contract AuditAFork -vv
contract AuditAFork is PermitSigner {
    address constant UNI_V3_FACTORY = 0xdB1d10011AD0Ff90774D0C6Bb92e5C5c8b4461F7;
    address constant WBNB = BscConfig.WBNB;
    address constant USDT = BscConfig.USDT;

    UvRouter router;
    address feeTo = makeAddr("feeTo");
    address user = makeAddr("audit A user");
    MockERC20 dust;

    function setUp() public {
        string memory rpc = vm.envOr("BSC_RPC", string(""));
        if (bytes(rpc).length == 0) {
            vm.skip(true);
            return;
        }
        vm.createSelectFork(rpc);
        router = BscConfig.deploy(feeTo);
        vm.deal(user, 100 ether);
    }

    function uniswapV3MintCallback(uint256 a0, uint256 a1, bytes calldata) external {
        (address t0, address t1) = address(dust) < USDT ? (address(dust), USDT) : (USDT, address(dust));
        if (a0 > 0) IERC20A(t0).transfer(msg.sender, a0);
        if (a1 > 0) IERC20A(t1).transfer(msg.sender, a1);
    }

    /// A-01 (fixed): the fee used to be taken only from `tokenOut`, and an
    /// unspent intermediate token was refunded fee-free. Appending a last hop
    /// into a self-made dust pool (real Uniswap V3 pool, worthless token, a
    /// few wei of liquidity) turned "BNB -> USDT" into a swap whose whole
    /// real output came back as a fee-free "refund". The refund of an
    /// intermediate now pays the same fee, so the bypass pays what the
    /// honest route pays (and the user gets no more).
    function test_A01_fork_feeBypass_dustPoolRefund_paysTheFee() public {
        // Attacker/user prepares a dust pool USDT/DUST on Uniswap V3 (1% tier, spacing 200).
        dust = new MockERC20("DUST", 18);
        address pool = IUniV3FactoryA(UNI_V3_FACTORY).createPool(USDT, address(dust), 10000);
        IUniV3PoolA(pool).initialize(uint160(1 << 96));
        dust.mint(address(this), 1e18);
        deal(USDT, address(this), 1e6); // a millionth of a millionth of a dollar
        IUniV3PoolA(pool).mint(address(this), -200, 200, 1e6, "");

        // Honest reference: BNB -> USDT, one hop, fee is paid.
        UvRouter.SwapParams memory honest;
        honest.hops = new UvRouter.Hop[](1);
        honest.hops[0] = hop(1, 0, 500, USDT);
        honest.tokenOut = USDT;
        honest.minOut = 1;
        honest.recipient = user;
        honest.feeBps = FEE_BPS;
        uint256 snap = vm.snapshotState();
        vm.prank(user);
        uint256 honestGot = router.swapNative{value: 1 ether}(honest, block.timestamp);
        uint256 honestFee = IERC20A(USDT).balanceOf(feeTo);
        assertGt(honestFee, 0);
        vm.revertToState(snap);

        // Bypass: BNB -> USDT -> DUST, tokenOut = DUST, minOut = 1.
        UvRouter.SwapParams memory p;
        p.hops = new UvRouter.Hop[](2);
        p.hops[0] = hop(1, 0, 500, USDT);
        p.hops[1] = hop(1, 1, 10000, address(dust));
        p.tokenOut = address(dust);
        p.minOut = 1;
        p.recipient = user;
        p.feeBps = FEE_BPS;
        vm.prank(user);
        uint256 g = gasleft();
        router.swapNative{value: 1 ether}(p, block.timestamp);
        g -= gasleft();

        uint256 got = IERC20A(USDT).balanceOf(user);
        uint256 fee = IERC20A(USDT).balanceOf(feeTo);
        console.log("honest: user USDT", honestGot, "fee USDT", honestFee);
        console.log("bypass: user USDT", got, "fee USDT", fee);
        console.log("bypass gas", g, "fee paid in DUST wei", dust.balanceOf(feeTo));
        // The refunded USDT paid the fee: same fee as the honest route, to
        // within the few wei the dust pool took, and the user gets no more.
        assertApproxEqAbs(fee, honestFee, 1e6, "the refund paid the fee");
        assertLe(got, honestGot, "no gain over the honest, fee-paying route");
        assertEq(IERC20A(USDT).balanceOf(address(router)), 0, "router holds nothing");
    }

    /// Coverage gap in the shipped fork suite: venue v2[1] (Uniswap V2 on BSC)
    /// is derived there but never swapped on. It works, at exactly 30 bps.
    function test_A00_fork_uniswapV2Venue_swaps() public {
        UvRouter.SwapParams memory p;
        p.hops = new UvRouter.Hop[](1);
        p.hops[0] = hop(0, 1, 0, USDT);
        p.tokenOut = USDT;
        p.minOut = 1;
        p.recipient = user;
        p.feeBps = FEE_BPS;
        address pair = router.poolFor(WBNB, p.hops[0]);
        (uint112 r0, uint112 r1,) = IPairA(pair).getReserves();
        (uint256 rIn, uint256 rOut) = WBNB < USDT ? (uint256(r0), uint256(r1)) : (uint256(r1), uint256(r0));
        uint256 x = 0.001 ether * 997;
        uint256 gross = x * rOut / (rIn * 1000 + x);
        vm.prank(user);
        uint256 got = router.swapNative{value: 0.001 ether}(p, block.timestamp);
        console.log("uni v2 reserves", rIn, rOut, got);
        assertEq(got, gross - gross * FEE_BPS / 10_000);
    }
}

interface IPairA {
    function getReserves() external view returns (uint112, uint112, uint32);
}

/// EIP-1271 contract wallet (a Safe, or an EIP-7702 account: Permit2 asks
/// the owner's code whenever the owner has code). It accepts one exact
/// digest with one exact, deliberately non-65-byte signature.
contract Wallet1271 {
    bytes32 public okDigest;
    bytes public okSig;

    function approve(address token, address spender) external {
        IERC20A(token).approve(spender, type(uint256).max);
    }

    function allow(bytes32 digest, bytes calldata sig) external {
        (okDigest, okSig) = (digest, sig);
    }

    function isValidSignature(bytes32 digest, bytes calldata sig) external view returns (bytes4) {
        return digest == okDigest && keccak256(sig) == keccak256(okSig) ? bytes4(0x1626ba7e) : bytes4(0xffffffff);
    }
}

/// Audit A, local PoCs (no network), and the fix round's regression tests.
contract AuditALocal is Local {
    /// A-02: anything sitting in the router (a mistaken transfer, an airdrop)
    /// belongs to whoever swaps next: here eve takes 1e18 B for 1e6 wei of BNB.
    function test_A02_strayTokens_takenByNextCaller() public {
        B.mint(address(router), 1e18); // someone's mistake
        UvRouter.SwapParams memory p = params1(v3Hop(0, 2500, address(B)), 1, eve);
        vm.deal(eve, 1e6);
        vm.prank(eve);
        uint256 got = router.swapNative{value: 1e6}(p, block.timestamp);
        assertGt(got, 0.999e18);
    }

    /// A-03: fee rounds to zero when the output is below 10_000 / FEE_BPS base
    /// units (2_000 at 5 bps): free for low-decimals / high-unit-value tokens.
    function test_A03_feeRoundsToZero() public {
        // A -> B -> C(6 decimals) is 1e24 B : 1e12 C; sell little enough to get < 2000 units of C.
        UvRouter.SwapParams memory p = params2(v2Hop(address(B)), v2Hop(address(C)), 1, alice);
        uint256 got = swapAs(aliceKey, address(A), 5e14, 0, p);
        assertGt(got, 0);
        assertLt(got, 2000);
        assertEq(C.balanceOf(feeTo), 0, "no fee at all");
    }

    /// A-04: a relayed signature can be executed by anyone first; the result is
    /// what alice signed, but the transaction that carried it (e.g. inside an
    /// integrator's multi-step call) reverts with Permit2's InvalidNonce.
    function test_A04_frontRunSignature_originalCallReverts() public {
        UvRouter.SwapParams memory p = params1(v2Hop(address(B)), 1, alice);
        ISignatureTransfer.PermitTransferFrom memory permit = permitFor(address(A), 1e18, 7);
        bytes memory sig = sign(aliceKey, router, permit, p);
        vm.prank(eve);
        router.swapWithPermit2(permit, alice, p, sig);
        vm.expectRevert();
        router.swapWithPermit2(permit, alice, p, sig);
    }

    /// A-01 (fixed), locally: A -V2-> B -V3-> C where the V3 pool stops
    /// half way (MiniV3Pool PARTIAL, like a near-empty pool). The B left over
    /// was swapped into, so its refund pays the fee like the output does.
    function test_A01_intermediateRefund_paysTheFee() public {
        MiniV3Pool(router.poolFor(address(B), v3Hop(1, 3000, address(C)))).setMode(4);
        uint256 amount = 1e21;
        (uint256 rA, uint256 rB) = reserves(address(A), address(B));
        uint256 b = v2Out(amount, rA, rB);
        uint256 left = b - b / 2;
        UvRouter.SwapParams memory p = params2(v2Hop(address(B)), v3Hop(1, 3000, address(C)), 1, bob);
        uint256 got = swapAs(aliceKey, address(A), amount, 0, p);
        uint256 c = b / 2; // 1:1 pool
        assertEq(got, c - c * FEE_BPS / 10_000, "output less fee");
        assertEq(B.balanceOf(feeTo), left * FEE_BPS / 10_000, "fee on the refunded intermediate");
        assertEq(B.balanceOf(alice), left - left * FEE_BPS / 10_000, "refund to the payer, less the fee");
        assertRouterEmpty();
    }

    /// A-01 (fixed): unspent INPUT is still refunded as is (it was never
    /// swapped), and a path can no longer come back to the input token to
    /// launder a swapped amount into that fee-free refund.
    function test_A01_pathBackToInput_refused_unspentInput_feeFree() public {
        UvRouter.SwapParams memory p = params2(v2Hop(address(B)), v2Hop(address(A)), 1, alice);
        p.hops = new UvRouter.Hop[](3);
        p.hops[0] = v2Hop(address(B));
        p.hops[1] = v2Hop(address(A));
        p.hops[2] = v3Hop(0, 500, address(B));
        p.tokenOut = address(B);
        ISignatureTransfer.PermitTransferFrom memory permit = permitFor(address(A), 1e18, 0);
        bytes memory sig = sign(aliceKey, router, permit, p);
        vm.expectRevert(UvRouter.BadPath.selector);
        router.swapWithPermit2(permit, alice, p, sig);

        MiniV3Pool(router.poolFor(address(A), v3Hop(0, 500, address(B)))).setMode(4);
        uint256 before = A.balanceOf(alice);
        swapAs(aliceKey, address(A), 1e18, 1, params1(v3Hop(0, 500, address(B)), 1, alice));
        assertEq(before - A.balanceOf(alice), 1e18 / 2, "unspent input back in full");
        assertEq(A.balanceOf(feeTo), 0, "no fee on input never swapped");
        assertRouterEmpty();
    }

    /// Dust donated in an intermediate token cannot block routes through it
    /// (no "leftover => revert" rule): it is refunded, less the fee.
    function test_A01_donatedIntermediateDust_doesNotBlockRoutes() public {
        B.mint(address(router), 7);
        UvRouter.SwapParams memory p = params2(v2Hop(address(B)), v2Hop(address(C)), 1, alice);
        assertGt(swapAs(aliceKey, address(A), 1e20, 0, p), 0);
        assertRouterEmpty();
    }

    /// A-16: a contract wallet (EIP-1271; EIP-7702 accounts take the same
    /// path in Permit2) swaps with a signature that is not 65 bytes.
    function test_A16_eip1271Wallet_variableLengthSignature() public {
        Wallet1271 w = new Wallet1271();
        A.mint(address(w), 1e20);
        w.approve(address(A), address(permit2));
        UvRouter.SwapParams memory p = params1(v2Hop(address(B)), 1, address(w));
        ISignatureTransfer.PermitTransferFrom memory permit = permitFor(address(A), 1e20, 0);
        bytes memory sig = abi.encodePacked(bytes32("contract"), bytes32("wallet"), bytes32("sig"), uint8(1)); // 97 bytes
        w.allow(permitDigest(router, permit, p), sig);
        vm.prank(eve); // anyone may relay it
        uint256 got = router.swapWithPermit2(permit, address(w), p, sig);
        assertEq(B.balanceOf(address(w)), got);
        assertEq(A.balanceOf(address(w)), 0);
        // A changed swap is refused by the wallet.
        A.mint(address(w), 1e20);
        p.minOut = 2;
        permit.nonce = 1;
        vm.expectRevert();
        router.swapWithPermit2(permit, address(w), p, sig);
    }

    /// A-05: anyone can make the router emit `Swapped` with any payer-less
    /// figures using self-made tokens/pools: off-chain volume or fee
    /// accounting must not trust the event alone. (Here: huge "volume" in a
    /// token eve mints herself.)
    function test_A05_eventVolumeIsForgeable() public {
        MockERC20 fake = new MockERC20("FAKE", 18);
        seedV2(address(weth), address(fake), 1, 5e33);
        UvRouter.SwapParams memory p = params1(v2Hop(address(fake)), 1, eve);
        vm.deal(eve, 1e6);
        vm.prank(eve);
        uint256 got = router.swapNative{value: 1e6}(p, block.timestamp);
        assertGt(got, 1e33);
    }
}
