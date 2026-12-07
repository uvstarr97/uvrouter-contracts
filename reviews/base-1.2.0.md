# Base contracts: internal review

UvRouter 1.2.0, UvPriceFloorEnforcer and UvSpendCapEnforcer on Base (chain 8453). Review date: 2026-12-07.

This is an internal review by the uvstack team, not an external audit. No outside firm has reviewed these contracts.

## Summary

We found no Critical, High, Medium or Low issue in the deployed contracts. This review records three Info items, all accepted and documented. The deployed bytecode is the build of the tagged source below.

Two reviews ran before deployment, one of the router and the price floor and one of the spend cap. Every finding from them was fixed or written into the usage rules before the contracts went live. They are listed under [Before deployment](#before-deployment).

| Review | Scope | Critical | High | Medium | Low | Info |
|---|---|---|---|---|---|---|
| [This review](#this-review) | The three deployed contracts, 2026-12-07 | 0 | 0 | 0 | 0 | 3 |
| [Router and price floor](#router-and-price-floor) | UvRouter 1.2.0 and UvPriceFloorEnforcer, 2026-11-27 | 0 | 1 | 2 | 2 | 7 |
| [Spend cap](#spend-cap) | UvSpendCapEnforcer, 2026-11-27 | 0 | 0 | 0 | 1 | 3 |

The UvRouter deployment on BNB Chain is a different contract version with its own [reviews](https://uvstack.xyz/docs/security/reviews/).

## Scope

| Contract | Address | Deployed at block |
|---|---|---|
| UvRouter 1.2.0 | `0x0Dc5Cf7AeD22AC4D0D03eC4f28227A1BCC571261` | 63,437,632 |
| UvPriceFloorEnforcer | `0x98ac73737236Ccf0ED7fFcc9cc351e784E5D8cE5` | 63,437,663 |
| UvSpendCapEnforcer | `0x6C805c7A51e975b7dBE5eAacEb51Bd3192334b6D` | 63,437,690 |

All three were deployed on 2026-11-28.

Source: [github.com/uvstarr97/uvrouter-contracts](https://github.com/uvstarr97/uvrouter-contracts), tag `v1.2.0`, commit `273ed59103ef5548e20553a7969fc5acb726606f`. Files reviewed: `src/UvRouter.sol`, `src/UvPriceFloorEnforcer.sol`, `src/UvSpendCapEnforcer.sol`, and `script/BaseConfig.sol`, which holds the constructor arguments. Build: solc 0.8.38, legacy pipeline, optimizer at 1,000,000 runs, EVM version cancun, `bytecode_hash = "none"`.

Not in scope: the off-chain services that build transactions and delegations (uvmcp, uvsign), the MetaMask Delegation Framework contracts, Chainlink, Permit2, and the DEX pools the router calls. We tested against the real framework, Permit2 and pools on a Base fork, but did not review their source.

## Deployment check

- **Sourcify.** All three contracts are verified on Sourcify for chain 8453, with runtime and creation bytecode both reported as `match`. Sourcify's stricter `exact_match` needs a metadata hash in the bytecode, and this build has none (`bytecode_hash = "none"`). The source files Sourcify holds are byte for byte the ones at commit `273ed59`.
- **Our own build.** We built commit `273ed59` and compared each runtime with `eth_getCode` at the address. With the immutables masked (5 in the router, 2 in the price floor) the bytes are equal. The spend cap has no immutables and is equal byte for byte.
- **Configuration.** `script/CheckDeployed.s.sol` reads back every immutable, venue and input cap against `BaseConfig` and compares the runtime code with the build. It passes for all three addresses.
- **Opcodes.** No runtime contains `DELEGATECALL`, `CALLCODE`, `SELFDESTRUCT`, `CREATE` or `CREATE2`. The router and the price floor contain no `SSTORE`: the router's storage is written only in its constructor, and its per-call state is transient. The spend cap's only storage write is its counter.

Configuration read from the chain:

| Setting | Value |
|---|---|
| `PERMIT2` | `0x000000000022D473030F116dDEE9F6B43aC78BA3` (canonical Permit2) |
| `WNATIVE` | `0x4200000000000000000000000000000000000006` (WETH) |
| `MAX_FEE_BPS` | 50, under the compiled ceiling of 100 |
| `FEE_RECIPIENT` | `0x2C3CB874A04deAdbb312430c53d3be0e94d4D252` |
| `OTHER_TOKEN_CAP` | 0: only the five listed tokens can be sold |
| `inputCap` per swap | WETH 6, USDC 10,000, cbBTC 0.16, USDbC 10,000, DAI 10,000 |
| Venues | Uniswap V2, SushiSwap V2, PancakeSwap V3, Uniswap V3, Aerodrome, and three Aerodrome Slipstream factories |
| `SEQUENCER_FEED` | `0xBCF85224fc0756B9Fa45aA7892530B47e10b6433` (Chainlink L2 sequencer uptime feed) |
| `GRACE_PERIOD` | 3,600 seconds |

## Method

- **Manual review** of the three contracts at commit `273ed59`, line by line, against the invariants below and the MetaMask Delegation Framework v1.3.0 caveat enforcer interface.
- **The repository's test suite**: unit tests, attack scenarios, the regression tests of earlier reviews, and fork tests. At tag `v1.2.0` with the new fork tests below added, 261 tests in 22 suites: 257 passed and 4 were skipped, the BNB Chain fork tests, which need a BNB Chain RPC endpoint. All Base fork tests ran.
- **Fuzz and invariant tests.** Fuzz tests run 1,000 times each and invariants 256 runs at depth 32. We reran the enforcer, invariant and Aerodrome suites at 10,000 fuzz runs and 1,000 invariant runs. The invariants: the router holds nothing after a swap; only the owner's own signatures spend; no mutation of a signed swap succeeds; the fee equals the signed rate; no delegated swap settles below the floor; spend never exceeds the cap; and what leaves the account equals what the cap counted.
- **New fork tests against the deployed addresses**, `test/ForkDeployedBase.t.sol`. They fork Base at block 67,100,000 and redeem delegations through the deployed DelegationManager from an EIP-7702 account, with both enforcers as top-level caveats on the root delegation. They check the deployed configuration; a swap at the floor (it settles, the cap counts it, the router's balances are unchanged); a swap one unit under the floor, to another recipient, or into an unlisted token (each refused); the cap across redemptions, including a reverted swap that rolls the counter back; try mode (refused); the sequencer down and inside its grace period (refused); a stale feed (refused); and a Permit2 swap with a changed recipient or fee (refused), then executed once as signed and refused on replay.
- **Chainlink** feed decimals and answer bounds, read from the aggregators on chain.

## Invariants checked

| Invariant | Result |
|---|---|
| Fee cap | Holds. `feeBps <= MAX_FEE_BPS` (50) is checked before any token moves, and the constructor refuses a `MAX_FEE_BPS` above 100. The fee is in the Permit2 witness and an explicit argument on the other two paths. It rounds down. |
| Recipient and `minOut` binding | Holds. On the Permit2 path, `tokenOut`, `minOut`, `recipient`, `unwrapNative`, `feeBps` and every hop are in the witness; changing any of them fails the signature. `minOut` is checked on the recipient's balance change, after the fee, token taxes and unwrapping. The recipient cannot be zero or the router. |
| Permit2 witness | Holds. The EIP-712 type string lists referenced types in order (`Hop`, `Swap`, `TokenPermissions`); `witnessHash` matches a manual encoding; the spender is the router; the nonce is single use and the chain is in Permit2's domain. |
| Where input comes from | Holds. Only from the Permit2 signer, from `msg.value`, or from `msg.sender`'s own allowance. The router never uses Permit2's allowance transfer, and refuses Permit2 itself as an input token. |
| Pools and callbacks | Holds. Pools are derived by CREATE2 from the venues fixed at construction and must have code. The V3 and Slipstream callback pays only the pool being swapped, at most the hop's input, and once. |
| No owner, admin or upgrade | Holds. No contract has an owner, a privileged function, a proxy, `DELEGATECALL` or `SELFDESTRUCT`. Every setting is an immutable or written once in the constructor. |
| No funds held | Holds. Unspent input, intermediates and any output residue go back to the payer in the same call; an intermediate refund pays the signed fee. Tokens sent to the router by mistake go to the next swap that touches them. ETH forced into it is stuck. |
| Reentrancy | Holds. All three entry points share one transient lock. |
| Price floor: the execution | Holds. Single call, default (reverting) execution type only; target equal to `terms.router`; value 0; selector `swapWithAllowance`. Batch, try, native and Permit2 calls are refused. |
| Price floor: the price | Holds. Both tokens must be listed with a feed. Each answer must be positive, with `updatedAt` non-zero, not in the future and within that token's `maxAge`. The sequencer must be up and past the grace period. `minOut` is compared with `amountIn` at feed prices less `toleranceBps`, by cross-multiplication with no rounding; overflow refuses. `floor()` returns the exact least passing `minOut`, rounded up. |
| Price floor: the recipient | Holds. `p.recipient` must be in `terms.recipients`, read from the struct the router pays, including with relocated struct offsets. |
| Price floor: terms | Holds. Router not zero, `toleranceBps` at most 500, `maxAge` at most 2 days, each token once, at least one recipient. Token plus feed decimals at most 54. |
| Spend cap: accounting | Holds. The counter is keyed by caller (the DelegationManager), delegation hash and token. `spent + amountIn <= cap` or the redemption reverts; a reverted execution rolls the counter back; several executions in one call count in order; re-delegations spend from the root's counter. A direct caller writes only under its own address. |
| Spend cap: terms | Holds. Router not zero, 1 to 16 tokens, each once, every cap above zero. |
| Calldata decoding | Holds. Both enforcers read the same `tokenIn`, `amountIn`, `tokenOut`, `minOut` and `recipient` the router reads, for any encoding the router accepts. `tokenIn` and `amountIn` are static head words at fixed offsets. An address word with dirty high bits is refused, as in the router. |

## Findings

### This review

| ID | Severity | Finding | Outcome |
|---|---|---|---|
| R-1 | Info | Neither enforcer restricts the route. A delegate key can send a swap through pools it controls and keep the difference between the market price and the floor. On a Base fork, 1,000 USDC sold for WETH through two V2 pairs of an attacker's own token, at a 300 bps tolerance, delivered about 300 bps less than the Chainlink value. Per swap the loss is bounded by `toleranceBps` plus the gap between the feed and the market; over a delegation, by the spend cap. | By design. The signing client should restrict intermediate tokens and use a tolerance near 100 bps. |
| R-2 | Info | Chainlink answer bounds. The ETH/USD and cbBTC/USD aggregators have a `minAnswer` of 1 and no `maxAnswer` that can bind. USDC/USD has a `maxAnswer` of 1.05 USD: if USDC traded above that, the floor for selling USDC would sit under the market. | Documented. |
| R-3 | Info | The price floor does not limit the length of its token list (the spend cap allows 16). A long list only costs the redeemer gas on each redemption, and the list is the delegator's own terms. | Accepted. |

### Before deployment

Both reviews ran on 2026-11-27, before deployment, and wrote their own tests, including fork tests against the real DelegationManager on Base. Where a finding describes the code, that code was changed before deployment.

#### Router and price floor

UvRouter 1.2.0 (the Aerodrome and Slipstream venues) and UvPriceFloorEnforcer. No exploitable issue in the router or in the enforcer's own math and decoding. The High and both Medium findings were about how the enforcer composes with other caveats in a delegation. Severities are the reviewer's.

| ID | Severity | Finding | Outcome |
|---|---|---|---|
| P-1 | High | The floor did not read the recipient. In a delegation with only target, method and floor caveats, a stolen delegate key could sell the user's tokens to its own address at a fair `minOut`. | Fixed. The terms carry a recipient list that the enforcer checks, and an empty list is refused. |
| P-2 | Medium | A recipient pin with the framework's fixed-offset calldata enforcer could be dodged by relocating the `SwapParams` struct. | Fixed in the enforcer, which decodes the recipient from the struct the router pays. Delegations that also pin tokens or hops at fixed offsets must pin the offset words as well. |
| P-3 | Medium | A floor inside a `LogicalOrWrapper` group can be skipped, because the redeemer picks the group. | Usage rule: the floor is a top-level caveat on the root delegation the user signs. |
| P-4 | Low | `toleranceBps` and `maxAge` had no upper bound. | Fixed: at most 500 bps and 2 days. |
| P-5 | Low | Base DAI liquidity was too thin for its oracle price to be realizable. | Configuration: the floor tokens are WETH, USDC and cbBTC. |
| P-6 | Info | No check that all feeds share a quote currency; a duplicated token used its first entry. | Duplicates are refused. Feeds must quote in USD, which is documented. |
| P-7 | Info | `floor()` accepted a zero router, unlike `beforeHook`. | Fixed. |
| P-8 | Info | The USDC/USD aggregator clamps at 1.05 USD. | Documented, see R-2. |
| P-9 | Info | Aerodrome stable pools' `getAmountOut` can panic on dust with skewed reserves. | Accepted: the swap reverts. |
| P-10 | Info | An unknown venue index on a chain with no venues of that kind panicked instead of reverting with `BadPath`. | Fixed. |
| P-11 | Info | The deployment check read only getters, so a look-alike contract would pass. | Fixed: it also compares runtime code with the build, immutables masked. |
| P-12 | Info | A passing swap can still lose up to the tolerance plus the feed lag, with the fee inside `minOut`. | By design, see R-1. |

#### Spend cap

UvSpendCapEnforcer. No way found to sell over the cap: not through several executions, re-entry, re-delegation, revert and retry, non-canonical encoding, or batch, try, native or Permit2 calls. Severities in this table are as we rate them now.

| ID | Severity | Finding | Outcome |
|---|---|---|---|
| S-1 | Low | Two cap caveats on one delegation share one counter, so each swap counts twice and the budget halves. It fails safe, but a wallet showing the remaining budget would be wrong. | Usage rule: one cap caveat per delegation. |
| S-2 | Info | The `delegator` in the `Spent` event is the delegator of the link that carries the caveat, which on a re-delegation is not the account whose tokens moved. | Documented. Read `spent()` for the remaining budget. |
| S-3 | Info | Anyone can call `beforeHook` and emit `Spent` under their own address as the `delegationManager` topic. | Documented: filter events on the real DelegationManager. |
| S-4 | Info | The terms and their duplicate check are decoded on every redemption, with no limit on the list. | Fixed: at most 16 tokens. |

## Known limitations

**Router**

- The per-swap input cap bounds one call, not one transaction or a total volume.
- A standing ERC-20 approval to the router is exposed up to its size if `swapWithAllowance` were ever found exploitable. Exact approvals are safer.
- Tokens sent to the router by mistake go to the next swap that touches them. ETH forced into it is stuck.
- The fee rounds down, and a signer may choose a fee of 0. Anyone can emit `Swapped` with tokens and pools of their own, so accounting must filter on known tokens.
- A V3 swap has no price limit, so exhausting a thin pool can burn gas. The submitter pays it, and `minOut` still applies.

**Price floor**

- A passing swap can lose up to `toleranceBps` plus the gap between the feed and the market (up to the feed's deviation threshold within a heartbeat). The router fee is inside `minOut`.
- It reads each token's `decimals()` at hook time, and cannot check that every feed quotes in USD.

**Spend cap**

- The cap is for the lifetime of a delegation, with no period. For a period, use a time-limited delegation and sign a new one.
- Each delegation has its own counter, so the real budget is the sum over live delegations. Revoke a delegation before signing its replacement.
- The cap binds only delegations that include it, and counts `amountIn`. With a fee-on-transfer, sender-taxed or rebasing input token, the amount that leaves the account can differ.

## Trust assumptions

- **Chainlink.** We trust the feed operators to report within their stated deviation and heartbeat, and the proxy owners not to point a feed at a bad aggregator. The enforcer refuses a stale, zero or negative answer, but cannot detect a wrong one. The `maxAge` per token is the feed's heartbeat plus 30 minutes.
- **The Base sequencer.** We trust Chainlink's L2 sequencer uptime feed. While it reports the sequencer down, and for one hour after it comes back, every delegated swap under the floor is refused.
- **MetaMask Delegation Framework v1.3.0.** We rely on the DelegationManager to call `beforeHook` before the execution, with itself as `msg.sender`, the hash of the delegation that carries the caveat, and the single-call encoding `target ‖ value ‖ calldata`. We tested this against the deployed DelegationManager on a Base fork, and did not review its source. The enforcers are safe only as top-level caveats on the root delegation the user signs, alongside the framework's target and method caveats for the router and `swapWithAllowance`.
- **Venues and Permit2.** The router trusts the factories and init code hashes fixed at construction, the pools' own pricing, and the canonical Permit2. Aerodrome governs the Slipstream fee modules, which can change a pool's fee; `minOut` still applies.

## Reproduce

```sh
git clone https://github.com/uvstarr97/uvrouter-contracts
cd uvrouter-contracts
git checkout v1.2.0
./setup.sh
forge build
BASE_RPC=<a Base RPC URL> forge test
ROUTER=0x0Dc5Cf7AeD22AC4D0D03eC4f28227A1BCC571261 \
ENFORCER=0x98ac73737236Ccf0ED7fFcc9cc351e784E5D8cE5 \
SPEND_CAP=0x6C805c7A51e975b7dBE5eAacEb51Bd3192334b6D \
  forge script script/CheckDeployed.s.sol --rpc-url <a Base RPC URL>
```

`test/ForkDeployedBase.t.sol` was added with this review, after the `v1.2.0` tag; the contracts and the build are unchanged.

To report a security problem, see [SECURITY.md](../SECURITY.md#reporting).
