// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {ISignatureTransfer} from "permit2/src/interfaces/ISignatureTransfer.sol";
import {UvRouter} from "../src/UvRouter.sol";
import {BscConfig} from "../script/BscConfig.sol";
import {PermitSigner} from "./utils/Base.sol";

interface IERC20D {
    function balanceOf(address) external view returns (uint256);
    function approve(address, uint256) external returns (bool);
    function decimals() external view returns (uint8);
}

interface IPair {
    function getReserves() external view returns (uint112, uint112, uint32);
    function token0() external view returns (address);
}

interface IPancakePoolDeployer {
    function factoryAddress() external view returns (address);
    function deploy(address factory, address token0, address token1, uint24 fee, int24 tickSpacing)
        external
        returns (address);
}

/// Review B fork checks (BSC_RPC=https://bsc-rpc.publicnode.com).
contract ReviewBForkTest is PermitSigner {
    address constant PANCAKE_V3_FACTORY = 0x0BFbCF9fa4f9C56B0F40a671Ad40E0805A091865;
    address constant WBNB = BscConfig.WBNB;
    address constant USDT = BscConfig.USDT;
    address constant CAKE = BscConfig.CAKE;
    UvRouter router;
    address feeTo = makeAddr("feeTo");
    uint256 userKey = uint256(keccak256("uvrouter review b fork user"));
    address user = vm.addr(userKey);

    function setUp() public {
        string memory rpc = vm.envOr("BSC_RPC", string(""));
        if (bytes(rpc).length == 0) {
            vm.skip(true);
            return;
        }
        vm.createSelectFork(rpc);
        router = BscConfig.deploy(feeTo);
        deal(USDT, user, 5_000 ether);
        vm.deal(user, 100 ether);
        vm.prank(user);
        IERC20D(USDT).approve(BscConfig.PERMIT2, type(uint256).max);
    }

    function _empty() internal view {
        address[3] memory t = [WBNB, USDT, CAKE];
        for (uint256 i; i < 3; ++i) {
            assertEq(IERC20D(t[i]).balanceOf(address(router)), 0);
        }
        assertEq(address(router).balance, 0);
    }

    /// P2: the Pancake V3 PoolDeployer (venue v3[0]) only deploys for its
    /// factory, so nobody can place other code at a derived pool address.
    function test_B_fork_p2_pancakeV3Deployer_onlyFactory() public {
        IPancakePoolDeployer d = IPancakePoolDeployer(BscConfig.v3Venues()[0].deployer);
        assertEq(d.factoryAddress(), PANCAKE_V3_FACTORY);
        vm.prank(makeAddr("attacker"));
        vm.expectRevert();
        d.deploy(PANCAKE_V3_FACTORY, address(0x1234), address(0x5678), 777, 1);
    }

    /// P6: every capped token really has 18 decimals, so the caps are the
    /// intended ~$10k figures (15 BNB, 10k USDT/USDC/BUSD, 3 ETH, 0.1 BTCB, 4k CAKE).
    function test_B_fork_p6_capTokenDecimals() public view {
        (address[] memory t, uint256[] memory c) = BscConfig.caps();
        for (uint256 i; i < t.length; ++i) {
            assertEq(IERC20D(t[i]).decimals(), 18);
            assertEq(router.inputCap(t[i]), c[i]);
        }
        assertEq(router.OTHER_TOKEN_CAP(), 0);
    }

    /// P6: the Uniswap V2 venue (30 bps) pays exactly the constant-product amount.
    function test_B_fork_p6_uniswapV2Venue_exact() public {
        UvRouter.Hop memory h = hop(0, 1, 0, WBNB);
        address pair = router.poolFor(USDT, h);
        (uint112 r0, uint112 r1,) = IPair(pair).getReserves();
        (uint256 rIn, uint256 rOut) = IPair(pair).token0() == USDT ? (uint256(r0), uint256(r1)) : (uint256(r1), uint256(r0));
        uint256 amount = 10 ether;
        uint256 x = amount * 9970;
        uint256 gross = x * rOut / (rIn * 10_000 + x);
        uint256 net = gross - gross * FEE_BPS / 10_000;
        UvRouter.SwapParams memory p = params1(h, net, user);
        ISignatureTransfer.PermitTransferFrom memory permit = permitFor(USDT, amount, 0);
        uint256 got = router.swapWithPermit2(permit, user, p, sign(userKey, router, permit, p));
        assertEq(got, net);
        _empty();
    }

    /// P3/P5/P7: 4 hops over V2 and V3 venues, ending in native BNB: user's
    /// BNB rises by exactly `received`, router ends empty. (The reviewer's
    /// route came back to USDT, the input, at hop 3; since the A-01 fix a
    /// path may not return to the input token, which is asserted first.)
    function test_B_fork_p3_fourHopsAllVenues_unwrap() public {
        UvRouter.SwapParams memory p;
        p.hops = new UvRouter.Hop[](4);
        p.hops[0] = hop(1, 1, 500, WBNB); // USDT -> WBNB uniswap v3
        p.hops[1] = hop(0, 0, 0, CAKE); // WBNB -> CAKE pancake v2
        p.hops[2] = hop(0, 0, 0, USDT); // CAKE -> USDT pancake v2: back to the input
        p.hops[3] = hop(1, 0, 100, WBNB); // USDT -> WBNB pancake v3
        p.tokenOut = WBNB;
        p.unwrapNative = true;
        p.minOut = 1;
        p.recipient = user;
        p.feeBps = FEE_BPS;
        ISignatureTransfer.PermitTransferFrom memory permit = permitFor(USDT, 1_000 ether, 1);
        bytes memory sig = sign(userKey, router, permit, p);
        vm.expectRevert(UvRouter.BadPath.selector);
        router.swapWithPermit2(permit, user, p, sig);

        p.hops[0] = hop(0, 0, 0, CAKE); // USDT -> CAKE pancake v2
        p.hops[1] = hop(1, 0, 2500, WBNB); // CAKE -> WBNB pancake v3
        p.hops[2] = hop(0, 0, 0, CAKE); // WBNB -> CAKE pancake v2
        p.hops[3] = hop(1, 0, 2500, WBNB); // CAKE -> WBNB pancake v3
        uint256 before = user.balance;
        uint256 got = router.swapWithPermit2(permit, user, p, sign(userKey, router, permit, p));
        assertEq(user.balance - before, got);
        assertGt(got, 0.5 ether);
        _empty();
    }

    /// P7: native in with a V2 first hop (WBNB is transferred to the pair).
    function test_B_fork_p7_nativeIn_v2FirstHop() public {
        uint256 before = IERC20D(CAKE).balanceOf(user);
        vm.prank(user);
        uint256 got = router.swapNative{value: 1 ether}(params1(hop(0, 0, 0, CAKE), 1, user), block.timestamp);
        assertEq(IERC20D(CAKE).balanceOf(user) - before, got);
        _empty();
    }
}
