// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {console} from "forge-std/Test.sol";
import {UvRouter} from "../src/UvRouter.sol";
import {UvPriceFloorEnforcer} from "../src/UvPriceFloorEnforcer.sol";
import {UvSpendCapEnforcer} from "../src/UvSpendCapEnforcer.sol";
import {BaseConfig} from "../script/BaseConfig.sol";
import {CheckDeployed} from "../script/CheckDeployed.s.sol";
import {PermitSigner} from "./utils/Base.sol";
import {Caveat, Delegation, CaveatGroup, SelectedGroup, IDelegationManager, IERC20B} from "./ForkBase.t.sol";

/// UvSpendCapEnforcer through the real DelegationManager on a Base fork, with
/// an EIP-7702 StatelessDeleGator account whose UvRouter allowance is unlimited.
///   BASE_RPC=https://base-rpc.publicnode.com forge test --match-contract ForkSpendCap -vv
contract ForkSpendCapTest is PermitSigner {
    uint256 constant BLOCK = 63_035_176;
    address constant WETH = BaseConfig.WETH;
    address constant USDC = BaseConfig.USDC;

    address constant DM = 0xdb9B1e94B5b69Df7e401DDbedE43491141047dB3;
    address constant STATELESS_DELEGATOR = 0x63c0c19a282a1B52b07dD5a65b58948A07DAE32B;
    address constant ALLOWED_TARGETS = 0x7F20f61b1f09b08D970938F6fa563634d65c4EeB;
    address constant ALLOWED_METHODS = 0x2c21fD0Cb9DC8445CB3fb0DC5E7Bb0Aca01842B5;
    address constant ALLOWED_CALLDATA = 0xc2b0d624c1c4319760C96503BA27C347F3260f55;
    address constant LOGICAL_OR = 0xE1302607a3251AF54c3a6e69318d6aa07F5eB46c;
    bytes32 constant ROOT_AUTHORITY = bytes32(type(uint256).max);
    uint256 constant CAP = 2 ether;

    UvRouter router;
    UvPriceFloorEnforcer floor;
    UvSpendCapEnforcer cap;
    address feeTo = makeAddr("feeTo");
    uint256 userKey = uint256(keccak256("uvrouter base fork test user"));
    address user = vm.addr(userKey);
    uint256 agentKey = uint256(keccak256("uvrouter base fork test agent"));
    address agent = vm.addr(agentKey);
    address agent2 = makeAddr("agent2");

    function setUp() public {
        string memory rpc = vm.envOr("BASE_RPC", string(""));
        if (bytes(rpc).length == 0) {
            vm.skip(true);
            return;
        }
        vm.createSelectFork(rpc, BLOCK);
        router = BaseConfig.deploy(feeTo);
        floor = BaseConfig.deployEnforcer();
        cap = BaseConfig.deploySpendCap();
        BaseConfig.checkSpendCap(cap);
        deal(WETH, user, 10 ether);
        vm.signAndAttachDelegation(STATELESS_DELEGATOR, userKey);
        vm.prank(user);
        IERC20B(WETH).approve(address(router), type(uint256).max);
    }

    function _floorTerms() internal view returns (bytes memory) {
        address[] memory r = new address[](1);
        r[0] = user;
        return abi.encode(
            UvPriceFloorEnforcer.Terms({
                router: address(router), toleranceBps: 100, tokens: BaseConfig.floorTokens(), recipients: r
            })
        );
    }

    function _capTerms() internal view returns (bytes memory) {
        UvSpendCapEnforcer.TokenCap[] memory l = new UvSpendCapEnforcer.TokenCap[](2);
        l[0] = UvSpendCapEnforcer.TokenCap(WETH, CAP);
        l[1] = UvSpendCapEnforcer.TokenCap(USDC, 1_000e6);
        return abi.encode(UvSpendCapEnforcer.Terms({router: address(router), caps: l}));
    }

    /// Router only, swapWithAllowance only, the floor and the spend cap, all top level.
    function _caveats() internal view returns (Caveat[] memory c) {
        c = new Caveat[](4);
        c[0] = Caveat(ALLOWED_TARGETS, abi.encodePacked(address(router)), "");
        c[1] = Caveat(ALLOWED_METHODS, abi.encodePacked(UvRouter.swapWithAllowance.selector), "");
        c[2] = Caveat(address(floor), _floorTerms(), "");
        c[3] = Caveat(address(cap), _capTerms(), "");
    }

    function _sign(Delegation memory d, uint256 key) internal view returns (Delegation memory) {
        bytes32 digest = keccak256(
            abi.encodePacked(
                "\x19\x01", IDelegationManager(DM).getDomainHash(), IDelegationManager(DM).getDelegationHash(d)
            )
        );
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(key, digest);
        d.signature = abi.encodePacked(r, s, v);
        return d;
    }

    function _root(Caveat[] memory c, uint256 salt) internal view returns (Delegation memory d) {
        d.delegate = agent;
        d.delegator = user;
        d.authority = ROOT_AUTHORITY;
        d.caveats = c;
        d.salt = salt;
        return _sign(d, userKey);
    }

    function _hash(Delegation memory d) internal view returns (bytes32) {
        return IDelegationManager(DM).getDelegationHash(d);
    }

    function _call(uint256 amount, uint256 minOut) internal view returns (bytes memory) {
        UvRouter.SwapParams memory p = params1(hop(1, 1, 500, USDC), minOut, user);
        return abi.encodeCall(UvRouter.swapWithAllowance, (WETH, amount, p, block.timestamp));
    }

    function _fair(uint256 amount) internal view returns (bytes memory) {
        return _call(amount, floor.floor(_floorTerms(), WETH, USDC, amount));
    }

    /// One redemption per entry, all in one redeemDelegations call.
    function _redeemMany(address redeemer, Delegation[] memory chain, bytes[] memory callData) internal {
        uint256 n = callData.length;
        bytes[] memory ctx = new bytes[](n);
        bytes32[] memory modes = new bytes32[](n);
        bytes[] memory execs = new bytes[](n);
        for (uint256 i; i < n; ++i) {
            ctx[i] = abi.encode(chain);
            execs[i] = abi.encodePacked(address(router), uint256(0), callData[i]);
        }
        vm.prank(redeemer);
        IDelegationManager(DM).redeemDelegations(ctx, modes, execs);
    }

    function _redeem(Delegation memory d, bytes memory callData) internal {
        Delegation[] memory chain = new Delegation[](1);
        chain[0] = d;
        bytes[] memory cd = new bytes[](1);
        cd[0] = callData;
        _redeemMany(agent, chain, cd);
    }

    function _spent(Delegation memory d) internal view returns (uint256) {
        return cap.spent(DM, _hash(d), WETH);
    }

    function _overCap(uint256 total) internal view returns (bytes memory) {
        return abi.encodeWithSelector(UvSpendCapEnforcer.OverCap.selector, WETH, total, CAP);
    }

    function _refused(Delegation memory d, uint256 amount, uint256 total) internal {
        bytes memory cd = _fair(amount);
        vm.expectRevert(_overCap(total));
        _redeem(d, cd);
    }

    // ------------------------------------------------------------------

    function test_fork_spendCap_withinCap_passes() public {
        Delegation memory d = _root(_caveats(), 0);
        uint256 before = IERC20B(WETH).balanceOf(user);
        bytes memory cd = _fair(1 ether);
        uint256 g = gasleft();
        _redeem(d, cd);
        console.log("gas redeemDelegations, targets + methods + floor + spend cap, uniswap v3:", g - gasleft());
        g = gasleft();
        _redeem(d, cd);
        console.log("gas, second redemption:", g - gasleft());
        assertEq(before - IERC20B(WETH).balanceOf(user), 2 ether);
        assertEq(_spent(d), 2 ether);
    }

    /// Same swap, same fresh state, with and without the cap.
    function test_fork_gas_floorOnly() public {
        Caveat[] memory c = new Caveat[](3);
        Caveat[] memory all = _caveats();
        (c[0], c[1], c[2]) = (all[0], all[1], all[2]);
        _gas(_root(c, 0), "targets + methods + floor");
    }

    function test_fork_gas_floorAndCap() public {
        _gas(_root(_caveats(), 0), "targets + methods + floor + spend cap");
    }

    function test_fork_gas_capOnly() public {
        Caveat[] memory c = new Caveat[](1);
        c[0] = Caveat(address(cap), _capTerms(), "");
        _gas(_root(c, 0), "spend cap only");
    }

    function _gas(Delegation memory d, string memory name) internal {
        bytes memory cd = _fair(1 ether);
        uint256 g = gasleft();
        _redeem(d, cd);
        console.log(string.concat("gas redeemDelegations 1 WETH uniswap v3, ", name, ":"), g - gasleft());
    }

    /// The allowance is unlimited and the balance 10 WETH; the delegation still sells at most 2.
    function test_fork_spendCap_overCap_reverts_despiteUnlimitedAllowance() public {
        assertEq(IAllowance(WETH).allowance(user, address(router)), type(uint256).max);
        Delegation memory d = _root(_caveats(), 0);
        _refused(d, 3 ether, 3 ether);
        _redeem(d, _fair(1.5 ether));
        _refused(d, 1 ether, 2.5 ether);
        _redeem(d, _fair(0.5 ether));
        _refused(d, 1, 2 ether + 1);
        assertEq(IERC20B(WETH).balanceOf(user), 8 ether);
    }

    /// Two executions in one redeemDelegations call are counted one after the other.
    function test_fork_spendCap_batchedRedemptions() public {
        Delegation memory d = _root(_caveats(), 0);
        Delegation[] memory chain = new Delegation[](1);
        chain[0] = d;
        bytes[] memory cd = new bytes[](2);
        (cd[0], cd[1]) = (_fair(1.5 ether), _fair(1.5 ether));
        vm.expectRevert(_overCap(3 ether));
        _redeemMany(agent, chain, cd);
        assertEq(_spent(d), 0);
        (cd[0], cd[1]) = (_fair(1 ether), _fair(1 ether));
        _redeemMany(agent, chain, cd);
        assertEq(_spent(d), 2 ether);
    }

    /// A second delegation (another salt, so another hash) has its own counter.
    function test_fork_spendCap_secondDelegation_ownCounter() public {
        Delegation memory d1 = _root(_caveats(), 0);
        Delegation memory d2 = _root(_caveats(), 1);
        assertTrue(_hash(d1) != _hash(d2));
        _redeem(d1, _fair(2 ether));
        _refused(d1, 1, 2 ether + 1);
        _redeem(d2, _fair(1 ether));
        assertEq(_spent(d1), 2 ether);
        assertEq(_spent(d2), 1 ether);
    }

    /// The swap reverts after the hook ran (minOut too high): the counter rolls back.
    function test_fork_spendCap_revertRollsBack() public {
        Delegation memory d = _root(_caveats(), 0);
        _redeem(d, _fair(1 ether));
        vm.expectPartialRevert(UvRouter.TooLittleReceived.selector);
        _redeem(d, _call(1 ether, type(uint128).max));
        assertEq(_spent(d), 1 ether);
        _redeem(d, _fair(1 ether));
        assertEq(_spent(d), 2 ether);
    }

    /// A re-delegation from the agent to agent2 spends from the root's counter:
    /// the cap on the root binds every leaf.
    function test_fork_spendCap_redelegation_sharesRootCounter() public {
        Delegation memory root = _root(_caveats(), 0);
        Delegation memory leaf;
        leaf.delegate = agent2;
        leaf.delegator = agent;
        leaf.authority = _hash(root);
        leaf.caveats = new Caveat[](0);
        leaf = _sign(leaf, agentKey);
        Delegation[] memory chain = new Delegation[](2);
        (chain[0], chain[1]) = (leaf, root);
        bytes[] memory cd = new bytes[](1);
        cd[0] = _fair(1.5 ether);
        _redeemMany(agent2, chain, cd);
        assertEq(_spent(root), 1.5 ether);
        _refused(root, 1 ether, 2.5 ether);
        _redeem(root, _fair(0.5 ether));
        cd[0] = _fair(1);
        vm.expectRevert(_overCap(2 ether + 1));
        _redeemMany(agent2, chain, cd);
        assertEq(_spent(root), 2 ether);
    }

    /// Rule S3: inside a LogicalOr group the cap is optional (the redeemer picks
    /// the group) and its counter sits under the wrapper, not the DelegationManager.
    function test_fork_spendCap_insideLogicalOr_isSkippable() public {
        Caveat[] memory g0 = new Caveat[](1);
        g0[0] = Caveat(address(cap), _capTerms(), "");
        Caveat[] memory g1 = new Caveat[](1);
        g1[0] = Caveat(ALLOWED_CALLDATA, abi.encodePacked(uint256(196), abi.encode(user)), "");
        CaveatGroup[] memory groups = new CaveatGroup[](2);
        (groups[0], groups[1]) = (CaveatGroup(g0), CaveatGroup(g1));
        Caveat[] memory c = new Caveat[](3);
        c[0] = Caveat(ALLOWED_TARGETS, abi.encodePacked(address(router)), "");
        c[1] = Caveat(ALLOWED_METHODS, abi.encodePacked(UvRouter.swapWithAllowance.selector), "");
        c[2] = Caveat(LOGICAL_OR, abi.encode(groups), "");
        Delegation memory d = _root(c, 0);

        d.caveats[2].args = abi.encode(SelectedGroup({groupIndex: 0, caveatArgs: new bytes[](1)}));
        _redeem(d, _fair(1 ether));
        assertEq(cap.spent(LOGICAL_OR, _hash(d), WETH), 1 ether);
        assertEq(_spent(d), 0);

        d.caveats[2].args = abi.encode(SelectedGroup({groupIndex: 1, caveatArgs: new bytes[](1)}));
        _redeem(d, _fair(3 ether));
        assertEq(IERC20B(WETH).balanceOf(user), 6 ether, "4 WETH sold under a 2 WETH cap");
    }

    /// CheckDeployed's SPEND_CAP path runs in ForkBase's F-11 test (env vars are process-wide).
    function test_fork_spendCap_codeMatchesBuild() public {
        CheckDeployed c = new CheckDeployed();
        assertTrue(c.codeMatches(address(cap), "UvSpendCapEnforcer.sol/UvSpendCapEnforcer.json"));
        assertFalse(c.codeMatches(address(floor), "UvSpendCapEnforcer.sol/UvSpendCapEnforcer.json"));
    }
}

interface IAllowance {
    function allowance(address, address) external view returns (uint256);
}
