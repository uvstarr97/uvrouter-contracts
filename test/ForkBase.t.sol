// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {console} from "forge-std/Test.sol";
import {UvRouter} from "../src/UvRouter.sol";
import {UvPriceFloorEnforcer} from "../src/UvPriceFloorEnforcer.sol";
import {UvSpendCapEnforcer} from "../src/UvSpendCapEnforcer.sol";
import {BaseConfig} from "../script/BaseConfig.sol";
import {CheckDeployed} from "../script/CheckDeployed.s.sol";
import {PermitSigner} from "./utils/Base.sol";

interface IERC20B {
    function balanceOf(address) external view returns (uint256);
    function approve(address, uint256) external returns (bool);
}

interface IFactoryB {
    function getPair(address, address) external view returns (address);
    function getPool(address, address, uint24) external view returns (address);
    function getPool(address, address, bool) external view returns (address);
    function getPool(address, address, int24) external view returns (address);
}

interface IAeroPoolB {
    function getAmountOut(uint256, address) external view returns (uint256);
}

interface IV2RouterB {
    function getAmountsOut(uint256, address[] calldata) external view returns (uint256[] memory);
}

/// MetaMask Delegation Framework v1.3.0 (same addresses as on BSC; checked on Base 2026-11-27).
struct Caveat {
    address enforcer;
    bytes terms;
    bytes args;
}

struct Delegation {
    address delegate;
    address delegator;
    bytes32 authority;
    Caveat[] caveats;
    uint256 salt;
    bytes signature;
}

/// DF v1.3.0 LogicalOrWrapperEnforcer terms and args.
struct CaveatGroup {
    Caveat[] caveats;
}

struct SelectedGroup {
    uint256 groupIndex;
    bytes[] caveatArgs;
}

interface IDelegationManager {
    function getDomainHash() external view returns (bytes32);
    function getDelegationHash(Delegation calldata) external pure returns (bytes32);
    function redeemDelegations(bytes[] calldata, bytes32[] calldata, bytes[] calldata) external;
}

/// Real swaps on a Base fork, one per venue, and delegated swaps through the
/// real DelegationManager with UvPriceFloorEnforcer. Skipped without BASE_RPC:
///   BASE_RPC=https://base-rpc.publicnode.com forge test --match-contract ForkBase -vv
/// Pinned to one block so foundry's RPC cache (~/.foundry/cache/rpc/base) serves reruns.
contract ForkBaseTest is PermitSigner {
    uint256 constant BLOCK = 63_035_176;
    address constant WETH = BaseConfig.WETH;
    address constant USDC = BaseConfig.USDC;
    address constant USDBC = BaseConfig.USDBC;

    address constant UNI_V2_ROUTER = 0x4752ba5DBc23f44D87826276BF6Fd6b1C372aD24;
    address constant SUSHI_V2_ROUTER = 0x6BDED42c6DA8FBf0d2bA55B2fa120C5e0c8D7891;
    address constant PANCAKE_V3_FACTORY = 0x0BFbCF9fa4f9C56B0F40a671Ad40E0805A091865;

    address constant DM = 0xdb9B1e94B5b69Df7e401DDbedE43491141047dB3;
    address constant STATELESS_DELEGATOR = 0x63c0c19a282a1B52b07dD5a65b58948A07DAE32B;
    address constant ALLOWED_TARGETS = 0x7F20f61b1f09b08D970938F6fa563634d65c4EeB;
    address constant ALLOWED_METHODS = 0x2c21fD0Cb9DC8445CB3fb0DC5E7Bb0Aca01842B5;
    address constant ALLOWED_CALLDATA = 0xc2b0d624c1c4319760C96503BA27C347F3260f55;
    address constant LOGICAL_OR = 0xE1302607a3251AF54c3a6e69318d6aa07F5eB46c;
    bytes32 constant ROOT_AUTHORITY = bytes32(type(uint256).max);

    UvRouter router;
    UvPriceFloorEnforcer enforcer;
    address feeTo = makeAddr("feeTo");
    uint256 userKey = uint256(keccak256("uvrouter base fork test user"));
    address user = vm.addr(userKey);
    address agent = makeAddr("agent");
    address attacker = makeAddr("attacker");

    function setUp() public {
        string memory rpc = vm.envOr("BASE_RPC", string(""));
        if (bytes(rpc).length == 0) {
            vm.skip(true);
            return;
        }
        vm.createSelectFork(rpc, BLOCK);
        router = BaseConfig.deploy(feeTo);
        BaseConfig.check(router, feeTo);
        enforcer = BaseConfig.deployEnforcer();
        BaseConfig.checkEnforcer(enforcer);
        deal(WETH, user, 10 ether);
        deal(USDC, user, 10_000e6);
        vm.startPrank(user);
        IERC20B(WETH).approve(address(router), type(uint256).max);
        IERC20B(USDC).approve(address(router), type(uint256).max);
        vm.stopPrank();
    }

    function _net(uint256 gross) internal pure returns (uint256) {
        return gross - gross * FEE_BPS / 10_000;
    }

    function _swap(address tokenIn, uint256 amount, UvRouter.Hop memory h, uint256 minOut, string memory name)
        internal
        returns (uint256 got)
    {
        UvRouter.SwapParams memory p = params1(h, minOut, user);
        uint256 before = IERC20B(h.tokenOut).balanceOf(user);
        vm.prank(user);
        uint256 g = gasleft();
        got = router.swapWithAllowance(tokenIn, amount, p, block.timestamp);
        console.log(string.concat("gas ", name, " (swapWithAllowance):"), g - gasleft());
        assertEq(IERC20B(h.tokenOut).balanceOf(user) - before, got);
        assertEq(IERC20B(tokenIn).balanceOf(address(router)), 0);
        assertEq(IERC20B(h.tokenOut).balanceOf(address(router)), 0);
    }

    /// USDC per WETH at Chainlink's ETH/USD (USDC taken at $1), less `bps`.
    function _oracleUsdc(uint256 weth, uint256 bps) internal view returns (uint256) {
        (, int256 eth,,,) = IAgg(BaseConfig.ETH_USD).latestRoundData();
        // forge-lint: disable-next-line(unsafe-typecast)
        return weth * uint256(eth) / 1e20 * (10_000 - bps) / 10_000;
    }

    // ------------------------------------------------------------------
    // One real swap per venue
    // ------------------------------------------------------------------

    function test_fork_uniswapV2() public {
        address[] memory path = new address[](2);
        (path[0], path[1]) = (WETH, USDC);
        uint256 expected = IV2RouterB(UNI_V2_ROUTER).getAmountsOut(1 ether, path)[1];
        UvRouter.Hop memory h = hop(0, 0, 0, USDC);
        assertEq(router.poolFor(WETH, h), IFactoryB(0x8909Dc15e40173Ff4699343b6eB8132c65e18eC6).getPair(WETH, USDC));
        assertEq(_swap(WETH, 1 ether, h, _net(expected), "uniswap v2 WETH->USDC"), _net(expected));
    }

    function test_fork_sushiV2() public {
        address[] memory path = new address[](2);
        (path[0], path[1]) = (WETH, USDC);
        uint256 expected = IV2RouterB(SUSHI_V2_ROUTER).getAmountsOut(0.01 ether, path)[1];
        UvRouter.Hop memory h = hop(0, 1, 0, USDC);
        assertEq(router.poolFor(WETH, h), IFactoryB(0x71524B4f93c58fcbF659783284E38825f0622859).getPair(WETH, USDC));
        assertEq(_swap(WETH, 0.01 ether, h, _net(expected), "sushi v2 WETH->USDC"), _net(expected));
    }

    function test_fork_pancakeV3() public {
        UvRouter.Hop memory h = hop(1, 0, 100, USDC);
        assertEq(router.poolFor(WETH, h), IFactoryB(PANCAKE_V3_FACTORY).getPool(WETH, USDC, uint24(100)));
        assertGe(_swap(WETH, 1 ether, h, 1, "pancake v3 WETH->USDC 0.01%"), _oracleUsdc(1 ether, 100));
    }

    function test_fork_uniswapV3() public {
        UvRouter.Hop memory h = hop(1, 1, 500, USDC);
        assertEq(router.poolFor(WETH, h), IFactoryB(0x33128a8fC17869897dcE68Ed026d694621f6FDfD).getPool(WETH, USDC, uint24(500)));
        assertGe(_swap(WETH, 1 ether, h, 1, "uniswap v3 WETH->USDC 0.05%"), _oracleUsdc(1 ether, 100));
    }

    function test_fork_aerodromeVolatile() public {
        UvRouter.Hop memory h = hop(2, 0, 0, USDC);
        address pool = router.poolFor(WETH, h);
        assertEq(pool, IFactoryB(0x420DD381b31aEf6683db6B902084cB0FFECe40Da).getPool(WETH, USDC, false));
        uint256 expected = IAeroPoolB(pool).getAmountOut(1 ether, WETH);
        assertEq(_swap(WETH, 1 ether, h, _net(expected), "aerodrome volatile WETH->USDC"), _net(expected));
        assertGe(expected, _oracleUsdc(1 ether, 100));
    }

    /// The stable (x3y+xy3) curve, USDC -> USDbC.
    function test_fork_aerodromeStable() public {
        UvRouter.Hop memory h = hop(3, 0, 0, USDBC);
        address pool = router.poolFor(USDC, h);
        assertEq(pool, IFactoryB(0x420DD381b31aEf6683db6B902084cB0FFECe40Da).getPool(USDC, USDBC, true));
        uint256 expected = IAeroPoolB(pool).getAmountOut(1_000e6, USDC);
        assertEq(_swap(USDC, 1_000e6, h, _net(expected), "aerodrome stable USDC->USDbC"), _net(expected));
        assertGe(expected, 950e6); // USDbC trades about 1.3% under USDC in this pool at BLOCK
    }

    function test_fork_slipstream0() public {
        _clSwap(0, 100, 1 ether, "slipstream 0x5e7B ts100 WETH->USDC", 100);
    }

    function test_fork_slipstream1() public {
        _clSwap(1, 50, 1 ether, "slipstream 0xf8f2 ts50 WETH->USDC", 100);
    }

    function test_fork_slipstream2() public {
        _clSwap(2, 50, 0.01 ether, "slipstream 0xade6 ts50 WETH->USDC", 300);
    }

    function _clSwap(uint8 venue, uint24 ts, uint256 amount, string memory name, uint256 bps) internal {
        UvRouter.Hop memory h = hop(4, venue, ts, USDC);
        // forge-lint: disable-next-line(unsafe-typecast)
        address want = IFactoryB(router.clVenue(venue).deployer).getPool(WETH, USDC, int24(ts));
        assertEq(router.poolFor(WETH, h), want);
        assertGe(_swap(WETH, amount, h, 1, name), _oracleUsdc(amount, bps));
    }

    /// The Slipstream pool pays straight into the next (Aerodrome stable) pool.
    function test_fork_slipstreamThenAeroStable() public {
        UvRouter.SwapParams memory p = params2(hop(4, 0, 100, USDC), hop(3, 0, 0, USDBC), 1, user);
        vm.prank(user);
        uint256 g = gasleft();
        uint256 got = router.swapWithAllowance(WETH, 1 ether, p, block.timestamp);
        console.log("gas slipstream + aerodrome stable WETH->USDC->USDbC:", g - gasleft());
        assertGe(got, _oracleUsdc(1 ether, 500));
    }

    function test_fork_capRefusesLargeSwap() public {
        UvRouter.SwapParams memory p = params1(hop(1, 1, 500, USDC), 1, user);
        vm.deal(user, 7 ether);
        vm.prank(user);
        vm.expectRevert(abi.encodeWithSelector(UvRouter.OverCap.selector, 7 ether, 6 ether));
        router.swapNative{value: 7 ether}(p, block.timestamp);
    }

    // ------------------------------------------------------------------
    // Delegated swaps through the real DelegationManager
    // ------------------------------------------------------------------

    function _terms(uint16 tol) internal view returns (bytes memory) {
        address[] memory r = new address[](1);
        r[0] = user;
        return abi.encode(
            UvPriceFloorEnforcer.Terms({
                router: address(router), toleranceBps: tol, tokens: BaseConfig.floorTokens(), recipients: r
            })
        );
    }

    /// The user's account becomes an EIP7702StatelessDeleGator and signs a root
    /// delegation to the agent: router only, swapWithAllowance only, and (optionally) the price floor.
    function _delegation(bool withFloor) internal returns (Delegation memory) {
        Caveat[] memory c = new Caveat[](withFloor ? 3 : 2);
        c[0] = Caveat(ALLOWED_TARGETS, abi.encodePacked(address(router)), "");
        c[1] = Caveat(ALLOWED_METHODS, abi.encodePacked(UvRouter.swapWithAllowance.selector), "");
        if (withFloor) c[2] = Caveat(address(enforcer), _terms(100), "");
        return _sign(c);
    }

    function _sign(Caveat[] memory c) internal returns (Delegation memory d) {
        vm.signAndAttachDelegation(STATELESS_DELEGATOR, userKey);
        vm.prank(user);
        IERC20B(WETH).approve(address(router), type(uint256).max);
        assertEq(user.code, abi.encodePacked(hex"ef0100", STATELESS_DELEGATOR));

        d.delegate = agent;
        d.delegator = user;
        d.authority = ROOT_AUTHORITY;
        d.caveats = c;
        bytes32 digest = keccak256(
            abi.encodePacked("\x19\x01", IDelegationManager(DM).getDomainHash(), IDelegationManager(DM).getDelegationHash(d))
        );
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(userKey, digest);
        d.signature = abi.encodePacked(r, s, v);
    }

    function _redeem(Delegation memory d, UvRouter.SwapParams memory p, uint256 amount) internal {
        _redeemRaw(d, abi.encodeCall(UvRouter.swapWithAllowance, (WETH, amount, p, block.timestamp)));
    }

    function _redeemRaw(Delegation memory d, bytes memory callData) internal {
        Delegation[] memory chain = new Delegation[](1);
        chain[0] = d;
        bytes[] memory ctx = new bytes[](1);
        ctx[0] = abi.encode(chain);
        bytes32[] memory modes = new bytes32[](1);
        bytes[] memory execs = new bytes[](1);
        execs[0] = abi.encodePacked(address(router), uint256(0), callData);
        vm.prank(agent);
        IDelegationManager(DM).redeemDelegations(ctx, modes, execs);
    }

    /// An honest agent: minOut at the enforcer's floor, the deepest pool. It passes.
    function test_fork_delegatedSwap_atTheFloor_passes() public {
        Delegation memory d = _delegation(true);
        uint256 f = enforcer.floor(_terms(100), WETH, USDC, 1 ether);
        UvRouter.SwapParams memory p = params1(hop(1, 1, 500, USDC), f, user);
        uint256 before = IERC20B(USDC).balanceOf(user);
        uint256 g = gasleft();
        _redeem(d, p, 1 ether);
        console.log("gas redeemDelegations with price floor, uniswap v3:", g - gasleft());
        uint256 got = IERC20B(USDC).balanceOf(user) - before;
        assertGe(got, f);
        console.log("floor (USDC):", f, "received:", got);
    }

    /// A stolen delegate key routes 3 WETH through the thin SushiSwap pair with minOut = 1.
    function test_fork_delegatedSwap_thinPool_reverts() public {
        Delegation memory d = _delegation(true);
        UvRouter.SwapParams memory p = params1(hop(0, 1, 0, USDC), 1, user);
        vm.expectRevert(abi.encodeWithSelector(UvPriceFloorEnforcer.BelowFloor.selector, 1, 3 ether));
        _redeem(d, p, 3 ether);
    }

    /// The same attack without the enforcer goes through.
    function test_fork_delegatedSwap_thinPool_withoutFloor_loses() public {
        Delegation memory d = _delegation(false);
        UvRouter.SwapParams memory p = params1(hop(0, 1, 0, USDC), 1, user);
        uint256 before = IERC20B(USDC).balanceOf(user);
        _redeem(d, p, 3 ether);
        uint256 got = IERC20B(USDC).balanceOf(user) - before;
        assertLt(got, _oracleUsdc(3 ether, 5000), "lost over half");
        console.log("without the floor, 3 WETH sold for USDC:", got);
    }

    /// F-11: CheckDeployed compares runtime code with the build, immutables masked.
    function test_F11_checkDeployed_comparesRuntimeCode() public {
        UvRouter real = BaseConfig.deploy(BaseConfig.FEE_RECIPIENT);
        CheckDeployed c = new CheckDeployed();
        vm.setEnv("ROUTER", vm.toString(address(real)));
        vm.setEnv("ENFORCER", vm.toString(address(enforcer)));
        UvSpendCapEnforcer spendCap = BaseConfig.deploySpendCap();
        vm.setEnv("SPEND_CAP", vm.toString(address(spendCap)));
        c.run();
        assertTrue(c.codeMatches(address(real), "UvRouter.sol/UvRouter.json"));
        assertFalse(c.codeMatches(address(enforcer), "UvRouter.sol/UvRouter.json"));
        // A look-alike spend cap: one byte of code changed.
        bytes memory capCode = address(spendCap).code;
        capCode[0] = capCode[0] ^ 0x01;
        vm.etch(address(spendCap), capCode);
        vm.expectRevert("spend cap code differs from the build");
        c.run();
        vm.setEnv("SPEND_CAP", vm.toString(address(0)));
        // A look-alike: same getters, one byte of code changed.
        bytes memory code = address(real).code;
        code[code.length - 1] = code[code.length - 1] ^ 0x01;
        vm.etch(address(real), code);
        vm.expectRevert("router code differs from the build");
        c.run();
    }

    // ------------------------------------------------------------------
    // Review round 4 regressions (fork)
    // ------------------------------------------------------------------

    /// F-1: targets + methods + floor only. A fair minOut paid to the attacker is now refused.
    function test_F1_floorAlone_attackerRecipient_reverts() public {
        Delegation memory d = _delegation(true);
        uint256 f = enforcer.floor(_terms(100), WETH, USDC, 3 ether);
        UvRouter.SwapParams memory p = params1(hop(1, 1, 500, USDC), f, attacker);
        vm.expectRevert(abi.encodeWithSelector(UvPriceFloorEnforcer.BadRecipient.selector, attacker));
        _redeem(d, p, 3 ether);
        assertEq(IERC20B(WETH).balanceOf(user), 10 ether);
    }

    /// swapWithAllowance calldata whose SwapParams offset points past a decoy struct.
    function _relocated(UvRouter.SwapParams memory decoy, UvRouter.SwapParams memory real)
        internal
        view
        returns (bytes memory)
    {
        bytes memory cd = abi.encodeCall(UvRouter.swapWithAllowance, (WETH, 3 ether, decoy, block.timestamp));
        bytes memory cr = abi.encodeCall(UvRouter.swapWithAllowance, (WETH, 3 ether, real, block.timestamp));
        bytes memory decoyTail = _slice(cd, 132, cd.length);
        return bytes.concat(
            _slice(cd, 0, 68),
            bytes32(uint256(0x80 + decoyTail.length)),
            _slice(cd, 100, 132),
            decoyTail,
            _slice(cr, 132, cr.length)
        );
    }

    function _slice(bytes memory b, uint256 from, uint256 to) internal pure returns (bytes memory r) {
        r = new bytes(to - from);
        for (uint256 i; i < r.length; ++i) {
            r[i] = b[from + i];
        }
    }

    function _recipientPinned(bool pinOffset) internal returns (Delegation memory) {
        Caveat[] memory c = new Caveat[](pinOffset ? 5 : 4);
        c[0] = Caveat(ALLOWED_TARGETS, abi.encodePacked(address(router)), "");
        c[1] = Caveat(ALLOWED_METHODS, abi.encodePacked(UvRouter.swapWithAllowance.selector), "");
        c[2] = Caveat(address(enforcer), _terms(100), "");
        c[3] = Caveat(ALLOWED_CALLDATA, abi.encodePacked(uint256(196), abi.encode(user)), "");
        if (pinOffset) c[4] = Caveat(ALLOWED_CALLDATA, abi.encodePacked(uint256(68), abi.encode(uint256(0x80))), "");
        return _sign(c);
    }

    /// F-2: a recipient pin at byte 196 alone is dodged by a relocated struct;
    /// the enforcer reads the real recipient and refuses.
    function test_F2_relocatedStruct_reverts() public {
        Delegation memory d = _recipientPinned(false);
        uint256 f = enforcer.floor(_terms(100), WETH, USDC, 3 ether);
        bytes memory cd = _relocated(params1(hop(1, 1, 500, USDC), f, user), params1(hop(1, 1, 500, USDC), f, attacker));
        assertEq(_slice(cd, 196, 228), abi.encode(user), "the pinned bytes say user");
        vm.expectRevert(abi.encodeWithSelector(UvPriceFloorEnforcer.BadRecipient.selector, attacker));
        _redeemRaw(d, cd);
    }

    /// F-2 with the offset word pinned too (R2): refused, and the canonical honest swap passes.
    function test_F2_offsetPinned_blocks_honestPasses() public {
        Delegation memory d = _recipientPinned(true);
        uint256 f = enforcer.floor(_terms(100), WETH, USDC, 3 ether);
        bytes memory cd = _relocated(params1(hop(1, 1, 500, USDC), f, user), params1(hop(1, 1, 500, USDC), f, attacker));
        vm.expectRevert();
        _redeemRaw(d, cd);
        uint256 before = IERC20B(USDC).balanceOf(user);
        _redeem(d, params1(hop(1, 1, 500, USDC), f, user), 3 ether);
        assertGe(IERC20B(USDC).balanceOf(user) - before, f);
    }

    function _orGroups(bool floorInGroup0) internal view returns (bytes memory) {
        Caveat[] memory g0 = new Caveat[](1);
        g0[0] = floorInGroup0
            ? Caveat(address(enforcer), _terms(100), "")
            : Caveat(ALLOWED_CALLDATA, abi.encodePacked(uint256(4), abi.encode(WETH)), "");
        Caveat[] memory g1 = new Caveat[](1);
        g1[0] = Caveat(ALLOWED_CALLDATA, abi.encodePacked(uint256(196), abi.encode(user)), "");
        CaveatGroup[] memory groups = new CaveatGroup[](2);
        groups[0] = CaveatGroup(g0);
        groups[1] = CaveatGroup(g1);
        return abi.encode(groups);
    }

    /// F-3 (composition rule R3): a floor inside a LogicalOr group is skipped by
    /// picking the other group, whose selection is in the unsigned args.
    function test_F3_floorInsideLogicalOr_isSkippable() public {
        Caveat[] memory c = new Caveat[](3);
        c[0] = Caveat(ALLOWED_TARGETS, abi.encodePacked(address(router)), "");
        c[1] = Caveat(ALLOWED_METHODS, abi.encodePacked(UvRouter.swapWithAllowance.selector), "");
        c[2] = Caveat(LOGICAL_OR, _orGroups(true), "");
        Delegation memory d = _sign(c);
        d.caveats[2].args = abi.encode(SelectedGroup({groupIndex: 1, caveatArgs: new bytes[](1)}));
        uint256 before = IERC20B(USDC).balanceOf(user);
        _redeem(d, params1(hop(0, 1, 0, USDC), 1, user), 3 ether);
        assertLt(IERC20B(USDC).balanceOf(user) - before, enforcer.floor(_terms(100), WETH, USDC, 3 ether) / 2);
    }

    /// R3 followed: the floor top-level next to the same LogicalOr. Every group choice is floored.
    function test_F3_topLevelFloor_holds() public {
        Caveat[] memory c = new Caveat[](4);
        c[0] = Caveat(ALLOWED_TARGETS, abi.encodePacked(address(router)), "");
        c[1] = Caveat(ALLOWED_METHODS, abi.encodePacked(UvRouter.swapWithAllowance.selector), "");
        c[2] = Caveat(LOGICAL_OR, _orGroups(false), "");
        c[3] = Caveat(address(enforcer), _terms(100), "");
        Delegation memory d = _sign(c);
        for (uint256 g; g < 2; ++g) {
            d.caveats[2].args = abi.encode(SelectedGroup({groupIndex: g, caveatArgs: new bytes[](1)}));
            vm.expectRevert(abi.encodeWithSelector(UvPriceFloorEnforcer.BelowFloor.selector, 1, 3 ether));
            _redeem(d, params1(hop(0, 1, 0, USDC), 1, user), 3 ether);
        }
        uint256 f = enforcer.floor(_terms(100), WETH, USDC, 1 ether);
        uint256 before = IERC20B(USDC).balanceOf(user);
        _redeem(d, params1(hop(1, 1, 500, USDC), f, user), 1 ether);
        assertGe(IERC20B(USDC).balanceOf(user) - before, f);
    }
}

interface IAgg {
    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80);
}
