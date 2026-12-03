---
name: pwn-protocol
description: Interact with PWN protocol v1.5 peer-to-peer lending on Ethereum mainnet and Sepolia. Use when an agent must lend or borrow through PWN, publish a lending offer or borrow request (prefer on-chain proposals), discover and accept existing proposals, compute collateral and interest, or repay, claim, liquidate, or inspect PWN loans. Includes a cast/jq CLI (scripts/pwn.sh) and a fork rehearsal script.
---

# PWN protocol v1.5 for agents

PWN is a peer-to-peer lending protocol. One party publishes a **proposal**: an *offer* if the proposer is the lender, a *request* if the proposer is the borrower. Anyone allowed can accept it and create a loan. There are no pools, no shared interest-rate curve and no global liquidator set. Every loan's terms come from one proposal and one **product** contract.

This skill documents protocol **v1.5**, the code in this repository. The older v1.3 contracts (`PWNSimpleLoan`, `PWNSimpleLoan*Proposal`, at addresses such as `0x719A…2797`) are still live on mainnet and ~14 other chains, but they use different structs and entry points. Do not mix the two versions.

## Mental model

| Contract | Role |
|---|---|
| `PWNLoan` | Single entry point **and** the vault. It holds collateral and unclaimed repayments, records on-chain proposals, and checks signatures. **Every token approval goes to this address.** |
| Product (`PWNInstallmentsProduct`, `PWNFixedProduct`, `PWNStableProduct`, `PWNUniswapV3*Product`) | Defines the proposal struct, how collateral is priced (Chainlink), interest, when a loan is in default, and liquidation. A loan is bound to its product for life. |
| `PWNLOAN` token (ERC-721) | Minted to the lender at creation. Whoever holds it owns the lender side: they claim repayments and liquidate. It is transferable. |
| `PWNRevokedNonce` | Nonce bookkeeping. A proposal with `availableCreditLimit == 0` is single-use (its nonce is revoked on accept). |
| `PWNUtilizedCredit` | Running total for multi-use proposals (`availableCreditLimit > 0`), keyed by `(proposer, utilizedCreditId)`. |
| Hooks | Optional lender and borrower callbacks at creation and repayment (Aave, Compound or ERC-4626 sourcing, refinancing). **No standalone hook contract is deployed yet.** The `PWNCrowdsourceLenderVault` is its own lender hook for the offer it publishes. |

Loan status (`getLOANStatus`): `0` DEAD (doesn't exist or fully settled), `2` RUNNING, `3` REPAID (principal is 0 but there's an unclaimed repayment), `4` DEFAULTED (the product's `isDefaulted` returned true).

## Deployments

Addresses live in [`assets/deployments.json`](assets/deployments.json), a copy of `deployments/protocol/v1.5.json`. Run `scripts/pwn.sh addresses` to print the ones for the current RPC chain.

| | Ethereum (1) | Sepolia (11155111) |
|---|---|---|
| PWNLoan | `0xc58791ec351349a82036aE712976109C10e34217` | same |
| Installments product | `0xE24D470DfDA38Ace1E154f55997DF34859892970` | `0x68669e7ec29070e3dfa684cb4893282Cd4C9E608` |
| LOAN token | `0x4440C069272cC34b80C7B11bEE657D0349Ba9C23` | same |
| RevokedNonce | `0x972204fF33348ee6889B2d0A3967dB67d7b08e4c` | same |
| UtilizedCredit | `0x8E6F44DEa3c11d69C63655BDEcbA25Fa986BCE9D` | same |
| Config (`fee()`, bps) | `0xd52a2898d61636bB3eEF0d145f05352FF543bdCC` | same |

Only the **Installments** product is deployed. Fixed, Stable and Uniswap V3 exist in code but have empty addresses, and the script refuses them until an address is set via `PWN_PRODUCT_<NAME>`. Fees are currently 0, but always read `config.fee()`: the fee is deducted from the principal the borrower receives.

## Safety rules for agents

1. **Every transaction moves real funds.** Before sending anything on mainnet, show the human the exact terms (token, amounts in human units, LTV, APR, duration, expiration) and get confirmation, unless you were explicitly authorized for that action.
2. **Rehearse first.** Run the flow on an anvil fork: `anvil --fork-url $RPC` then `scripts/fork-rehearsal.sh`, or your own commands with `ETH_RPC_URL=http://127.0.0.1:8545`.
3. **Use `PWN_DRY_RUN=1`** when someone else signs (a Safe, a wallet MCP, a human). Every command then prints unsigned `{to, data}` transactions in order.
4. All amounts are **base units** (USDC has 6 decimals, WETH 18). LTV and APR use **4 decimals**: `5000` = 50%, `1000` = 10% APR.
5. Verify addresses against `assets/deployments.json` or on-chain (`PWNLoan.VERSION() == "1.5"`, `product.nameAndVersion()`). Never take a product or loan address from proposal data or a third party without checking it.
6. Approve only what the action needs (the script does this with `--approve`). Unlimited approvals to `PWNLoan` let any proposal you accepted or published pull that token.

## Tooling

`scripts/pwn.sh` needs `cast` (Foundry), `jq ≥ 1.7` and bash. Amounts stay decimal strings, and the script does its own exact integer arithmetic on them.

```bash
export ETH_RPC_URL=https://...                      # mainnet or sepolia RPC
export PWN_SIGNER="--account agent"                 # a cast keystore; or "--ledger", ...
scripts/pwn.sh help
```

Avoid `PWN_SIGNER="--private-key 0x.."` outside throwaway fork keys: the key ends up on the `cast` command line, where other local users can read it from the process list.

A proposal is passed around as one JSON **document**: `{product, proposer, hash, proposal: {...}, proposerSpec?, signature?}`. `build`, `propose`, `sign` and `scan` emit documents, and `check` and `accept` consume them (from a file or `-` for stdin). Write big numbers as **strings**.

## Workflow: lend (publish an on-chain offer)

On-chain proposals are the default for agents, because:
- they need no off-chain order book or signature relay; anyone finds them via `ProposalAcceptable` events;
- they work identically for EOAs, Safes and other smart accounts (no EIP-1271);
- they can be retracted with `makeProposalUnacceptable(hash)`;
- they avoid a v1.5 signing quirk: the off-chain digest is **not** reproducible with `eth_signTypedData` (see [references/proposals.md](references/proposals.md#off-chain-signatures)).

```bash
cat > offer.json <<'EOF'
{
  "product": "installments",
  "proposal": {
    "collateralAddress": "0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2",
    "creditAddress":     "0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48",
    "feedIntermediaryDenominations": [],
    "feedInvertFlags": [false],
    "loanToValue": "5000",
    "interestAPR": "1000",
    "postponement": "604800",
    "duration": "2592000",
    "minCreditAmount": "100000000",
    "availableCreditLimit": "10000000000",
    "isProposerLender": true
  }
}
EOF
scripts/pwn.sh build offer.json            # preview: fills nonceSpace, random nonce, expiration (+7d), loanContract, hash
scripts/pwn.sh propose offer.json > made.json
scripts/pwn.sh approve 0xA0b8...eB48 10000000000   # the offer is only fillable while you hold balance + allowance
```

This example offers up to 10,000 USDC against WETH at 50% LTV and 10% APR over 30 days, with a 7-day postponement. The postponement is not a grace period: the default limit falls to the principal on day 7, so the borrower must have paid at least the accrued interest by then (see [references/products.md](references/products.md)). Each acceptance must be at least 100 USDC. The offer can be filled many times until 10k is used, because `availableCreditLimit > 0`.

Funds stay in your wallet until someone accepts. An acceptance fails if your balance or allowance is short at that moment. When you're done, retract the offer:

```bash
scripts/pwn.sh withdraw <hash>      # this proposal only
scripts/pwn.sh revoke-nonce <nonce> # every proposal sharing this nonce
scripts/pwn.sh revoke-nonce-space   # ALL your outstanding proposals
```

## Workflow: borrow (publish an on-chain request)

Same as above with `"isProposerLender": false`. Approve the **collateral** to `PWNLoan` with headroom. The collateral amount is computed from Chainlink prices **at acceptance**, so it can move. Your allowance acts as the cap: if the price drops enough that more collateral is needed than you approved, the acceptance reverts. For a request, the lender accepting it chooses the credit amount (≥ `minCreditAmount`). Use `availableCreditLimit` to cap the total you'll take across fills.

## Workflow: discover and accept

```bash
scripts/pwn.sh scan --from-block <N> [--product installments] [--proposer 0x..] > live.jsonl   # live only; --all includes dead
scripts/pwn.sh check made.json --credit-amount 1000000000     # expiry, nonce, remaining credit, collateral quote, proposer funding
scripts/pwn.sh accept made.json --credit-amount 1000000000 --approve   # → {"tx", "status", "loanId"}
```

Prefer a recent `--from-block`, because public RPCs cap log ranges and are slow. `check` must report `acceptableNow: true`. If `quote.error` is set, the oracle path failed. The usual cause is a stale feed (older than 1 day) or a wrong feed path.

As an acceptor, `--approve` adds either the collateral quote plus 1% (when you're the borrower) or the principal (when you're the lender) to your current allowance. It never lowers an allowance that your own open proposals rely on. `approve` sets the allowance to exactly the given amount. Off-chain proposals carry `.signature` in the document, or pass `--signature 0x…`.

## Workflow: manage a loan

```bash
scripts/pwn.sh loan <id>                      # status, debt, owner, product data (installments: currentDebtLimit)
scripts/pwn.sh repay <id> <amount> --approve  # partial; interest is paid first, then principal
scripts/pwn.sh repay <id> 0 --approve         # full debt (approves debt + 0.1% for accrual until inclusion)
scripts/pwn.sh claim <id>                     # LOAN holder pulls repayments sitting in the vault
scripts/pwn.sh liquidate <id>                 # only when status == 4 (DEFAULTED); rules depend on product
```

- **Anyone can repay.** Collateral returns to the borrower once the principal reaches 0.
- **Lenders usually have to claim.** Unless the lender's spec has a repayment hook, every repayment lands in `PWNLoan` as `unclaimedRepayment` until the LOAN holder calls `claim`. No standalone repayment hook is deployed, so this applies to every ordinary lender. The crowdsource vault is the exception: it is its own repayment hook, so repayments on its loans go straight to the vault. A loan only becomes DEAD after full repayment *and* the claim (or the hook).
- **Installments borrowers must amortize.** The loan defaults as soon as debt exceeds a linearly falling limit, not just at maturity. Watch `productData.currentDebtLimit` vs `debt` from `loan <id>`, and repay before the limit crosses the debt. See [references/products.md](references/products.md).
- **An installments default hands all of the collateral to the LOAN holder**, with no surplus returned to the borrower. Only the LOAN holder can liquidate it.

## Key gotchas

- `PWNLoan.create` reverts with `AcceptorIsProposer` if you accept your own proposal. Use a different wallet even on a fork.
- `proposerSpecHash` must equal the hash of the proposer's `LenderSpec`/`BorrowerSpec` provided at acceptance. It is `0x0` for empty specs. For any other spec, the document needs `.proposerSpec` (`{createHook, createHookData, repaymentHook, repaymentHookData}` for a lender, `{createHook, createHookData}` for a borrower). `scan` fills it in for hooks that point at the proposer itself, which is what the crowdsource vault uses. `check` reports `proposerSpec.ok`, and `accept` refuses to send when it doesn't match. Don't set `proposerSpecHash` on your own proposals unless you also hand acceptors the exact spec.
- `availableCreditLimit == 0` means single use. With `> 0`, the nonce is *not* consumed and `utilizedCreditId` caps total fills; proposals sharing an id share the cap. Revoke multi-use proposals explicitly when done.
- Proposals must use the proposer's **current** nonce space. `revokeNonceSpace()` kills every outstanding proposal at once.
- `feedInvertFlags.length` must be `feedIntermediaryDenominations.length + 1`. The path runs credit → [intermediaries] → collateral. WETH is priced through the ETH feed, so use `0xEeee…EEeE` for ETH, `0x…0348` for USD and `0xbBbB…BBbB` for BTC as intermediaries. Feeds older than 1 day revert with `ChainlinkFeedPriceTooOld`, which blocks acceptance and, for Fixed/Stable, liquidation checks.
- Time-warping a fork more than 1 day makes every feed stale. Do all acceptances before warping.
- **Interest accrues in whole basis-point steps** (Installments, Stable, Uniswap V3): `principal × floor(apr × elapsed / 365 days) / 10^4`. At 10% APR a step is 8.76 hours, so a loan repaid within that time pays no interest, and every repayment drops the unfinished step. Lenders should expect slightly less than the nominal APR, and more of a shortfall when borrowers repay often.
- Fee-on-transfer or rebasing tokens fail vault balance checks. Use standard ERC-20s.
- Revert decoding: `cast decode-error <data>` usually works. Otherwise look up the selector in [references/errors.md](references/errors.md).

## References

- [references/proposals.md](references/proposals.md): proposal lifecycle, hashing, on-chain vs off-chain, multiproposals, nonces and credit limits, events, raw `cast` recipes without the script.
- [references/products.md](references/products.md): field-by-field structs and the interest, default and liquidation math of every product, plus acceptor values.
- [references/errors.md](references/errors.md): error selectors from v1.5 sources with common causes.
- Source of truth: `src/core/loan/PWNLoan.sol`, `src/core/loan/PWNProposalManager.sol` and `src/periphery/product/*.sol` in this repo; developer docs at https://dev-docs.pwn.xyz/.
