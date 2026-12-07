// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {ISignatureTransfer} from "permit2/src/interfaces/ISignatureTransfer.sol";
import {UvRouter} from "../src/UvRouter.sol";
import {UvPriceFloorEnforcer} from "../src/UvPriceFloorEnforcer.sol";
import {UvSpendCapEnforcer} from "../src/UvSpendCapEnforcer.sol";
import {BaseConfig} from "../script/BaseConfig.sol";
import {PermitSigner} from "./utils/Base.sol";
import {Caveat, Delegation, IDelegationManager, IERC20B} from "./ForkBase.t.sol";

/// The deployed Base contracts, on a Base fork, through the real DelegationManager.
///   BASE_RPC=https://mainnet.base.org forge test --match-contract ForkDeployedBase -vv
contract ForkDeployedBaseTest is PermitSigner {
    uint256 constant BLOCK = 67_100_000;
    UvRouter constant ROUTER = UvRouter(payable(0x0Dc5Cf7AeD22AC4D0D03eC4f28227A1BCC571261));
    UvPriceFloorEnforcer constant FLOOR = UvPriceFloorEnforcer(0x98ac73737236Ccf0ED7fFcc9cc351e784E5D8cE5);
    UvSpendCapEnforcer constant CAP = UvSpendCapEnforcer(0x6C805c7A51e975b7dBE5eAacEb51Bd3192334b6D);

    address constant WETH = BaseConfig.WETH;
    address constant USDC = BaseConfig.USDC;
    address constant DM = 0xdb9B1e94B5b69Df7e401DDbedE43491141047dB3;
    address constant STATELESS_DELEGATOR = 0x63c0c19a282a1B52b07dD5a65b58948A07DAE32B;
    address constant ALLOWED_TARGETS = 0x7F20f61b1f09b08D970938F6fa563634d65c4EeB;
    address constant ALLOWED_METHODS = 0x2c21fD0Cb9DC8445CB3fb0DC5E7Bb0Aca01842B5;
    bytes32 constant ROOT_AUTHORITY = bytes32(type(uint256).max);
    uint256 constant WETH_CAP = 2 ether;

    uint256 userKey = uint256(keccak256("uvrouter deployed base user"));
    address user = vm.addr(userKey);
    uint256 agentKey = uint256(keccak256("uvrouter deployed base agent"));
    address agent = vm.addr(agentKey);
    address attacker = makeAddr("attacker");

    function setUp() public {
        string memory rpc = vm.envOr("BASE_RPC", string(""));
        if (bytes(rpc).length == 0) {
            vm.skip(true);
            return;
        }
        vm.createSelectFork(rpc, BLOCK);
        deal(WETH, user, 10 ether);
        vm.signAndAttachDelegation(STATELESS_DELEGATOR, userKey);
        vm.prank(user);
        IERC20B(WETH).approve(address(ROUTER), type(uint256).max);
    }

    function _terms() internal view returns (bytes memory t) {
        address[] memory r = new address[](1);
        r[0] = user;
        t = abi.encode(
            UvPriceFloorEnforcer.Terms({
                router: address(ROUTER), toleranceBps: 100, tokens: BaseConfig.floorTokens(), recipients: r
            })
        );
    }

    function _capTerms() internal pure returns (bytes memory) {
        UvSpendCapEnforcer.TokenCap[] memory l = new UvSpendCapEnforcer.TokenCap[](1);
        l[0] = UvSpendCapEnforcer.TokenCap(WETH, WETH_CAP);
        return abi.encode(UvSpendCapEnforcer.Terms({router: address(ROUTER), caps: l}));
    }

    function _delegation(uint256 salt) internal view returns (Delegation memory) {
        Caveat[] memory c = new Caveat[](4);
        c[0] = Caveat(ALLOWED_TARGETS, abi.encodePacked(address(ROUTER)), "");
        c[1] = Caveat(ALLOWED_METHODS, abi.encodePacked(UvRouter.swapWithAllowance.selector), "");
        c[2] = Caveat(address(FLOOR), _terms(), "");
        c[3] = Caveat(address(CAP), _capTerms(), "");
        return _signed(c, salt);
    }

    function _signed(Caveat[] memory c, uint256 salt) internal view returns (Delegation memory d) {
        d.delegate = agent;
        d.delegator = user;
        d.authority = ROOT_AUTHORITY;
        d.caveats = c;
        d.salt = salt;
        bytes32 digest = keccak256(
            abi.encodePacked(
                "\x19\x01", IDelegationManager(DM).getDomainHash(), IDelegationManager(DM).getDelegationHash(d)
            )
        );
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(userKey, digest);
        d.signature = abi.encodePacked(r, s, v);
    }

    function _call(uint256 amount, uint256 minOut, address recipient) internal view returns (bytes memory) {
        UvRouter.SwapParams memory p = params1(hop(1, 1, 500, USDC), minOut, recipient);
        return abi.encodeCall(UvRouter.swapWithAllowance, (WETH, amount, p, block.timestamp));
    }

    function _fair(uint256 amount) internal view returns (uint256) {
        return FLOOR.floor(_terms(), WETH, USDC, amount);
    }

    function _redeem(Delegation memory d, bytes memory callData, bytes32 mode) internal {
        Delegation[] memory chain = new Delegation[](1);
        chain[0] = d;
        bytes[] memory ctx = new bytes[](1);
        ctx[0] = abi.encode(chain);
        bytes32[] memory modes = new bytes32[](1);
        modes[0] = mode;
        bytes[] memory execs = new bytes[](1);
        execs[0] = abi.encodePacked(address(ROUTER), uint256(0), callData);
        vm.prank(agent);
        IDelegationManager(DM).redeemDelegations(ctx, modes, execs);
    }

    function _redeem(Delegation memory d, bytes memory callData) internal {
        _redeem(d, callData, bytes32(0));
    }

    function _hash(Delegation memory d) internal view returns (bytes32) {
        return IDelegationManager(DM).getDelegationHash(d);
    }

    function test_deployed_configuration() public view {
        assertEq(ROUTER.VERSION(), "1.2.0");
        assertEq(address(ROUTER.PERMIT2()), BaseConfig.PERMIT2);
        assertEq(address(ROUTER.WNATIVE()), WETH);
        assertEq(ROUTER.MAX_FEE_BPS(), 50);
        assertEq(ROUTER.OTHER_TOKEN_CAP(), 0);
        assertEq(FLOOR.SEQUENCER_FEED(), BaseConfig.SEQUENCER_UPTIME);
        assertEq(FLOOR.GRACE_PERIOD(), 3600);
        assertEq(FLOOR.MAX_TOLERANCE_BPS(), 500);
        assertEq(FLOOR.MAX_AGE(), 2 days);
        assertEq(CAP.MAX_TOKENS(), 16);
    }

    function test_deployed_delegatedSwap_atFloor_passes() public {
        Delegation memory d = _delegation(0);
        uint256 f = _fair(1 ether);
        uint256 routerWeth = IERC20B(WETH).balanceOf(address(ROUTER));
        uint256 routerUsdc = IERC20B(USDC).balanceOf(address(ROUTER));
        uint256 before = IERC20B(USDC).balanceOf(user);
        _redeem(d, _call(1 ether, f, user));
        assertGe(IERC20B(USDC).balanceOf(user) - before, f);
        assertEq(IERC20B(WETH).balanceOf(user), 9 ether);
        assertEq(CAP.spent(DM, _hash(d), WETH), 1 ether);
        assertEq(IERC20B(WETH).balanceOf(address(ROUTER)), routerWeth);
        assertEq(IERC20B(USDC).balanceOf(address(ROUTER)), routerUsdc);
    }

    function test_deployed_belowFloor_reverts() public {
        Delegation memory d = _delegation(0);
        uint256 f = _fair(1 ether);
        vm.expectRevert(abi.encodeWithSelector(UvPriceFloorEnforcer.BelowFloor.selector, f - 1, 1 ether));
        _redeem(d, _call(1 ether, f - 1, user));
    }

    function test_deployed_otherRecipient_reverts() public {
        Delegation memory d = _delegation(0);
        uint256 f = _fair(1 ether);
        vm.expectRevert(abi.encodeWithSelector(UvPriceFloorEnforcer.BadRecipient.selector, attacker));
        _redeem(d, _call(1 ether, f, attacker));
    }

    function test_deployed_overCap_reverts_andRevertRollsBack() public {
        Delegation memory d = _delegation(0);
        _redeem(d, _call(1.5 ether, _fair(1.5 ether), user));
        bytes memory cd = _call(1 ether, _fair(1 ether), user);
        vm.expectRevert(abi.encodeWithSelector(UvSpendCapEnforcer.OverCap.selector, WETH, 2.5 ether, WETH_CAP));
        _redeem(d, cd);
        vm.expectPartialRevert(UvRouter.TooLittleReceived.selector);
        _redeem(d, _call(0.5 ether, type(uint128).max, user));
        assertEq(CAP.spent(DM, _hash(d), WETH), 1.5 ether);
        _redeem(d, _call(0.5 ether, _fair(0.5 ether), user));
        assertEq(CAP.spent(DM, _hash(d), WETH), WETH_CAP);
    }

    function test_deployed_tryMode_reverts() public {
        Caveat[] memory c = new Caveat[](2);
        c[0] = Caveat(address(FLOOR), _terms(), "");
        c[1] = Caveat(address(CAP), _capTerms(), "");
        Delegation memory d = _signed(c, 0);
        bytes memory cd = _call(1 ether, _fair(1 ether), user);
        vm.expectRevert(UvPriceFloorEnforcer.BadMode.selector);
        _redeem(d, cd, bytes32(uint256(1) << 240));
        assertEq(CAP.spent(DM, _hash(d), WETH), 0);
    }

    function test_deployed_sequencerDown_reverts() public {
        Delegation memory d = _delegation(0);
        bytes memory cd = _call(1 ether, _fair(1 ether), user);
        vm.mockCall(
            BaseConfig.SEQUENCER_UPTIME,
            abi.encodeWithSignature("latestRoundData()"),
            abi.encode(uint80(1), int256(1), block.timestamp - 10 hours, block.timestamp, uint80(1))
        );
        vm.expectRevert(UvPriceFloorEnforcer.SequencerDown.selector);
        _redeem(d, cd);
    }

    function test_deployed_sequencerGracePeriod_reverts() public {
        Delegation memory d = _delegation(0);
        bytes memory cd = _call(1 ether, _fair(1 ether), user);
        vm.mockCall(
            BaseConfig.SEQUENCER_UPTIME,
            abi.encodeWithSignature("latestRoundData()"),
            abi.encode(uint80(1), int256(0), block.timestamp - 3600, block.timestamp, uint80(1))
        );
        vm.expectRevert(UvPriceFloorEnforcer.SequencerDown.selector);
        _redeem(d, cd);
    }

    function test_deployed_stalePrice_reverts() public {
        Delegation memory d = _delegation(0);
        bytes memory cd = _call(1 ether, _fair(1 ether), user);
        vm.warp(block.timestamp + 3001);
        vm.expectPartialRevert(UvPriceFloorEnforcer.StalePrice.selector);
        _redeem(d, cd);
    }

    function test_deployed_unlistedToken_reverts() public {
        Delegation memory d = _delegation(0);
        UvRouter.SwapParams memory p = params1(hop(1, 1, 100, BaseConfig.DAI), 1, user);
        vm.expectRevert(abi.encodeWithSelector(UvPriceFloorEnforcer.TokenNotListed.selector, BaseConfig.DAI));
        _redeem(d, abi.encodeCall(UvRouter.swapWithAllowance, (WETH, 1 ether, p, block.timestamp)));
    }

    function test_deployed_permit2_tamperedRecipient_reverts() public {
        uint256 k = uint256(keccak256("uvrouter deployed base permit2 signer"));
        address signer = vm.addr(k);
        deal(WETH, signer, 1 ether);
        vm.prank(signer);
        IERC20B(WETH).approve(BaseConfig.PERMIT2, type(uint256).max);
        ISignatureTransfer.PermitTransferFrom memory permit = permitFor(WETH, 1 ether, 7);
        UvRouter.SwapParams memory p = params1(hop(1, 1, 500, USDC), 1, signer);
        bytes memory sig = sign(k, ROUTER, permit, p);
        p.recipient = attacker;
        vm.expectRevert();
        ROUTER.swapWithPermit2(permit, signer, p, sig);
        p.recipient = signer;
        p.feeBps = FEE_BPS + 1;
        vm.expectRevert();
        ROUTER.swapWithPermit2(permit, signer, p, sig);
        p.feeBps = FEE_BPS;
        uint256 got = ROUTER.swapWithPermit2(permit, signer, p, sig);
        assertGt(got, 0);
        assertEq(IERC20B(USDC).balanceOf(signer), got);
        vm.expectRevert();
        ROUTER.swapWithPermit2(permit, signer, p, sig);
    }
}
