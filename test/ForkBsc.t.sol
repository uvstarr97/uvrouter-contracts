// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {console} from "forge-std/Test.sol";
import {ISignatureTransfer} from "permit2/src/interfaces/ISignatureTransfer.sol";
import {UvRouter} from "../src/UvRouter.sol";
import {BscConfig} from "../script/BscConfig.sol";
import {PermitSigner} from "./utils/Base.sol";

interface IERC20F {
    function balanceOf(address) external view returns (uint256);
    function approve(address, uint256) external returns (bool);
}

interface IV2Factory {
    function getPair(address, address) external view returns (address);
}

interface IV3Factory {
    function getPool(address, address, uint24) external view returns (address);
}

interface IV2Router {
    function getAmountsOut(uint256, address[] calldata) external view returns (uint256[] memory);
}

interface IQuoterV2 {
    struct QuoteExactInputSingleParams {
        address tokenIn;
        address tokenOut;
        uint256 amountIn;
        uint24 fee;
        uint160 sqrtPriceLimitX96;
    }

    function quoteExactInputSingle(QuoteExactInputSingleParams memory)
        external
        returns (uint256 amountOut, uint160, uint32, uint256);
}

/// Real routes on a BSC fork (public keyless RPC). Skipped without BSC_RPC:
///   BSC_RPC=https://bsc-rpc.publicnode.com forge test --match-contract ForkBsc -vv
contract ForkBscTest is PermitSigner {
    address constant PANCAKE_V2_FACTORY = 0xcA143Ce32Fe78f1f7019d7d551a6402fC5350c73;
    address constant UNI_V2_FACTORY = 0x8909Dc15e40173Ff4699343b6eB8132c65e18eC6;
    address constant PANCAKE_V3_FACTORY = 0x0BFbCF9fa4f9C56B0F40a671Ad40E0805A091865;
    address constant UNI_V3_FACTORY = 0xdB1d10011AD0Ff90774D0C6Bb92e5C5c8b4461F7;
    address constant PANCAKE_V2_ROUTER = 0x10ED43C718714eb63d5aA57B78B54704E256024E;
    address constant PANCAKE_V3_QUOTER = 0xB048Bbc1Ee6b733FFfCFb9e9CeF7375518e25997;
    address constant UNI_V3_QUOTER = 0x78D78E420Da98ad378D7799bE8f4AF69033EB077;

    address constant WBNB = BscConfig.WBNB;
    address constant USDT = BscConfig.USDT;
    address constant CAKE = BscConfig.CAKE;

    UvRouter router;
    address feeTo = makeAddr("feeTo");
    // Not a trivial key: well-known keys (0xC0FFEE...) are live accounts on
    // BSC, some with EIP-7702 code that changes how Permit2 checks signatures.
    uint256 userKey = uint256(keccak256("uvrouter fork test user"));
    address user = vm.addr(userKey);

    function setUp() public {
        string memory rpc = vm.envOr("BSC_RPC", string(""));
        if (bytes(rpc).length == 0) {
            vm.skip(true);
            return;
        }
        vm.createSelectFork(rpc);
        router = BscConfig.deploy(feeTo);
        BscConfig.check(router, feeTo); // the deploy script's read-back passes
        deal(USDT, user, 5_000 ether);
        deal(CAKE, user, 1_000 ether);
        vm.deal(user, 100 ether);
        vm.startPrank(user);
        IERC20F(USDT).approve(BscConfig.PERMIT2, type(uint256).max);
        IERC20F(CAKE).approve(BscConfig.PERMIT2, type(uint256).max);
        vm.stopPrank();
    }

    function _swap(address tokenIn, uint256 amount, UvRouter.SwapParams memory p, uint256 nonce)
        internal
        returns (uint256 got, uint256 gas)
    {
        ISignatureTransfer.PermitTransferFrom memory permit = permitFor(tokenIn, amount, nonce);
        bytes memory sig = sign(userKey, router, permit, p);
        uint256 g = gasleft();
        got = router.swapWithPermit2(permit, user, p, sig);
        gas = g - gasleft();
    }

    function _net(uint256 gross) internal pure returns (uint256) {
        return gross - gross * FEE_BPS / 10_000;
    }

    function _assertEmpty() internal view {
        address[3] memory t = [WBNB, USDT, CAKE];
        for (uint256 i; i < 3; ++i) {
            assertEq(IERC20F(t[i]).balanceOf(address(router)), 0);
        }
        assertEq(address(router).balance, 0);
    }

    function _v3Quote(address quoter, address tIn, address tOut, uint256 amount, uint24 fee)
        internal
        returns (uint256 out)
    {
        uint256 snap = vm.snapshotState();
        (out,,,) = IQuoterV2(quoter).quoteExactInputSingle(
            IQuoterV2.QuoteExactInputSingleParams({
                tokenIn: tIn,
                tokenOut: tOut,
                amountIn: amount,
                fee: fee,
                sqrtPriceLimitX96: 0
            })
        );
        vm.revertToState(snap);
    }

    /// Every configured venue derives the addresses its factory reports.
    function test_fork_create2DerivationMatchesFactories() public view {
        UvRouter.Hop memory h;
        h.tokenOut = USDT;
        h.kind = 0;
        h.venue = 0;
        assertEq(router.poolFor(WBNB, h), IV2Factory(PANCAKE_V2_FACTORY).getPair(WBNB, USDT), "pancake v2");
        h.venue = 1;
        assertEq(router.poolFor(WBNB, h), IV2Factory(UNI_V2_FACTORY).getPair(WBNB, USDT), "uniswap v2");
        h.kind = 1;
        uint24[4] memory pancakeFees = [uint24(100), 500, 2500, 10000];
        for (uint256 i; i < 4; ++i) {
            h.venue = 0;
            h.fee = pancakeFees[i];
            address want = IV3Factory(PANCAKE_V3_FACTORY).getPool(WBNB, USDT, h.fee);
            if (want != address(0)) assertEq(router.poolFor(WBNB, h), want, "pancake v3");
        }
        h.venue = 1;
        h.fee = 500;
        assertEq(router.poolFor(WBNB, h), IV3Factory(UNI_V3_FACTORY).getPool(WBNB, USDT, 500), "uniswap v3");
        h.venue = 0;
        h.fee = 2500;
        h.tokenOut = WBNB;
        assertEq(router.poolFor(CAKE, h), IV3Factory(PANCAKE_V3_FACTORY).getPool(CAKE, WBNB, 2500), "cake v3");
    }

    /// USDT -> WBNB on PancakeSwap V2: exactly the router's getAmountsOut,
    /// less our fee.
    function test_fork_pancakeV2_usdtToWbnb() public {
        uint256 amount = 1_000 ether;
        address[] memory path = new address[](2);
        (path[0], path[1]) = (USDT, WBNB);
        uint256 expected = IV2Router(PANCAKE_V2_ROUTER).getAmountsOut(amount, path)[1];
        UvRouter.SwapParams memory p = params1(hop(0, 0, 0, WBNB), _net(expected), user);
        (uint256 got, uint256 gas) = _swap(USDT, amount, p, 0);
        assertEq(got, _net(expected));
        assertEq(IERC20F(WBNB).balanceOf(user), got);
        console.log("gas pancake v2 USDT->WBNB (permit2):", gas);
        _assertEmpty();
    }

    /// CAKE -> WBNB on PancakeSwap V3 (0.25%): exactly QuoterV2's figure, less fee.
    function test_fork_pancakeV3_cakeToWbnb() public {
        uint256 amount = 500 ether;
        uint256 expected = _v3Quote(PANCAKE_V3_QUOTER, CAKE, WBNB, amount, 2500);
        UvRouter.SwapParams memory p = params1(hop(1, 0, 2500, WBNB), _net(expected), user);
        (uint256 got, uint256 gas) = _swap(CAKE, amount, p, 0);
        assertEq(got, _net(expected));
        console.log("gas pancake v3 CAKE->WBNB (permit2):", gas);
        _assertEmpty();
    }

    /// USDT -> WBNB (Pancake V3 0.01%) -> CAKE (Pancake V2): mixed two hops.
    function test_fork_mixed_usdtToCake() public {
        uint256 amount = 2_000 ether;
        uint256 wbnb = _v3Quote(PANCAKE_V3_QUOTER, USDT, WBNB, amount, 100);
        address[] memory path = new address[](2);
        (path[0], path[1]) = (WBNB, CAKE);
        uint256 cake = IV2Router(PANCAKE_V2_ROUTER).getAmountsOut(wbnb, path)[1];
        UvRouter.SwapParams memory p = params2(hop(1, 0, 100, WBNB), hop(0, 0, 0, CAKE), _net(cake), user);
        (uint256 got, uint256 gas) = _swap(USDT, amount, p, 0);
        assertEq(got, _net(cake));
        console.log("gas USDT->WBNB(v3)->CAKE(v2) (permit2):", gas);
        _assertEmpty();
    }

    /// Native BNB in -> USDT on Uniswap V3 0.05%.
    function test_fork_nativeIn_uniswapV3() public {
        uint256 amount = 2 ether;
        uint256 expected = _v3Quote(UNI_V3_QUOTER, WBNB, USDT, amount, 500);
        UvRouter.SwapParams memory p = params1(hop(1, 1, 500, USDT), _net(expected), user);
        uint256 before = IERC20F(USDT).balanceOf(user);
        vm.prank(user);
        uint256 g = gasleft();
        uint256 got = router.swapNative{value: amount}(p, block.timestamp);
        console.log("gas native BNB->USDT uniswap v3:", g - gasleft());
        assertEq(got, _net(expected));
        assertEq(IERC20F(USDT).balanceOf(user) - before, got);
        _assertEmpty();
    }

    /// USDT -> BNB (unwrapped) through Pancake V2 then nothing else.
    function test_fork_nativeOut_pancakeV2() public {
        uint256 amount = 500 ether;
        address[] memory path = new address[](2);
        (path[0], path[1]) = (USDT, WBNB);
        uint256 expected = IV2Router(PANCAKE_V2_ROUTER).getAmountsOut(amount, path)[1];
        UvRouter.SwapParams memory p = params1(hop(0, 0, 0, WBNB), _net(expected), user);
        p.unwrapNative = true;
        uint256 before = user.balance;
        (uint256 got, uint256 gas) = _swap(USDT, amount, p, 0);
        assertEq(user.balance - before, got);
        assertEq(got, _net(expected));
        console.log("gas USDT->BNB pancake v2 unwrap (permit2):", gas);
        _assertEmpty();
    }

    /// Over the BSC cap is refused (15 BNB).
    function test_fork_capRefusesLargeSwap() public {
        UvRouter.SwapParams memory p = params1(hop(1, 1, 500, USDT), 1, user);
        vm.prank(user);
        vm.expectRevert(abi.encodeWithSelector(UvRouter.OverCap.selector, 16 ether, 15 ether));
        router.swapNative{value: 16 ether}(p, block.timestamp);
    }
}
