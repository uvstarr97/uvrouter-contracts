// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {Script, console} from "forge-std/Script.sol";
import {UvRouter14} from "../../src/v14/UvRouter14.sol";
import {UvExecutor14} from "../../src/v14/UvExecutor14.sol";

/// @notice Chain constants of a 1.4 deployment.
library Config14 {
    address internal constant PERMIT2 = 0x000000000022D473030F116dDEE9F6B43aC78BA3;
    address internal constant BASE_WETH = 0x4200000000000000000000000000000000000006;
    address internal constant BSC_WBNB = 0xbb4CdB9CBd36B01bD1cBaEBF2De08d9173bc095c;
    string internal constant VERSION = "1.4.0";
    uint256 internal constant MIN_FEE_BPS = 5;

    function wnative() internal view returns (address) {
        if (block.chainid == 8453) return BASE_WETH;
        if (block.chainid == 56) return BSC_WBNB;
        revert("Base or BSC only");
    }

    function deploy(address feeRecipient, address owner, address deployer)
        internal
        returns (UvExecutor14 exec, UvRouter14 router)
    {
        address routerAt = _vm().computeCreateAddress(deployer, _vm().getNonce(deployer) + 1);
        exec = new UvExecutor14(routerAt, wnative(), PERMIT2);
        router = new UvRouter14(PERMIT2, address(exec), feeRecipient, owner, MIN_FEE_BPS);
        require(address(router) == routerAt, "router address prediction");
    }

    function check(UvRouter14 r, address feeRecipient, address owner) internal view {
        UvExecutor14 e = r.EXECUTOR();
        require(keccak256(bytes(r.VERSION())) == keccak256(bytes(VERSION)), "version");
        require(address(r.PERMIT2()) == PERMIT2 && address(r.WNATIVE()) == wnative(), "permit2/wnative");
        require(r.MIN_FEE_BPS() == MIN_FEE_BPS && r.MAX_FEE_BPS() == 100, "fee range");
        require(r.feeRecipient() == feeRecipient && r.owner() == owner && r.pendingOwner() == address(0), "admin");
        require(!r.paused() && r.TIMELOCK() == 48 hours && r.GRACE() == 14 days, "state");
        require(e.ROUTER() == address(r) && e.PERMIT2() == PERMIT2 && address(e.WNATIVE()) == wnative(), "executor");
        require(
            keccak256(bytes(r.WITNESS_TYPE())) == keccak256(bytes(string.concat(r.SWAP_TYPE(), r.STEP_TYPE()))),
            "witness"
        );
    }

    /// @dev Builds both contracts from this source at their deployed addresses, with the deployed
    ///      constructor arguments, and compares the runtime code. Overwrites both in the local state:
    ///      call it last, never in a broadcast.
    function checkCode(UvRouter14 r) internal {
        UvExecutor14 e = r.EXECUTOR();
        (bytes32 hr, bytes32 he) = (address(r).codehash, address(e).codehash);
        _build(
            address(e), abi.encodePacked(type(UvExecutor14).creationCode, abi.encode(address(r), wnative(), PERMIT2))
        );
        require(address(e).codehash == he, "executor code");
        _build(
            address(r),
            abi.encodePacked(
                type(UvRouter14).creationCode, abi.encode(PERMIT2, address(e), r.feeRecipient(), r.owner(), MIN_FEE_BPS)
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
    function getNonce(address account) external view returns (uint64);
    function etch(address target, bytes calldata code) external;
}

/// @notice Deploys UvRouter14 and its UvExecutor14: two transactions from one signer.
///
/// Environment: FEE_RECIPIENT (required), OWNER (default: the signer). `--sender` is required.
///
///   FEE_RECIPIENT=<address> forge script script/v14/Deploy14.s.sol --tc Deploy14 \
///     --rpc-url <url> --sender <signer>
///
/// Add `--ledger --hd-paths <path> --broadcast` to deploy, then run CheckDeployed14.
contract Deploy14 is Script {
    function run() external returns (UvRouter14 router) {
        address feeRecipient = vm.envAddress("FEE_RECIPIENT");
        require(feeRecipient.code.length == 0, "fee recipient must be an EOA");
        require(msg.sender != DEFAULT_SENDER, "pass --sender");
        address owner = vm.envOr("OWNER", msg.sender);
        require(owner != DEFAULT_SENDER && owner != address(0), "owner");
        vm.startBroadcast();
        UvExecutor14 exec;
        (exec, router) = Config14.deploy(feeRecipient, owner, msg.sender);
        vm.stopBroadcast();
        Config14.check(router, feeRecipient, owner);
        console.log("UvExecutor14", address(exec));
        console.log("UvRouter14", address(router), router.VERSION());
        console.log("MIN_FEE_BPS", router.MIN_FEE_BPS());
        console.log("router runtime codehash");
        console.logBytes32(address(router).codehash);
        console.log("executor runtime codehash");
        console.logBytes32(address(exec).codehash);
    }
}

/// @notice Read-only check of a deployment, values and runtime code (sends nothing):
///   ROUTER=<router> FEE_RECIPIENT=<address> OWNER=<address> \
///     forge script script/v14/Deploy14.s.sol:CheckDeployed14 --rpc-url <url>
contract CheckDeployed14 is Script {
    function run() external {
        UvRouter14 r = UvRouter14(payable(vm.envAddress("ROUTER")));
        Config14.check(r, vm.envAddress("FEE_RECIPIENT"), vm.envAddress("OWNER"));
        address e = address(r.EXECUTOR());
        console.log("router runtime codehash");
        console.logBytes32(address(r).codehash);
        console.log("executor runtime codehash");
        console.logBytes32(e.codehash);
        Config14.checkCode(r);
        console.log("OK", address(r), e);
    }
}
