// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {ISignatureTransfer} from "permit2/src/interfaces/ISignatureTransfer.sol";
import {UvRouter15} from "../../../src/v15/UvRouter15.sol";
import {UvExecutor15} from "../../../src/v15/UvExecutor15.sol";
import {
    MockERC20,
    MockWETH,
    TaxToken,
    MiniV2Factory,
    MiniV2Pair,
    MiniAeroFactory,
    MiniAeroPool
} from "../../utils/Mocks.sol";
import {
    MiniPoolManager,
    MiniInfVault,
    MiniInfCLManager,
    MiniInfBinManager,
    InfPoolKey
} from "../../utils/MiniSingleton.sol";
import {CbPool, MetricLikePool} from "./Mocks15.sol";
import {Route15} from "./Route15.sol";

/// A local world for 1.5: real Permit2, mock tokens, one pool of every shape.
abstract contract Local15 is Test {
    bytes32 internal constant TOKEN_PERMISSIONS_TYPEHASH = keccak256("TokenPermissions(address token,uint256 amount)");
    bytes4 internal constant UNI_CB = bytes4(keccak256("uniswapV3SwapCallback(int256,int256,bytes)"));
    bytes4 internal constant ALG_CB = bytes4(keccak256("algebraSwapCallback(int256,int256,bytes)"));
    bytes4 internal constant SOLV3_CB = bytes4(keccak256("solidlyV3SwapCallback(int256,int256,bytes)"));
    bytes4 internal constant PCS_CB = bytes4(keccak256("pancakeV3SwapCallback(int256,int256,bytes)"));
    uint256 internal constant FEE = 500;
    uint256 internal constant V2_FEE_PPM = 2_500;

    address permit2;
    MockWETH weth;
    MockERC20 usd;
    MockERC20 tokA;
    MockERC20 tokB;
    TaxToken tax;
    UvRouter15 router;
    UvExecutor15 exec;

    MiniV2Factory v2f;
    MiniAeroFactory aerof;
    address pairWethUsd;
    address pairAUsd;
    address pairTaxWeth;
    address aeroWethUsd;
    CbPool v3WethUsd;
    CbPool algWethUsd;
    CbPool solv3AWeth;
    CbPool pcsBUsd;
    MetricLikePool metricWethUsd;
    MiniPoolManager pm;
    MiniInfVault vault;
    MiniInfCLManager infCl;
    MiniInfBinManager infBin;

    address owner = makeAddr("owner");
    address feeTo = makeAddr("feeTo");
    uint256 userKey = 0xA11CE;
    address user;
    address constant ERC1820 = 0x1820a4B7618BdE71Dce8cdc73aAB6C95905faD24;

    function _minFee() internal pure virtual returns (uint256) {
        return FEE;
    }

    function setUpWorld() internal {
        user = vm.addr(userKey);
        permit2 = deployCode("Permit2.sol:Permit2");
        weth = new MockWETH();
        usd = new MockERC20("USD", 6);
        tokA = new MockERC20("A", 18);
        tokB = new MockERC20("B", 18);
        tax = new TaxToken(300);
        vm.etch(ERC1820, hex"00");

        router = new UvRouter15(permit2, address(weth), feeTo, owner, _minFee());
        exec = new UvExecutor15(address(router), address(weth), permit2);

        // Prices: 1 WETH = 3000 USD, 1 A = 2 USD, 1 B = 0.5 USD, 1 TAX = 0.01 WETH.
        v2f = new MiniV2Factory();
        pairWethUsd = _pair(address(weth), 1_000e18, address(usd), 3_000_000e6);
        pairAUsd = _pair(address(tokA), 1_000_000e18, address(usd), 2_000_000e6);
        pairTaxWeth = _pair(address(tax), 1_000_000e18, address(weth), 10_000e18);

        aerof = new MiniAeroFactory();
        aeroWethUsd = aerof.createPool(address(weth), address(usd), false);
        _fund(aeroWethUsd, address(weth), 500e18, address(usd), 1_500_000e6);
        MiniAeroPool(aeroWethUsd).sync();

        v3WethUsd = _cb(address(weth), address(usd), UNI_CB, 3000e6, 1e18);
        algWethUsd = _cb(address(weth), address(usd), ALG_CB, 2990e6, 1e18);
        solv3AWeth = _cb(address(tokA), address(weth), SOLV3_CB, 1, 1500);
        pcsBUsd = _cb(address(tokB), address(usd), PCS_CB, 5e5, 1e18);
        metricWethUsd = _metric();

        pm = new MiniPoolManager();
        (address c0, address c1) =
            address(weth) < address(usd) ? (address(weth), address(usd)) : (address(usd), address(weth));
        pm.init(MiniPoolManager.PoolKey(c0, c1, 500, 10, address(0)), _num(c0, 3000e6, 1e18), _den(c0, 3000e6, 1e18), 0);
        // Native ETH / USD.
        pm.init(MiniPoolManager.PoolKey(address(0), address(usd), 500, 10, address(0)), 3000e6, 1e18, 0);
        deal(address(usd), address(pm), 100_000_000e6);
        deal(address(weth), address(pm), 100_000e18);
        vm.deal(address(pm), 100_000 ether);

        vault = new MiniInfVault();
        infCl = new MiniInfCLManager(vault);
        infBin = new MiniInfBinManager(vault);
        vault.register(address(infCl));
        vault.register(address(infBin));
        vault.init(infCl.idOf(_infKey(address(infCl))), _num(c0, 3000e6, 1e18), _den(c0, 3000e6, 1e18), 0);
        vault.init(infBin.idOf(_infKey(address(infBin))), _num(c0, 3000e6, 1e18), _den(c0, 3000e6, 1e18), 0);
        deal(address(usd), address(vault), 100_000_000e6);
        deal(address(weth), address(vault), 100_000e18);

        vm.deal(user, 1_000 ether);
        deal(address(usd), user, 100_000_000e6);
        deal(address(tokA), user, 100_000_000e18);
        deal(address(tokB), user, 100_000_000e18);
        tax.mint(user, 1_000_000e18);
        vm.startPrank(user);
        weth.deposit{value: 500 ether}();
        usd.approve(address(router), type(uint256).max);
        tokA.approve(address(router), type(uint256).max);
        tokB.approve(address(router), type(uint256).max);
        weth.approve(address(router), type(uint256).max);
        tax.approve(address(router), type(uint256).max);
        usd.approve(permit2, type(uint256).max);
        weth.approve(permit2, type(uint256).max);
        vm.stopPrank();
    }

    function _infKey(address manager) internal view returns (InfPoolKey memory) {
        (address c0, address c1) =
            address(weth) < address(usd) ? (address(weth), address(usd)) : (address(usd), address(weth));
        return InfPoolKey(c0, c1, address(0), manager, 500, bytes32(uint256(10) << 16));
    }

    /// token1 per token0 for a price of `usdPerWeth` (num / den), whatever the address order.
    function _num(address c0, uint256 a, uint256 b) internal view returns (uint256) {
        return c0 == address(weth) ? a : b;
    }

    function _den(address c0, uint256 a, uint256 b) internal view returns (uint256) {
        return c0 == address(weth) ? b : a;
    }

    function _pair(address a, uint256 ra, address b, uint256 rb) internal returns (address p) {
        p = v2f.createPair(a, b);
        _fund(p, a, ra, b, rb);
        MiniV2Pair(p).sync();
    }

    function _fund(address p, address a, uint256 ra, address b, uint256 rb) internal {
        if (a == address(tax)) tax.mint(p, ra);
        else deal(a, p, ra);
        deal(b, p, rb);
    }

    /// A V3-shaped pool at a price of `usdPer` b per `per` a, funded with both tokens.
    function _cb(address a, address b, bytes4 cb, uint256 bPer, uint256 aUnit) internal returns (CbPool p) {
        (address t0,) = a < b ? (a, b) : (b, a);
        (uint256 n, uint256 d) = t0 == a ? (bPer, aUnit) : (aUnit, bPer);
        p = new CbPool(a, b, cb, n, d);
        deal(a, address(p), 1e30);
        deal(b, address(p), 1e30);
    }

    function _metric() internal returns (MetricLikePool p) {
        (address t0,) = address(weth) < address(usd) ? (address(weth), address(usd)) : (address(usd), address(weth));
        (uint256 n, uint256 d) =
            t0 == address(weth) ? (uint256(3010e6), uint256(1e18)) : (uint256(1e18), uint256(3010e6));
        p = new MetricLikePool(address(weth), address(usd), n, d);
        deal(address(weth), address(p), 1e30);
        deal(address(usd), address(p), 1e30);
    }

    function params(address tokenOut, uint256 minOut, UvExecutor15.Step[] memory s)
        internal
        view
        returns (UvRouter15.SwapParams memory)
    {
        return UvRouter15.SwapParams(tokenOut, minOut, user, false, FEE, address(exec), abi.encode(s), bytes32(0));
    }

    function swapAs(address who, address tin, uint256 amount, UvRouter15.SwapParams memory p)
        internal
        returns (uint256)
    {
        vm.prank(who);
        return router.swapWithAllowance(tin, amount, p, block.timestamp);
    }

    function digest(ISignatureTransfer.PermitTransferFrom memory permit, bytes32 witness)
        internal
        view
        returns (bytes32)
    {
        bytes32 typehash = keccak256(
            abi.encodePacked(
                "PermitWitnessTransferFrom(TokenPermissions permitted,address spender,uint256 nonce,uint256 deadline,",
                router.WITNESS_TYPE_STRING()
            )
        );
        bytes32 tp = keccak256(abi.encode(TOKEN_PERMISSIONS_TYPEHASH, permit.permitted.token, permit.permitted.amount));
        bytes32 sh = keccak256(abi.encode(typehash, tp, address(router), permit.nonce, permit.deadline, witness));
        return keccak256(abi.encodePacked("\x19\x01", ISignatureTransfer(permit2).DOMAIN_SEPARATOR(), sh));
    }

    function sign(uint256 key, ISignatureTransfer.PermitTransferFrom memory permit, UvRouter15.SwapParams memory p)
        internal
        view
        returns (bytes memory)
    {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(key, digest(permit, router.witnessHash(p)));
        return abi.encodePacked(r, s, v);
    }

    function permitFor(address token, uint256 amount, uint256 nonce)
        internal
        view
        returns (ISignatureTransfer.PermitTransferFrom memory)
    {
        return ISignatureTransfer.PermitTransferFrom({
            permitted: ISignatureTransfer.TokenPermissions({token: token, amount: amount}),
            nonce: nonce,
            deadline: block.timestamp + 600
        });
    }

    /// Fee of `out`, rounded up.
    function feeOf(uint256 out) internal pure returns (uint256) {
        return (out * FEE + 999_999) / 1_000_000;
    }

    function v2Out(address pair, address tin, uint256 amountIn) internal view returns (uint256) {
        (uint256 r0, uint256 r1,) = MiniV2Pair(pair).getReserves();
        (uint256 rIn, uint256 rOut) = MiniV2Pair(pair).token0() == tin ? (r0, r1) : (r1, r0);
        uint256 x = amountIn * (1e6 - V2_FEE_PPM);
        return x * rOut / (rIn * 1e6 + x);
    }

    function assertClean() internal view {
        address[7] memory t =
            [address(weth), address(usd), address(tokA), address(tokB), address(tax), permit2, address(0)];
        for (uint256 i; i < 5; ++i) {
            assertEq(MockERC20(t[i]).balanceOf(address(exec)), 0, "executor holds a token");
            assertEq(MockERC20(t[i]).balanceOf(address(router)), 0, "router holds a token");
        }
        assertEq(address(exec).balance, 0, "executor holds native");
        assertEq(address(router).balance, 0, "router holds native");
    }
}
