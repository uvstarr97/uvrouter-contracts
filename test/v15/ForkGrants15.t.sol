// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {UvRouter15} from "../../src/v15/UvRouter15.sol";
import {UvExecutor15} from "../../src/v15/UvExecutor15.sol";
import {Config15} from "../../script/v15/Deploy15.s.sol";
import {Route15} from "./utils/Route15.sol";

interface IERC1820 {
    function setManager(address addr, address newManager) external;
    function getManager(address addr) external view returns (address);
    function setInterfaceImplementer(address addr, bytes32 iHash, address implementer) external;
    function getInterfaceImplementer(address addr, bytes32 iHash) external view returns (address);
}

interface IUSDC {
    function approve(address, uint256) external returns (bool);
    function allowance(address, address) external view returns (uint256);
    function permit(address owner, address spender, uint256 value, uint256 deadline, bytes memory signature) external;
}

/// Third-party state a step could make the executor write, and the deployed-code check (Base fork;
/// BASE_RPC).
contract ForkGrants15Test is Test {
    address constant USDC = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;
    address constant WETH = 0x4200000000000000000000000000000000000006;
    address constant UNI_V3 = 0xd0b53D9277642d899DF5C87A3966A349A798F224;
    IERC1820 constant REG = IERC1820(0x1820a4B7618BdE71Dce8cdc73aAB6C95905faD24);

    UvRouter15 router;
    UvExecutor15 exec;
    address attacker = makeAddr("attacker");
    bool live;

    function setUp() public {
        string memory url = vm.envOr("BASE_RPC", string(""));
        if (bytes(url).length == 0) return;
        vm.createSelectFork(url, vm.envOr("BASE15_BLOCK", uint256(77_246_464)));
        live = true;
        (exec, router) = Config15.deploy(makeAddr("feeTo"), address(this), 0);
        deal(WETH, attacker, 1e18);
        vm.prank(attacker);
        (bool ok,) = WETH.call(abi.encodeWithSignature("approve(address,uint256)", address(router), type(uint256).max));
        require(ok);
    }

    function _swapWith(UvExecutor15.Step memory extra) internal {
        _swapWith(extra, "");
    }

    function _swapWith(UvExecutor15.Step memory extra, bytes memory err) internal {
        UvExecutor15.Step memory sw = Route15.v3(UNI_V3, WETH, USDC, 10_000, address(router));
        UvRouter15.SwapParams memory p = UvRouter15.SwapParams(
            USDC, 1, attacker, false, 500, address(exec), abi.encode(Route15.two(extra, sw)), bytes32(0)
        );
        vm.prank(attacker);
        if (err.length != 0) vm.expectRevert(err);
        router.swapWithAllowance(WETH, 0.01e18, p, block.timestamp);
    }

    /// No step can name an ERC-1820 manager or interface implementer for the executor.
    function test_fork_erc1820_refused() public {
        if (!live) return vm.skip(true);
        assertGt(address(REG).code.length, 0);
        bytes memory c = abi.encodeCall(IERC1820.setManager, (address(exec), attacker));
        _swapWith(
            Route15.call(address(REG), address(0), address(0), 0, false, 0, 0, c),
            abi.encodeWithSelector(UvExecutor15.BadTarget.selector, address(REG))
        );
        c = abi.encodeCall(
            IERC1820.setInterfaceImplementer, (address(exec), keccak256("ERC777TokensRecipient"), attacker)
        );
        _swapWith(
            Route15.call(address(REG), address(0), address(0), 0, false, 0, 0, c),
            abi.encodeWithSelector(UvExecutor15.BadTarget.selector, address(REG))
        );
        assertEq(REG.getManager(address(exec)), address(exec));
        assertEq(REG.getInterfaceImplementer(address(exec), keccak256("ERC777TokensRecipient")), address(0));
    }

    /// Same selectors through another contract: refused before the call.
    function test_fork_erc1820_selectors_refused_anywhere() public {
        if (!live) return vm.skip(true);
        bytes memory c = abi.encodeCall(IERC1820.setManager, (address(exec), attacker));
        _swapWith(
            Route15.call(USDC, address(0), address(0), 0, false, 0, 0, c),
            abi.encodeWithSelector(UvExecutor15.BadSelector.selector, IERC1820.setManager.selector)
        );
    }

    /// USDC's bytes-signature permit asks the executor's ERC-1271; the fallback refuses it.
    function test_fork_usdc_permit_1271_refused() public {
        if (!live) return vm.skip(true);
        bytes memory c =
            abi.encodeCall(IUSDC.permit, (address(exec), attacker, type(uint256).max, block.timestamp + 1, hex"00"));
        vm.expectRevert();
        _swapWith(Route15.call(USDC, address(0), address(0), 0, false, 0, 0, c));
        assertEq(IUSDC(USDC).allowance(address(exec), attacker), 0);
    }

    /// CheckDeployed15's code check passes on this build and fails on any other runtime code.
    function test_fork_check_code() public {
        if (!live) return vm.skip(true);
        Config15.check(router, exec, makeAddr("feeTo"), address(this), 0);
        uint256 snap = vm.snapshotState();
        Config15.checkCode(router, exec);
        vm.revertToState(snap);
        bytes memory code = address(router).code;
        code[code.length - 1] ^= 0x01;
        vm.etch(address(router), code);
        vm.expectRevert(bytes("router code"));
        this.checkCode();
        vm.revertToState(snap);
        code = address(exec).code;
        code[code.length - 1] ^= 0x01;
        vm.etch(address(exec), code);
        vm.expectRevert(bytes("executor code"));
        this.checkCode();
    }

    function checkCode() external {
        Config15.checkCode(router, exec);
    }
}
