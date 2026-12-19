# UvRouter 1.4.0: internal review

UvRouter14 and UvExecutor14 on Base (chain 8453). Review date: 2026-12-19.

This is an internal review by the uvstack team, not an external audit. No outside firm has reviewed these contracts.

## Summary

One review of the contracts, then a re-review of the fixes, both before deployment. No Critical or High issue. One Medium issue is a property of the design and is documented; the three Low issues were fixed before deployment. The deployed bytecode is the build of the source at tag `v1.4.0`.

| Critical | High | Medium | Low | Info |
|---|---|---|---|---|
| 0 | 0 | 1 | 3 | 12 |

We found no path that takes funds from a user who approved the router or signed a Permit2 witness, and no path that takes funds from the router or the executor beyond stray balances sent to them outside a swap.

## Scope

| Contract | Address | Deployed at block |
|---|---|---|
| UvExecutor14 | `0xa548F2B92Ee28ffBdA0cEc63322611Ea79927684` | 72,617,716 |
| UvRouter14 1.4.0 | `0xD955857b142066118F8cFad7d4e6D9669b80570B` | 72,617,854 |

Both were deployed on 2026-12-19 from `0x12Ca91ba0943945843A2773A8a34cc9cCd6d7f4e`.

Source: [github.com/uvstarr97/uvrouter-contracts](https://github.com/uvstarr97/uvrouter-contracts), tag `v1.4.0`. Files reviewed: `src/v14/UvRouter14.sol`, `src/v14/UvExecutor14.sol` and `script/v14/Deploy14.s.sol` (deployment and `CheckDeployed14`). Build: solc 0.8.38, legacy pipeline, optimizer at 1,000,000 runs, EVM version cancun, `bytecode_hash = "none"`.

Not in scope: the off-chain API that builds routes and step calldata, Permit2, and the pools, singletons and tokens a route calls. We tested against the real Permit2 and Base pools on a fork, but did not review their source.

## Deployment check

- **Our own build.** We built `src/v14/` and compared each runtime with `eth_getCode` at the address. With the immutables filled in (4 in the router, 3 in the executor) the bytes are equal. Each creation transaction's input is the build's init code followed by the constructor arguments below.
- **Configuration.** `CheckDeployed14` reads back the version, Permit2, the wrapped native token, the fee range, owner, fee recipient, pause state, timelock and the router/executor binding, then rebuilds both contracts at their addresses with the deployed constructor arguments and compares the runtime codehashes. It passes.
- **Fork tests against the deployed addresses**, `test/v14/ForkDeployedBase14.t.sol`: the same checks, and a swap through the deployed router that pays exactly the fee and leaves nothing in the router or the executor.

| Setting | Value |
|---|---|
| `VERSION` | `1.4.0` |
| `PERMIT2` | `0x000000000022D473030F116dDEE9F6B43aC78BA3` (canonical Permit2) |
| `WNATIVE` | `0x4200000000000000000000000000000000000006` (WETH) |
| `MIN_FEE_BPS` / `MAX_FEE_BPS` | 5 / 100 |
| `owner`, `feeRecipient` | `0x12Ca91ba0943945843A2773A8a34cc9cCd6d7f4e` |
| `TIMELOCK` / `GRACE` | 48 hours / 14 days |
| Executor `ROUTER` | `0xD955857b142066118F8cFad7d4e6D9669b80570B` |
| Router runtime codehash | `0x948f984dfe6a3326cdb58cda6bb81729bb33032b4f9b298d305c910c83c8e246` |
| Executor runtime codehash | `0xe890fa4a25989a3741d3fbf795433da56f338886ea77ae75564526b78f55cc15` |

## Method

- **Manual review** of both contracts, read adversarially: approval drains through arbitrary calls, malicious targets and tokens, callback spoofing, reentrancy, leftover approvals, fee bypass, native coin edge cases, the Permit2 witness, and the owner functions.
- **The repository's tests**: unit, adversarial, bounds and owner tests, fuzz tests at 1,000 runs, invariants at 256 runs and depth 32, and Base fork tests on real pools of every shape a route may use (Uniswap V2, V3 and V4, PancakeSwap V3, Aerodrome classic and Slipstream, Algebra, Solidly V3, Metric). At tag `v1.4.0` the `test/v14/` suites run 84 tests, all passing with a Base RPC set.
- **Regression tests** written for each issue below, kept in the repository.
- **Slither** 0.11.6: 47 results, all in by-design classes (listed below).

## Issues

| ID | Severity | Issue | Outcome |
|---|---|---|---|
| M-1 | Medium | The fee is `feeBps` of the output that reaches the router. Steps choose every recipient, so a caller writing their own steps can send most of the output elsewhere and pay the fee only on what passes through the router. A fee on the input would be bypassable the same way, and anyone can copy a route into their own contract. No open executor can make the fee unbypassable. | By design, documented. NatSpec and docs say the fee is taken from the output the router delivers. Routes from the uvstack API deliver the whole output through the router and set `minOut` from the quote, so a route around the router fails that `minOut`. Test: `Bounds14.test_fee_only_on_output_the_router_delivers`. |
| L-1 | Low | Grant functions missing from the executor's selector list (`increaseApproval`, a self-`delegatecall` `multicall` wrapping `approve`, and others) could leave an allowance from the executor. The holder could then take that token from the executor during a later swap in which it gets execution, bounded by that swap's `minOut`. | Fixed. Also refused: `increaseApproval`, `permit(address,address,uint256,uint256,bytes)`, Permit2-style `approve`, ERC-6909 `approve` and `setOperator`, three `multicall` forms and `batch(bytes[],bool)`. No list can be complete; `minOut` bounds what an unknown grant can take. Tests: `Bounds14.test_increaseApproval_refused`, `test_multicall_wrapped_approve_refused`, `test_unknown_grant_bounded_by_minOut`; `Adversarial14.test_drain_every_grant_selector_refused`; `Invariant14`. |
| L-2 | Low | The ERC-1820 registry was a permitted target. One step could make an attacker the executor's ERC-1820 manager for good, able to register ERC-777 hooks for it: a persistent block on ERC-777 tokens, or execution inside later swaps. | Fixed. The registry is refused as a target, and `setManager` and `setInterfaceImplementer` are refused on any target. Tests: `ForkGrants14.test_fork_erc1820_refused`, `test_fork_erc1820_selectors_refused_anywhere` (real Base registry). |
| L-3 | Low | `CheckDeployed14` compared values, not code, so a build with other settings would have passed. | Fixed. It rebuilds both contracts at the deployed addresses with the deployed constructor arguments and compares codehashes. Test: `ForkGrants14.test_fork_check_code` (a one-byte change in either contract fails). |
| I-1 | Info | Tokens sent to the router or the executor outside a swap go to the next caller who names them, fee-free if named as `tokenIn`. | Documented. Test: `Bounds14.test_stray_executor_balance_refunded_as_input`. |
| I-2 | Info | `unwrapNative` with `recipient = WNATIVE`: the recipient's balance does not change, so `minOut` reverts the swap. Nothing is stranded. | No change. Test: `Bounds14.test_unwrap_to_wnative_reverts`. |
| I-3 | Info | The fallback pays a V3-style callback's positive delta. It pays only the armed target, once, at most the step's amount, in the armed token; a `staticcall` (ERC-1271) hits the claim's transient write and reverts. | No change. Test: `Bounds14.test_executor_not_erc1271`; `ForkGrants14.test_fork_usdc_permit_1271_refused`. |
| I-4 | Info | Lock steps pay exactly the armed amount; a fake vault can keep that and nothing more. A hook delta that overcharges reverts, and a fabricated delta makes a real vault revert at the end of its lock. | No change. |
| I-5 | Info | The executor accepts native coin from anyone during `run`; that is only ever the current payer's transaction. | No change. |
| I-6 | Info | A constructor list of refused third-party contracts added little (users never approve the executor). | Removed; the constructor takes `(router, wnative, permit2)`. Test: `Router14.test_constructor_refusals`. |
| I-7 | Info | Amounts of 2^127 or more patched into an `int128` slot fail ABI validation in the pool. | No change; reverts. |
| I-8 | Info | The witness signs each step's `data` as a hash. Wallets cannot display it; integrators should check a route by simulation. | Documented in `SECURITY.md`. |
| I-9 | Info | Owner model: immediate pause that freezes nothing, 48 h timelock with a 14 day window for the fee recipient and ownership, two-step transfer, no renounce while paused. Queued changes survive an ownership transfer; an expired change must be cancelled before it is queued again; an owner can pause indefinitely. | No change. Tests: `Owner14`. |
| I-10 | Info | Deployment: executor first, router at the next nonce. Anything landing in between makes the router constructor's binding check revert, so no mismatched pair can go live. `MIN_FEE_BPS` was read from the environment with a default. | `MIN_FEE_BPS` is a constant (5) in `Deploy14.s.sol`. |
| I-11 | Info | `minOut` is measured on the recipient's balance change across the router's own delivery, so fee-on-transfer and rebasing outputs are measured as received. `tokenIn == tokenOut` and recipients 0, router and executor are refused. | No change. Test: `Bounds14.test_recipient_executor_and_router_refused`. |
| I-12 | Info | Gas griefing is limited to the payer's own transaction (at most 16 steps). Persistent third-party state written for the executor's address is limited to unknown grants (L-1), registries (L-2) and per-address token blocklists, which affect only that token. | Documented. |

Slither results, all by design: `arbitrary-send-eth` (only the payer's own native coin during `run`), `reentrancy-eth` and `reentrancy-benign` (guarded by the transient locks; external calls are the point of the executor), `incorrect-equality` (zero-balance checks), `uninitialized-local` (zero defaults), `missing-zero-check` on `executeChange` (checked in validation), `calls-loop`, `timestamp`, `assembly`, `low-level-calls`, naming.

## Paths checked with no issue

- **Theft from approvers.** The router pulls only `transferFrom(msg.sender, executor, amountIn)`. Permit2 is refused as `tokenIn` and as a step target, including inside lock bytes. The witness binds every swap field and every step field, with EIP-712 types in order (`Step`, `Swap`, `TokenPermissions`); the spender is the router; refunds go to the signer. No function takes a `from`.
- **The executor's own rights.** It holds no user approvals; `transfer` moves only its own balance; EIP-2612 and DAI-style permits, ERC-1271, and ERC-777 operator functions are refused. Multicall-style contracts that `call` act as themselves, not as the executor.
- **Callbacks.** Armed per step, caller equal to the target, cleared before paying; an unused callback reverts; kind and lock bytes are checked. No reentry into `run` (router only, lock) or the router (lock, refused target).
- **Transient state across two swaps in one transaction.** The armed caller is always cleared; stale amounts are unreachable without a new arm.
- **Native coin.** The router's `receive` accepts only the wrapped native token; the executor's only during `run`. WETH's 2,300-gas `transfer` is enough for both.

## Re-review

The fixes were re-reviewed before deployment: every new selector constant matches its signature; lock `swapData` goes through the same checks; the ERC-1820 registry has the same address and code on Base and BNB Chain; `CheckDeployed14` rebuilds at the deployed addresses and catches a one-byte change; fee recipient and owner are storage, so later owner changes do not break the code comparison. Nothing new was found in the contracts.

## Reproduce

```sh
git clone https://github.com/uvstarr97/uvrouter-contracts
cd uvrouter-contracts
git checkout v1.4.0
./setup.sh
forge build
BASE_RPC=<a Base RPC URL with historical state> forge test --match-path 'test/v14/*'
ROUTER=0xD955857b142066118F8cFad7d4e6D9669b80570B \
FEE_RECIPIENT=0x12Ca91ba0943945843A2773A8a34cc9cCd6d7f4e \
OWNER=0x12Ca91ba0943945843A2773A8a34cc9cCd6d7f4e \
  forge script script/v14/Deploy14.s.sol:CheckDeployed14 --rpc-url <a Base RPC URL>
```

To report a security problem, see [SECURITY.md](../SECURITY.md#reporting).
