# Security

## Reporting

Report privately through GitHub: **Security** tab, **Report a
vulnerability**. Do not open a public issue for anything exploitable.
Include the contract, the call sequence and, if you can, a forge test.

Scope: `src/UvRouter.sol`, `src/UvPriceFloorEnforcer.sol` and
`src/UvSpendCapEnforcer.sol`, as deployed on Base at the addresses in
`README.md`. The scripts and tests are useful context but out of scope,
except where `CheckDeployed.s.sol` could report a wrong deployment as correct.

## UvRouter

### Design

Input arrives one of three ways:

1. `swapWithPermit2`: a Permit2 `permitWitnessTransferFrom` signature. It is
   single use and binds token, amount, nonce, deadline, spender (this
   contract) and a witness covering every swap parameter: `tokenOut`,
   `minOut`, `recipient`, `unwrapNative`, `feeBps` and the hops. Hops are a
   typed EIP-712 `Hop[]`, so a wallet shows each one.
2. `swapNative`: native ETH sent with the call, wrapped to WETH.
3. `swapWithAllowance(tokenIn, amountIn, p, deadline)`: an ERC-20
   `transferFrom(msg.sender, firstStop, amountIn)`. `from` is not a
   parameter. `tokenIn == PERMIT2` is refused.

A hop is `(kind, venue, fee, tokenOut)`, never an address. Kinds: 0 V2 pair,
1 V3 pool, 2 Aerodrome volatile, 3 Aerodrome stable, 4 Slipstream CL (`fee`
carries the tick spacing). Pool addresses:

- V2: `CREATE2(factory, keccak256(abi.encodePacked(t0, t1)), initCodeHash)`
- V3: `CREATE2(deployer, keccak256(abi.encode(t0, t1, fee)), initCodeHash)`
  (PancakeSwap V3 uses its PoolDeployer, not its factory)
- Aerodrome: `CREATE2(factory, keccak256(abi.encodePacked(t0, t1, stable)), cloneHash)`
- Slipstream: `CREATE2(factory, keccak256(abi.encode(t0, t1, int24 tickSpacing)), cloneHash)`

`cloneHash` is the init-code hash of an EIP-1167 clone of the factory's
implementation. Every derived address must have code. An index past its
venue list reverts `BadPath`.

V2 and Aerodrome hops are pair-style: input goes straight to the pool, the
amount is the pool's balance minus its reserve, and the output is the V2
formula with the venue's fee, or Aerodrome's own `getAmountOut`. V3 and
Slipstream hops call `pool.swap` with the min/max sqrt price limit; the
callback pays only if `msg.sender == _expectedPool` (transient, set just
before the call, only ever a derived address, cleared on first use), and
pays at most `amountIn`. A pool that asks for more, calls back twice or never
calls back makes the swap revert.

Fee: `p.feeBps` of the output and of leftover intermediates, to the
immutable `FEE_RECIPIENT`. Above `MAX_FEE_BPS` (50 on Base, at most
`FEE_BPS_CEILING` = 100) it reverts before any external call.

`minOut` (must be > 0) is checked against the recipient's balance change,
after the fee, after any transfer tax, and on the native balance when
unwrapping. Refunds to the payer: unswapped input in full; a leftover
intermediate less the signed fee; any `tokenOut` still held after delivery
(rebasing or reflection residue). A path may not return to its input token.

Per-swap input caps per token are immutable. `OTHER_TOKEN_CAP = 0`, so
unlisted input tokens are refused. One transient lock covers all entry
points and both V3 callbacks.

No owner, admin function, pause, upgrade, `delegatecall`, `selfdestruct`,
arbitrary call target or arbitrary calldata.

### Threat model

| Actor | Can | Cannot |
|---|---|---|
| Anyone holding a user's Permit2 signature | Submit it unchanged, including before the user. They pick the moment within the deadline, so the price can be anywhere down to `minOut`; the transaction that originally carried the signature then reverts on the used nonce. | Change any signed field, replay it (Permit2 nonce), or use it on another router (spender bound). |
| Caller A against user B's approval | Nothing | The only `transferFrom` has `from = msg.sender`. Permit2 `AllowanceTransfer` is never called, so a standing Permit2 allowance to the router is unreachable. |
| A fake pool or spoofed callback | Nothing | Hops carry no address; the callback is pinned to the derived pool, once, at most `amountIn`. |
| A genuine Aerodrome pool or its fee manager | Price the swap with its own `getAmountOut` and current fee; pause swaps | Take more than reached it (the pool's K check rejects an over-quote); deliver under `minOut`. |
| A malicious token the user chose | Hurt the swap that uses it: fake balances, tax, revert | Re-enter (lock), or reach other users' funds (router holds nothing between transactions). |
| A validator moving the timestamp | Shift the deadline by seconds | Change the outcome below `minOut`. |
| The deployer | Choose constructor values once | Change anything afterwards. There is no privileged role. |
| Anyone building their own transaction | Sign or pass any `feeBps` from 0 to `MAX_FEE_BPS` | Make anyone else pay a fee they did not sign. |
| A compromised or buggy transaction builder (the off-chain API that prepares what users sign) | Choose every value the user signs: recipient, `minOut`, fee up to the max, hops through any real pool including one it seeded, token and amount. A user who signs without reading can lose the whole swap, at most one cap per signature. | Spend without a signature, more than the signed amount, or after the deadline. Every chosen value is a readable field in the wallet. |

The contract cannot tell a fair `minOut` from an unfair one. It has no
price oracle, and an on-chain "maximum deviation from the quote" would need
one or would bind a number the same builder chose. Clients must compare
`minOut` with their own price before asking for a signature. `minOut` is a
raw integer in base units.

### Every external call

| Where | Call | Target |
|---|---|---|
| `swapWithPermit2` | `PERMIT2.permitWitnessTransferFrom(permit, (firstStop, amount), owner, witness, WITNESS_TYPE_STRING, sig)` | Immutable Permit2. `firstStop` is the first pair or this contract. |
| `swapNative` | `WNATIVE.deposit{value}` | Immutable WETH |
| `swapWithAllowance` | `tokenIn.transferFrom(msg.sender, firstStop, amountIn)`, no return value required | The input token, never Permit2 |
| V2 hop | `pair.getReserves()`, `pair.swap(out0, out1, to, "")` | Derived pair (empty data, no flash callback) |
| Aerodrome hop | `pool.getReserves()`, `pool.getAmountOut(amountIn, tokenIn)`, `pool.swap(out0, out1, to, "")` | Derived pool (empty data, no hook) |
| V3 / Slipstream hop | `pool.swap(to, zeroForOne, amountIn, limit, "")` | Derived pool |
| Callback `_payPool` | `tokenIn.transfer(pool, owed)`, `owed <= amountIn` | Token of the hop in progress |
| Delivery | `WNATIVE.withdraw(net)`, `recipient.call{value: net}("")` | WETH; the recipient the payer chose. `minOut` is checked after this call. |
| `_transfer` | `token.transfer(to, amount)`, no return value required | Path tokens: fee, output, refunds |
| `_balanceOf` | `token.balanceOf(who)` | Path tokens |

`forge inspect UvRouter methodIdentifiers` lists the external surface. Any
new selector needs a new review.

### Compiler

solc 0.8.38, legacy pipeline (no via-IR), optimizer 1,000,000 runs, EVM
`cancun`, `bytecode_hash = "none"`. 0.8.38 was the first release with an
empty known-bug list; for earlier releases, `YulOptimizerKnowledgeBaseStaleBookkeeping`
could apply without via-IR, and `TransientStorageClearingHelperCollision`
applies to via-IR builds using transient storage on 0.8.28 to 0.8.33.

Permit2 (tests only) is compiled via-IR; `foundry.toml` restricts only the
two files that need it, since forge extends a restriction to importers.
`test_build_uvRouterIsNotViaIr` fails if UvRouter's metadata says `viaIR`.

## UvPriceFloorEnforcer

MetaMask Delegation Framework v1.3.0 caveat. Problem it addresses: a
delegate key (an automated agent, say) that can call
`swapWithAllowance` picks `minOut`, so a stolen key can sell the whole
budget through a thin pool with `minOut = 1`. On a Base fork, 3 WETH went
through a thin SushiSwap pair for 1,081 USDC under a delegation without the
floor.

`beforeHook` reverts unless all hold:

1. Mode is single call, default (reverting) exec type.
2. The execution is `swapWithAllowance` on `terms.router`, value 0.
3. If `SEQUENCER_FEED != 0`: the L2 sequencer feed answers 0 (up),
   `startedAt != 0`, and it has been up longer than `GRACE_PERIOD` (3,600 s
   on Base).
4. `tokenIn` and `tokenOut` (decoded from calldata) are in the terms. Each
   feed answer is > 0, `updatedAt` is non-zero, not in the future, and at
   most that token's `maxAge` old.
5. `p.recipient`, decoded from the same struct the router pays, is in
   `terms.recipients`.
6. `minOut * priceOut / 10^(decOut + feedDecOut) >= amountIn * priceIn /
   10^(decIn + feedDecIn) * (1 - toleranceBps / 10000)`, by
   cross-multiplication without rounding. Overflow reverts.

Terms: `abi.encode(Terms{router, toleranceBps, TokenFeed[]{token, feed,
maxAge}, address[] recipients})`. `BadTerms` for router 0, `toleranceBps >
500`, `maxAge > 2 days`, a token listed twice, or no recipients. Decimals sum
at most 54. All feeds must share a quote currency (USD); the enforcer cannot
check that. `floor(terms, tokenIn, tokenOut, amountIn)` applies the same
terms checks and returns the least passing `minOut`.

Base floor tokens: WETH (ETH/USD, 1,200 s heartbeat), USDC (USDC/USD,
86,400 s), cbBTC (cbBTC/USD, 1,200 s), `maxAge` = heartbeat + 1,800 s
(`BaseConfig.floorTokens()`). USDbC has no feed of its own. DAI has a feed
but too little Base liquidity for its oracle price to be realizable.

Why read `minOut` from calldata instead of the delegator's balance: the
router already checks `minOut` on the recipient's balance change (after fee,
tax and unwrap), so it covers recipients other than the delegator; there is
no state across hooks for anything else to move; and on a re-delegation the
hook's `_delegator` is not the executing account, while calldata is the same
at every link.

It relies on Solidity's `abi.decode` reading the same `tokenIn`,
`amountIn`, `tokenOut`, `minOut` and `recipient` that the router's decoder
reads, including for non-canonical offsets (tested with a decoy struct at
the canonical offset). `swapNative`, `swapWithPermit2`, batch and try modes
are refused.

What a passing swap can still lose: `toleranceBps`, plus the feed-to-market
gap (up to the feed's deviation threshold within a heartbeat), with the
router fee inside `minOut`. Across a budget, that fraction of the budget,
however it is split. Around 100 bps tolerance is the intended setting.

Composition rules. The enforcer bounds price and recipient. It is safe only
inside a delegation that also:

- pins the calldata offset words (byte 68 = `0x80` for SwapParams, byte 292
  = `0xc0` for hops) if it uses fixed-offset `AllowedCalldata` pins for tokens
  or hops; otherwise a relocated struct dodges those pins. The enforcer itself
  decodes like the router and does not depend on this.
- has the floor as a top-level caveat, never inside a `LogicalOrWrapper`
  group: the redeemer picks the group in unsigned args, so a floor in one
  group is skipped by choosing another.
- puts the floor on the root delegation the user signs. On a re-delegation it
  binds only what the intermediate signer chose.
- keeps AllowedTargets, AllowedMethods, ValueLte 0, LimitedCalls and
  Timestamp, with `terms.router` equal to the AllowedTargets pin.

## UvSpendCapEnforcer

Same framework. Problem: under a delegation the budget per token is the
delegator's ERC-20 allowance to the router, and any later approval (by
another app, say) raises it. No constructor arguments, no immutables, no
external calls.

`beforeHook` reverts unless all hold:

1. Mode is single call, default exec type.
2. Execution is at least 120 bytes, target `terms.router`, value 0,
   selector `swapWithAllowance`.
3. `tokenIn` and `amountIn` are the head words at calldata offsets 4 and 36.
   Both are static, so the router's decoder reads them at the same place for
   any encoding it accepts. Dirty high bits in the address word revert.
4. `tokenIn` is in the terms.
5. `spent[msg.sender][delegationHash][tokenIn] + amountIn <= cap`; then the
   counter is written and `Spent` is emitted.

The other hooks are empty; redeemer `args` are ignored. Terms:
`abi.encode(Terms{router, TokenCap[]{token, cap}})`, at most `MAX_TOKENS`
(16). `BadTerms` for router 0, an empty list, a duplicate token, or a zero
cap. The counter is keyed by `msg.sender` first, so a direct caller writes
only under its own address.

Why `amountIn`: the router pulls exactly that from the delegator.

No period: a lifetime cap is the maximum loss. For periods, use Timestamp
plus a new delegation per period (new hash, new counter).

Cases considered:

- Reverted execution: hooks and execution run in one frame of
  `redeemDelegations`; in the default exec type a revert rolls the counter
  back. Several executions in one call count in order and revert together.
- Batch and try modes are refused (try mode would charge budget for failed
  executions).
- Re-entrant redemption of the same delegation from inside the swap sees the
  outer amount already counted; the router's lock refuses the inner swap
  anyway.
- Fee-on-transfer input counts at `amountIn`; a token taking an extra fee
  from the sender beyond `amount` would leave more than counted.
- Unswapped input refunded to the delegator stays counted (conservative).

Composition rules:

- Top-level caveat on the root delegation. Inside a `LogicalOrWrapper` the
  redeemer skips it, and when it runs there the counter is filed under the
  wrapper's address. On the root, every re-delegation spends from the root's
  counter.
- One live capped delegation per account and delegate. Each new delegation
  has a fresh counter; the real budget is the sum over live delegations.
  Revoke (`disableDelegation`) before signing a replacement. Re-enabling
  resumes the old counter.
- The cap binds only delegations that include it. The allowance remains
  usable by other delegations on the same account and by the user directly.
- One cap caveat per delegation: two would both count every swap (fails
  safe, halves the budget).
- With the price floor, both at the top level of the root: loss is bounded
  by about cap times (tolerance + oracle gap). Caveat order does not matter.
- List sell tokens only; caps are in base units. Avoid fee-on-transfer,
  sender-taxed and rebasing tokens.
- Read `spent()` for the remaining budget. Anyone can emit `Spent` under
  their own address as the `delegationManager` topic, and `delegator` is
  the delegator of the link carrying the caveat; filter on the real
  DelegationManager.

### Threat model (enforcers)

| Actor | Can | Cannot |
|---|---|---|
| A stolen delegate key, floor and cap applied as above | Choose amount, venue, route and `minOut` at or above the floor; sell up to the cap per token over the delegation's life | Sell below the floor; pay an unlisted recipient (even with a relocated struct); sell over the cap via multiple executions, re-entry, re-delegation, revert-and-retry, non-canonical encoding, batch/try/native/Permit2; trade a token without a feed in the terms; act while the sequencer is down or a feed is stale |
| Another app raising the router allowance | Raise what the account and any delegation without the cap can spend | Raise a capped delegation's budget |
| Anyone calling `beforeHook` directly | Write counters under their own address | Touch the DelegationManager's counters |
| The redeemer via `args` | Nothing | `args` are ignored |
| Chainlink feed operators | Report a wrong price within their trust model; stop updating | Be used stale (past `maxAge` the swap is refused); report <= 0 |

## Out of scope

- Venues other than V2-style pairs, Uniswap/PancakeSwap V3, Aerodrome classic
  and Slipstream. No V4, Algebra, Curve, DODO or RFQ.
- V2 forks with per-pair fees: one fee per venue. A fee set too low makes the
  pair's K check revert, so this fails safe.
- Split routes, exact-output swaps, more than 4 hops.
- The off-chain service that builds transactions and typed data.

## Known limitations

- A bug in the router can touch only the swap being executed: its input (at
  most one cap) and the output passing through. The bound is per call; one
  transaction can contain many calls.
- A standing ERC-20 approval to the router is exposed up to its size if
  `swapWithAllowance` were ever found exploitable. Exact approvals are
  recommended.
- Tokens donated to the router go to the next swap that touches that token.
- Forced ETH (selfdestruct, coinbase) is stuck. Nobody can take it.
- The fee rounds down; below `10000 / feeBps` base units of output it is 0.
- The fee has a ceiling and no floor; anyone building their own transaction
  can sign 0.
- Anyone can emit `Swapped` with self-made tokens and pools. Off-chain
  accounting must filter on known tokens and read the event's `fee` field.
- Exhausting a thin V3 pool can burn gas (no price limit); the submitter pays.
- Aerodrome stable `getAmountOut` can panic on dust with skewed reserves
  (fails safe).
- The USDC/USD aggregator clamps at a maxAnswer of 1.05e8; in a USDC spike the
  floor for selling USDC is lower than the market.
- The floor reads token `decimals()` at hook time. A token that changes its
  decimals would move the floor.

## Open questions for an auditor

1. Is the `_expectedPool` lifecycle sound across mixed paths, including a
   Slipstream fee module that makes external calls during a swap?
2. Witness completeness: does any `SwapParams` field reach execution without
   being signed? `feeBps` must be the only rate used by delivery and refunds.
   EIP-712 type string order (`Hop`, `Swap`, `TokenPermissions`).
3. Aerodrome stable `getAmountOut` against the K check for every decimals
   pair. Can it exceed what `swap` accepts, and is that reachable by a
   donation?
4. Fee-on-transfer input into an Aerodrome first hop, against a real pool
   whose `swap` sends fees to its PoolFees contract.
5. Who can change the Slipstream fee modules, and can a module do anything
   but set the fee?
6. Is there any `swapWithAllowance` encoding the router's decoder accepts
   where `abi.decode` in the floor reads different values (dangerous), or
   reverts (fail-safe)? Are `tokenIn`/`amountIn` always the head words at 4
   and 36?
7. Framework v1.3.0: does `beforeHook` always run before the execution with
   `msg.sender` = DelegationManager and the hash of the delegation carrying
   the caveat? Is the hash stable across redemptions of one signed
   delegation? Are there forwarders other than `LogicalOrWrapper`?
8. Does `ExecutionLib.decodeSingle` slice target `[0:20]`, value `[20:52]`,
   calldata `[52:]` exactly as the enforcers read them?
9. Chainlink min/max answer bounds and deviation thresholds for the Base
   feeds.
10. Is refusing only Permit2 as `tokenIn` enough, or could another contract
    have granted this router rights?

## Reviews

Four internal review rounds; no external audit yet.

- Rounds 1 and 2: two independent reviews of the router. Fixed: the route
  was signed as a hash (now a typed `Hop[]`), a fee bypass via a self-made
  dust pool as last hop, rebasing output residue, and signature length for
  contract wallets and 7702 accounts. Others are under known limitations.
  Regression tests: `test/AuditA.t.sol`, `test/ReviewB*.t.sol`.
- Round 3: the per-swap signed fee (`test/ReviewC.t.sol`). Found the
  accidental via-IR build described under Compiler; no way for anyone but
  the signer to change the fee or charge above `MAX_FEE_BPS`.
- Round 4: Aerodrome/Slipstream support, the price floor and the spend cap.
  No exploitable bug in the router or the enforcers' math or decoding.
  Composition findings led to the recipient list, the terms bounds, the
  duplicate-token check and the rules above. `CheckDeployed` now compares
  runtime code, not only getters. Tests: `test/PriceFloor.t.sol`,
  `test/ForkBase.t.sol`, `test/SpendCap.t.sol`, `test/ForkSpendCap.t.sol`.

Invariants (`Invariant.t.sol`): router holds nothing, only own signatures
spend, no attack succeeds, fee is exactly the signed rate. Fork tests run
real routes on Base and BSC and redemptions through the real
DelegationManager with an EIP-7702 account.

Slither 0.11.6 on the router: no open results (reentrancy, unused-return,
calls-loop and arbitrary-send-eth findings triaged as by design).
