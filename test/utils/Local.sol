// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {ISignatureTransfer} from "permit2/src/interfaces/ISignatureTransfer.sol";
import {UvRouter} from "../../src/UvRouter.sol";
import {PermitSigner} from "./Base.sol";
import {
    MockERC20,
    MockWETH,
    TaxToken,
    MiniV2Factory,
    MiniV2Pair,
    MiniV3Deployer,
    MiniV3Pool,
    MiniAeroFactory,
    MiniAeroPool,
    MiniCLFactory
} from "./Mocks.sol";

/// A local world: real Permit2, mock tokens, mini V2 factory (venue v2[0]),
/// a Pancake-flavoured V3 deployer (v3[0]), a Uniswap-flavoured one (v3[1]),
/// an Aerodrome-style clone factory (aero[0]) and a Slipstream-style one (cl[0]).
abstract contract Local is PermitSigner {
    uint256 internal constant CAP = 1e30;

    ISignatureTransfer internal permit2;
    UvRouter internal router;
    MockWETH internal weth;
    MockERC20 internal A;
    MockERC20 internal B;
    MockERC20 internal C;
    TaxToken internal tax;
    MiniV2Factory internal v2;
    MiniV3Deployer internal v3p;
    MiniV3Deployer internal v3u;
    MiniAeroFactory internal aero;
    MiniCLFactory internal cl;

    address internal feeTo = makeAddr("feeTo");
    uint256 internal aliceKey = 0xA11CE;
    address internal alice = vm.addr(aliceKey);
    uint256 internal bobKey = 0xB0B;
    address internal bob = vm.addr(bobKey);
    address internal eve = makeAddr("eve");

    function setUp() public virtual {
        // Permit2 is loaded by name, not imported, so a filtered forge test
        // run does not build it. Say so instead of "no matching artifact".
        require(vm.exists("out/Permit2.sol/Permit2.json"), "no Permit2 artifact: run `forge build` first");
        permit2 = ISignatureTransfer(deployCode("Permit2.sol:Permit2"));
        weth = new MockWETH();
        A = new MockERC20("A", 18);
        B = new MockERC20("B", 18);
        C = new MockERC20("C", 6);
        tax = new TaxToken(500); // 5% on every transfer
        v2 = new MiniV2Factory();
        v3p = new MiniV3Deployer(true);
        v3u = new MiniV3Deployer(false);
        aero = new MiniAeroFactory();
        cl = new MiniCLFactory();

        router = deployRouter(MAX_FEE, new address[](0), new uint256[](0), CAP);

        // V2 pairs, 1e24 / 1e24-ish liquidity.
        seedV2(address(A), address(B), 1e24, 2e24);
        seedV2(address(B), address(C), 1e24, 1e12);
        seedV2(address(A), address(weth), 1e24, 1e22);
        seedV2(address(tax), address(B), 1e24, 1e24);
        // V3 pools at fixed prices.
        seedV3(v3p, address(A), address(B), 500, 2, 1);
        seedV3(v3u, address(B), address(C), 3000, 1, 1);
        seedV3(v3p, address(weth), address(B), 2500, 3, 1);
        seedAero(address(A), address(B), false, 1e24, 2e24);
        seedAero(address(A), address(B), true, 1e24, 1e24);
        seedAero(address(B), address(weth), false, 1e24, 1e22);
        seedCL(address(A), address(B), 100, 2, 1);
        seedCL(address(B), address(C), 10, 1, 1);

        for (uint256 i; i < 2; ++i) {
            (address who) = i == 0 ? alice : bob;
            A.mint(who, 1e25);
            tax.mint(who, 1e25);
            vm.startPrank(who);
            A.approve(address(permit2), type(uint256).max);
            tax.approve(address(permit2), type(uint256).max);
            B.approve(address(permit2), type(uint256).max);
            vm.stopPrank();
        }
        vm.deal(alice, 1e24);
    }

    function deployRouter(uint256 maxFeeBps, address[] memory capTokens, uint256[] memory caps, uint256 otherCap)
        internal
        returns (UvRouter)
    {
        UvRouter.V2Venue[] memory v2s = new UvRouter.V2Venue[](1);
        v2s[0] = UvRouter.V2Venue({factory: address(v2), initCodeHash: v2.INIT_CODE_HASH(), feeBps: 25});
        UvRouter.V3Venue[] memory v3s = new UvRouter.V3Venue[](2);
        v3s[0] = UvRouter.V3Venue({deployer: address(v3p), initCodeHash: v3p.INIT_CODE_HASH()});
        v3s[1] = UvRouter.V3Venue({deployer: address(v3u), initCodeHash: v3u.INIT_CODE_HASH()});
        UvRouter.AeroVenue[] memory aeros = new UvRouter.AeroVenue[](1);
        aeros[0] = UvRouter.AeroVenue({factory: address(aero), initCodeHash: aero.INIT_CODE_HASH()});
        UvRouter.V3Venue[] memory cls = new UvRouter.V3Venue[](1);
        cls[0] = UvRouter.V3Venue({deployer: address(cl), initCodeHash: cl.INIT_CODE_HASH()});
        return new UvRouter(
            address(permit2), address(weth), maxFeeBps, feeTo, v2s, v3s, capTokens, caps, otherCap, aeros, cls
        );
    }

    function seedV2(address a, address b, uint256 amtA, uint256 amtB) internal returns (address pair) {
        pair = v2.createPair(a, b);
        mintTo(a, pair, amtA);
        mintTo(b, pair, amtB);
        MiniV2Pair(pair).sync();
    }

    function seedV3(MiniV3Deployer d, address a, address b, uint24 fee, uint256 num, uint256 den)
        internal
        returns (address pool)
    {
        pool = d.deploy(a, b, fee, num, den);
        mintTo(a, pool, 1e26);
        mintTo(b, pool, 1e26);
    }

    function seedAero(address a, address b, bool stable, uint256 amtA, uint256 amtB) internal returns (address pool) {
        pool = aero.createPool(a, b, stable);
        mintTo(a, pool, amtA);
        mintTo(b, pool, amtB);
        MiniAeroPool(pool).sync();
    }

    /// Price: `num/den` of token1 per token0.
    function seedCL(address a, address b, int24 ts, uint256 num, uint256 den) internal returns (address pool) {
        pool = cl.createPool(a, b, ts, num, den);
        mintTo(a, pool, 1e26);
        mintTo(b, pool, 1e26);
    }

    function mintTo(address token, address to, uint256 amount) internal {
        if (token == address(weth)) {
            vm.deal(address(this), amount);
            weth.deposit{value: amount}();
            weth.transfer(to, amount);
        } else {
            MockERC20(token).mint(to, amount);
        }
    }

    /// Signs and executes `p` for `key`'s owner, selling `amount` of `tokenIn`.
    function swapAs(uint256 key, address tokenIn, uint256 amount, uint256 nonce, UvRouter.SwapParams memory p)
        internal
        returns (uint256)
    {
        ISignatureTransfer.PermitTransferFrom memory permit = permitFor(tokenIn, amount, nonce);
        bytes memory sig = sign(key, router, permit, p);
        return router.swapWithPermit2(permit, vm.addr(key), p, sig);
    }

    function v2Hop(address tokenOut) internal pure returns (UvRouter.Hop memory) {
        return hop(0, 0, 0, tokenOut);
    }

    function v3Hop(uint8 venue, uint24 fee, address tokenOut) internal pure returns (UvRouter.Hop memory) {
        return hop(1, venue, fee, tokenOut);
    }

    function aeroHop(bool stable, address tokenOut) internal pure returns (UvRouter.Hop memory) {
        return hop(stable ? 3 : 2, 0, 0, tokenOut);
    }

    function clHop(uint24 tickSpacing, address tokenOut) internal pure returns (UvRouter.Hop memory) {
        return hop(4, 0, tickSpacing, tokenOut);
    }

    /// Constant-product out at 25 bps (the mini pair's and Pancake V2's fee).
    function v2Out(uint256 amountIn, uint256 rIn, uint256 rOut) internal pure returns (uint256) {
        uint256 x = amountIn * 9975;
        return x * rOut / (rIn * 10_000 + x);
    }

    function reserves(address a, address b) internal view returns (uint256 rA, uint256 rB) {
        MiniV2Pair pair = MiniV2Pair(v2.getPair(a, b));
        (uint112 r0, uint112 r1,) = pair.getReserves();
        (rA, rB) = a < b ? (uint256(r0), uint256(r1)) : (uint256(r1), uint256(r0));
    }

    function assertRouterEmpty() internal view {
        assertEq(A.balanceOf(address(router)), 0, "A left");
        assertEq(B.balanceOf(address(router)), 0, "B left");
        assertEq(C.balanceOf(address(router)), 0, "C left");
        assertEq(weth.balanceOf(address(router)), 0, "WETH left");
        assertEq(tax.balanceOf(address(router)), 0, "TAX left");
        assertEq(address(router).balance, 0, "BNB left");
    }

    receive() external payable {}
}
