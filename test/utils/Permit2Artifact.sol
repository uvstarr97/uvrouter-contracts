// SPDX-License-Identifier: MIT
pragma solidity 0.8.17;

// Compiles the real Permit2 (pinned source in lib/permit2) so the unit tests
// can deploy it with `deployCode("Permit2.sol:Permit2")`.
import {Permit2} from "permit2/src/Permit2.sol";
