// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {Script, console} from "forge-std/Script.sol";
import {UvRouter15} from "../../src/v15/UvRouter15.sol";
import {UvExecutor15} from "../../src/v15/UvExecutor15.sol";

/// @notice Chain constants of a 1.5 deployment.
library Config15 {
    address internal constant PERMIT2 = 0x000000000022D473030F116dDEE9F6B43aC78BA3;
    address internal constant BASE_WETH = 0x4200000000000000000000000000000000000006;
    string internal constant VERSION = "1.5.0";

    function wnative() internal view returns (address) {
        if (block.chainid == 8453) return BASE_WETH;
        revert("Base only");
    }

    /// @dev The router is the deployer's contract at its nonce, the executor the one after.
    function deploy(address feeRecipient, address owner, uint256 minFeePpm)
        internal
        returns (UvExecutor15 exec, UvRouter15 router)
    {
        router = new UvRouter15(PERMIT2, wnative(), feeRecipient, owner, minFeePpm);
        exec = new UvExecutor15(address(router), wnative(), PERMIT2);
    }

    function check(UvRouter15 r, UvExecutor15 e, address feeRecipient, address owner, uint256 minFeePpm) internal view {
        require(keccak256(bytes(r.VERSION())) == keccak256(bytes(VERSION)), "version");
        require(address(r.PERMIT2()) == PERMIT2 && address(r.WNATIVE()) == wnative(), "permit2/wnative");
        require(r.MIN_FEE_PPM() == minFeePpm && r.MAX_FEE_PPM() == 10_000, "fee range");
        require(r.feeRecipient() == feeRecipient && r.owner() == owner && r.pendingOwner() == address(0), "admin");
        require(!r.paused() && r.TIMELOCK() == 48 hours && r.GRACE() == 14 days, "state");
        require(e.ROUTER() == address(r) && e.PERMIT2() == PERMIT2 && address(e.WNATIVE()) == wnative(), "executor");
        require(feeRecipient != address(e), "fee recipient");
    }

    /// @dev Both contracts are the ones `signer` created at `nonce` and `nonce + 1`.
    function checkAddresses(UvRouter15 r, UvExecutor15 e, address signer, uint256 nonce) internal pure {
        require(address(r) == _vm().computeCreateAddress(signer, nonce), "router address");
        require(address(e) == _vm().computeCreateAddress(signer, nonce + 1), "executor address");
    }

    /// @dev Builds both contracts from this source at their deployed addresses, with the deployed
    ///      constructor arguments, and compares the runtime code. Overwrites both in the local state:
    ///      call it last, never in a broadcast.
    function checkCode(UvRouter15 r, UvExecutor15 e) internal {
        (bytes32 hr, bytes32 he) = (address(r).codehash, address(e).codehash);
        _build(
            address(e), abi.encodePacked(type(UvExecutor15).creationCode, abi.encode(address(r), wnative(), PERMIT2))
        );
        require(address(e).codehash == he, "executor code");
        _build(
            address(r),
            abi.encodePacked(
                type(UvRouter15).creationCode,
                abi.encode(PERMIT2, wnative(), r.feeRecipient(), r.owner(), r.MIN_FEE_PPM())
            )
        );
        require(address(r).codehash == hr, "router code");
    }

    function _build(address at, bytes memory initCode) private {
        _vm().etch(at, initCode);
        (bool ok, bytes memory runtime) = at.call("");
        require(ok, "constructor");
        _vm().etch(at, runtime);
    }

    function _vm() private pure returns (VmLike) {
        return VmLike(address(uint160(uint256(keccak256("hevm cheat code")))));
    }
}

interface VmLike {
    function computeCreateAddress(address deployer, uint256 nonce) external pure returns (address);
    function etch(address target, bytes calldata code) external;
}

/// @notice Deploys UvRouter15 and its UvExecutor15: two transactions from one signer.
///
/// Environment: FEE_RECIPIENT, MIN_FEE_PPM and NONCE (required), OWNER (default: the signer). NONCE is the
/// signer's transaction count when the addresses were looked at: the script refuses once it has moved.
///
///   FEE_RECIPIENT=<address> MIN_FEE_PPM=<n> NONCE=<n> forge script script/v15/Deploy15.s.sol \
///     --tc Deploy15 --rpc-url <url> --sender <signer>
///
/// Add `--ledger --hd-paths <path> --slow --broadcast` to deploy, then run CheckDeployed15.
contract Deploy15 is Script {
    function run() external returns (UvRouter15 router) {
        address feeRecipient = vm.envAddress("FEE_RECIPIENT");
        require(feeRecipient.code.length == 0, "fee recipient must be an EOA");
        require(msg.sender != DEFAULT_SENDER, "pass --sender");
        uint256 nonce = vm.envUint("NONCE");
        require(vm.getNonce(msg.sender) == nonce, "the signer's nonce has moved");
        uint256 minFeePpm = vm.envUint("MIN_FEE_PPM");
        address owner = vm.envOr("OWNER", msg.sender);
        require(owner != DEFAULT_SENDER && owner != address(0), "owner");
        vm.startBroadcast();
        UvExecutor15 exec;
        (exec, router) = Config15.deploy(feeRecipient, owner, minFeePpm);
        vm.stopBroadcast();
        Config15.checkAddresses(router, exec, msg.sender, nonce);
        Config15.check(router, exec, feeRecipient, owner, minFeePpm);
        console.log("UvExecutor15", address(exec));
        console.log("UvRouter15", address(router), router.VERSION());
        console.log("MIN_FEE_PPM", router.MIN_FEE_PPM());
        console.log("router runtime codehash");
        console.logBytes32(address(router).codehash);
        console.log("executor runtime codehash");
        console.logBytes32(address(exec).codehash);
    }
}

/// @notice Read-only check of a deployment, values and runtime code (sends nothing):
///   ROUTER=<router> EXECUTOR=<executor> FEE_RECIPIENT=<address> OWNER=<address> MIN_FEE_PPM=<n> \
///     SIGNER=<deployer> NONCE=<its nonce for the router> \
///     forge script script/v15/Deploy15.s.sol:CheckDeployed15 --rpc-url <url>
contract CheckDeployed15 is Script {
    function run() external {
        UvRouter15 r = UvRouter15(payable(vm.envAddress("ROUTER")));
        UvExecutor15 e = UvExecutor15(payable(vm.envAddress("EXECUTOR")));
        Config15.check(r, e, vm.envAddress("FEE_RECIPIENT"), vm.envAddress("OWNER"), vm.envUint("MIN_FEE_PPM"));
        Config15.checkAddresses(r, e, vm.envAddress("SIGNER"), vm.envUint("NONCE"));
        console.log("router runtime codehash");
        console.logBytes32(address(r).codehash);
        console.log("executor runtime codehash");
        console.logBytes32(address(e).codehash);
        Config15.checkCode(r, e);
        console.log("OK", address(r), address(e));
    }
}
