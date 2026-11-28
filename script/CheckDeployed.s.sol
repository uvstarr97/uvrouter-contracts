// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {Script, console} from "forge-std/Script.sol";
import {BscConfig} from "./BscConfig.sol";
import {BaseConfig} from "./BaseConfig.sol";
import {UvRouter} from "../src/UvRouter.sol";
import {UvPriceFloorEnforcer} from "../src/UvPriceFloorEnforcer.sol";
import {UvSpendCapEnforcer} from "../src/UvSpendCapEnforcer.sol";

/// @notice Read-only check of a deployed UvRouter against BscConfig (chain 56,
///         v1.0 or later) or BaseConfig (chain 8453, v1.2), and of its runtime
///         code against this checkout's build (immutables masked; current version only).
///   forge build && ROUTER=0x... forge script script/CheckDeployed.s.sol --rpc-url <rpc>
/// Set EXPECT_VERSION to also require that version (BSC). On Base, ENFORCER=0x...
/// also checks UvPriceFloorEnforcer. On either chain, SPEND_CAP=0x... also
/// checks UvSpendCapEnforcer.
contract CheckDeployed is Script {
    struct ImmutableRef {
        uint256 length;
        uint256 start;
    }

    function run() external view {
        UvRouter r = UvRouter(payable(vm.envAddress("ROUTER")));
        address s = vm.envOr("SPEND_CAP", address(0));
        if (s != address(0)) {
            require(block.chainid == 8453 || block.chainid == 56, "BSC or Base only");
            require(
                codeMatches(s, "UvSpendCapEnforcer.sol/UvSpendCapEnforcer.json"), "spend cap code differs from the build"
            );
            if (block.chainid == 56) BscConfig.checkSpendCap(UvSpendCapEnforcer(s));
            else BaseConfig.checkSpendCap(UvSpendCapEnforcer(s));
            console.log("UvSpendCapEnforcer matches the build:", s);
        }
        if (block.chainid == 8453) {
            BaseConfig.check(r, BaseConfig.FEE_RECIPIENT);
            require(codeMatches(address(r), "UvRouter.sol/UvRouter.json"), "router code differs from the build");
            address e = vm.envOr("ENFORCER", address(0));
            if (e != address(0)) {
                BaseConfig.checkEnforcer(UvPriceFloorEnforcer(e));
                require(
                    codeMatches(e, "UvPriceFloorEnforcer.sol/UvPriceFloorEnforcer.json"),
                    "enforcer code differs from the build"
                );
                console.log("UvPriceFloorEnforcer matches BaseConfig and the build:", e);
            }
            console.log("UvRouter matches BaseConfig and the build:", address(r));
            return;
        }
        require(block.chainid == 56, "BSC or Base only");
        string memory v = BscConfig.version(r);
        string memory want = vm.envOr("EXPECT_VERSION", v);
        require(keccak256(bytes(v)) == keccak256(bytes(want)), "version differs from EXPECT_VERSION");
        BscConfig.checkConfig(r, BscConfig.FEE_RECIPIENT);
        if (keccak256(bytes(v)) == keccak256(bytes(BscConfig.VERSION))) {
            require(codeMatches(address(r), "UvRouter.sol/UvRouter.json"), "router code differs from the build");
            console.log("runtime code matches the build");
        } else {
            console.log("older version: runtime code not compared");
        }
        console.log("UvRouter matches BscConfig:", address(r));
        console.log("version:", v);
    }

    /// @notice `deployed`'s runtime code equals the artifact's, with the
    ///         artifact's immutable slots zeroed in both (the artifact has them zero).
    function codeMatches(address deployed, string memory artifact) public view returns (bool) {
        string memory json = vm.readFile(string.concat(vm.projectRoot(), "/out/", artifact));
        bytes memory local = vm.parseJsonBytes(json, ".deployedBytecode.object");
        bytes memory chain = deployed.code;
        if (local.length != chain.length) return false;
        string memory refs = ".deployedBytecode.immutableReferences";
        if (!vm.keyExistsJson(json, refs)) return keccak256(local) == keccak256(chain);
        string[] memory keys = vm.parseJsonKeys(json, refs);
        for (uint256 k; k < keys.length; ++k) {
            ImmutableRef[] memory at =
                abi.decode(vm.parseJson(json, string.concat(refs, ".", keys[k])), (ImmutableRef[]));
            for (uint256 i; i < at.length; ++i) {
                for (uint256 j; j < at[i].length; ++j) {
                    chain[at[i].start + j] = 0;
                }
            }
        }
        return keccak256(local) == keccak256(chain);
    }
}
