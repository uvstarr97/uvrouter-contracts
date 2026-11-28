// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {Script, console} from "forge-std/Script.sol";
import {BscConfig} from "./BscConfig.sol";
import {BaseConfig} from "./BaseConfig.sol";
import {UvRouter} from "../src/UvRouter.sol";
import {UvPriceFloorEnforcer} from "../src/UvPriceFloorEnforcer.sol";
import {UvSpendCapEnforcer} from "../src/UvSpendCapEnforcer.sol";

/// @notice Deploys UvRouter and UvSpendCapEnforcer with BscConfig (chain 56)
///         or BaseConfig (chain 8453); on Base also UvPriceFloorEnforcer.
///
/// Dry run (no broadcast, no key):
///
///   forge script script/Deploy.s.sol --rpc-url https://bsc-rpc.publicnode.com
///   forge script script/Deploy.s.sol --rpc-url https://base-rpc.publicnode.com
///
/// A FEE_RECIPIENT env var, if set, must equal the config's. The script reads
/// every immutable, venue, cap and VERSION back before it returns, and
/// requires the spend cap's code to equal this build's.
///
/// Real deploy: add `--broadcast` and a signer (`--ledger` or
/// `--account <keystore>`).
contract Deploy is Script {
    function run() external returns (UvRouter router) {
        bool bsc = block.chainid == 56;
        require(bsc || block.chainid == 8453, "BSC or Base only");
        address feeRecipient = bsc ? BscConfig.FEE_RECIPIENT : BaseConfig.FEE_RECIPIENT;
        require(vm.envOr("FEE_RECIPIENT", feeRecipient) == feeRecipient, "FEE_RECIPIENT differs from the config");
        require(feeRecipient.code.length == 0, "fee recipient must be the Ledger EOA");
        UvPriceFloorEnforcer enforcer;
        UvSpendCapEnforcer spendCap;
        vm.startBroadcast();
        if (bsc) {
            router = BscConfig.deploy(feeRecipient);
            spendCap = BscConfig.deploySpendCap();
        } else {
            router = BaseConfig.deploy(feeRecipient);
            enforcer = BaseConfig.deployEnforcer();
            spendCap = BaseConfig.deploySpendCap();
        }
        vm.stopBroadcast();
        if (bsc) {
            BscConfig.check(router, feeRecipient);
            BscConfig.checkSpendCap(spendCap);
        } else {
            BaseConfig.check(router, feeRecipient);
            BaseConfig.checkEnforcer(enforcer);
            BaseConfig.checkSpendCap(spendCap);
            console.log("UvPriceFloorEnforcer", address(enforcer));
        }
        console.log("UvSpendCapEnforcer", address(spendCap));
        console.log("UvRouter", address(router), router.VERSION());
    }
}
