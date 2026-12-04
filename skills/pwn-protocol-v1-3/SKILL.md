---
name: pwn-protocol-v1-3
description: Interact with PWN protocol v1.3, the live peer-to-peer lending contracts (PWNSimpleLoan plus the Simple, List, Elastic, Elastic Chainlink and Dutch Auction proposal contracts) on Ethereum and 13 other EVM chains. Use when an agent must create, sign (EIP-712 or multiproposal) or publish on-chain a PWN loan offer or request; find, check or accept a proposal; compute collateral, interest or repayment; repay, claim, extend, refinance or revoke PWN v1.3 loans and nonces; decode PWN reverts; or integrate with viem, Foundry cast or the PWNDAO pwn-sdks.
---

# PWN protocol v1.3

PWN is peer-to-peer lending with fixed terms. There are no pools, no interest-rate curve and no price liquidations.

- A **proposal** is signed or posted by one party:
  - an **offer** (`isOffer = true`) when the proposer is the **lender**;
  - a **request** (`isOffer = false`) when the proposer is the **borrower**.
- Anyone allowed can accept a proposal by calling `PWNSimpleLoan.createLOAN`. That call:
  - escrows the collateral in the loan contract;
  - sends the credit (any ERC-20) to the borrower;
  - mints an ERC-721 **LOAN token** to the lender.
- The borrower repays the full debt before `defaultTimestamp` and gets the collateral back. Otherwise the LOAN holder claims the collateral.

This skill covers **v1.3**, which is the `master` branch of `PWNDAO/pwn_protocol`.

**Last verified:** 2026-12-04, against `master` at `4f6c851`, by running `scripts/rehearsal.ts` on an Ethereum mainnet fork and reading mainnet state. The feeds and pool adapters that the references list "when last verified" are a snapshot from that check: confirm them on-chain before relying on them. To refresh the skill, copy the repo's `deployments/protocol/v1.3.json` over `assets/deployments.json`, rerun the rehearsal and update this line. Check that `PWNSimpleLoan.VERSION()` returns `"1.3"`.

The public docs (dev-docs.pwn.xyz) mix in v1.2 material (permits) and v1.4 material (`acceptorController`). Where they disagree with this skill or the Solidity source, the source wins. See [references/sdk-api-docs.md](references/sdk-api-docs.md#docs-vs-v13).

## Contracts (same address on every chain unless noted)

| Contract | Address | Role |
|---|---|---|
| `PWNSimpleLoan` | `0x719A69d0dc67bd3Aa7648D4694081B3c87952797` | The entry point (`createLOAN`, `repayLOAN`, `claimLOAN`, `extendLOAN`). It is also the vault. **Every ERC-20/721/1155 approval goes here.** |
| `PWNSimpleLoanSimpleProposal` v1.3 | `0xe624E7D33baC728bE2bdB606Da0018B6E05A84D9` | Fixed collateral and credit. |
| `PWNSimpleLoanListProposal` v1.3 | `0x7160Ec33788Df9AFb8AAEe777e7Ae21151B51eDd` | Any NFT id from a whitelist (merkle root) or a whole collection. |
| `PWNSimpleLoanElasticProposal` v1.1 | `0xeC6390D4B22FFfD22E5C5FDB56DaF653C3Cd0626` | The acceptor picks the credit amount; collateral follows a fixed ratio. |
| `PWNSimpleLoanElasticChainlinkProposal` v1.0 | **per chain**, see [assets/deployments.json](assets/deployments.json) (mainnet `0xBA58E16BE93dAdcBB74a194bDfD9E5933b24016B`) | The acceptor picks the credit amount; collateral = Chainlink value / LTV. |
| `PWNSimpleLoanDutchAuctionProposal` v1.1 | `0x1b1394F436cAeaE139131E9bca6f5d5A2A7e1369` | The credit amount moves linearly over time. |
| `PWNLOAN` (ERC-721) | `0x4440C069272cC34b80C7B11bEE657D0349Ba9C23` | Lender position. Transferable; the holder receives repayment or the collateral. |
| `PWNRevokedNonce` | `0x972204fF33348ee6889B2d0A3967dB67d7b08e4c` | Nonce spaces and revocation. |
| `PWNUtilizedCredit` | `0x8E6F44DEa3c11d69C63655BDEcbA25Fa986BCE9D` | Used credit of multi-use proposals per `(proposer, utilizedCreditId)`. |
| `PWNConfig` | `0xd52a2898d61636bB3eEF0d145f05352FF543bdCC` | `fee()` in bps (max 1000), pool adapters, state-fingerprint computers. |
| `PWNHub` | `0x37807A2F031b3B44081F4b21500E5D70EbaDAdd5` | Access tags. A proposal contract is valid only if it has the `PWN_LOAN_PROPOSAL` tag. |

**Chains:**
- Ethereum 1, Optimism 10, BSC 56, Gnosis 100, Polygon 137, Sonic 146, Base 8453, Arbitrum 42161, Celo 42220, Linea 59144 and Sepolia 11155111 have the full set.
- Unichain 130, World Chain 480 and Ink 57073 have **no Elastic Chainlink proposal**.
- `deployments.json` also lists:
  - Cronos 25, outside the README's chain list, with the loan and every proposal except Elastic Chainlink. Verify on-chain before using it.
  - Unichain Sepolia 1301, with **no loan or proposal contracts** (zero addresses). Do not use it.
- `proposalContract()` in `scripts/pwn-v1.3.ts` throws for chains outside `V1_3_CHAINS`.
- The protocol fee (`config.fee()`, in bps, max 10%) is governable. Always read it: the fee is deducted from the credit the borrower receives, but the borrower still owes the full principal.

## Units (the most common source of bugs)

| Field | Unit | Example |
|---|---|---|
| Token amounts | base units | 1000 USDC = `1000000000` |
| `accruingInterestAPR` (uint24) | **2 decimals** | `1000` = 10.00% APR. Max `16_000_000` |
| `loanToValue` (Elastic Chainlink) | **4 decimals** | `7500` = 75% |
| `creditPerCollateralUnit` (Elastic) | credit base units per collateral base unit × **1e38** | 1500 USDC/WETH = `1500e6 * 1e38 / 1e18` |
| `fixedInterestAmount` | credit base units | Owed in full even if the loan is repaid immediately |
| `durationOrDate` (uint32) | `≤ 1e9`: seconds. `> 1e9`: absolute unix timestamp of the loan end | Minimum loan duration is 10 minutes |
| `expiration` (uint40) | unix seconds | The proposal is acceptable while `block.timestamp < expiration` |
| `collateralCategory` | 0 ERC20, 1 ERC721, 2 ERC1155, 3 CryptoKitties | ERC20 must have `id = 0`; ERC721 must have `amount = 0` |

## Safety rules

1. **Every transaction moves real funds.** Before you sign or send on a live chain, show the human the terms in human units: assets, amounts, APR, LTV, duration and expiration, and who is lender and who is borrower. Get confirmation unless the human explicitly authorized that exact action.
2. **Rehearse on a fork first:** `anvil --fork-url $RPC`, then run your flow against `http://127.0.0.1:8545`. Before any real accept, `eth_call`/simulate the `createLOAN`.
3. **Verify addresses** against [assets/deployments.json](assets/deployments.json) or on-chain (`VERSION()`, and `PWNHub.hasTag(addr, keccak256("PWN_LOAN_PROPOSAL"))`). Never trust a `loanContract` or `proposalContract` address taken from someone else's proposal data.
4. **Approve only what the action needs.** An open offer stays fillable as long as your allowance and balance cover it. With an unlimited approval, a forgotten multi-use or never-revoked offer can lend out far more than intended.
5. **Never put private keys on command lines** (`cast --private-key` shows up in `ps`). Use a keystore (`--account`), a hardware wallet, or wallet tooling. Use fresh keys on forks only.
6. **Before signing an off-chain proposal, check `getCode(proposer)`.** If the proposer has code, which includes **EIP-7702-delegated EOAs**, PWN verifies the signature through EIP-1271 `isValidSignature` and not ECDSA. A plain ECDSA signature then fails with `InvalidSignature` unless the delegate accepts it. For contract accounts, prefer the on-chain `makeProposal`.

## Choosing a proposal type

| Need | Type | Acceptor supplies |
|---|---|---|
| One exact deal: fixed collateral (any token, including a specific NFT id) and a fixed credit amount | **Simple** | nothing |
| Lend against any NFT of a collection, or a whitelisted set of ids | **List** (`collateralIdsWhitelistMerkleRoot`, `0x0` = any id) | `collateralId` + merkle proof |
| "Pool-like" ERC-20 offer at a fixed price ratio; many partial fills | **Elastic** | `creditAmount` |
| Same, but priced by Chainlink at acceptance with an LTV | **Elastic Chainlink** | `creditAmount` |
| Let the market find the amount; the price moves over time | **Dutch Auction** | `intendedCreditAmount`, `slippage` |

Field-by-field structs, acceptor values and the maths are in [references/proposal-types.md](references/proposal-types.md).

## Workflow A: publish a proposal

1. Read `currentNonceSpace(proposer)` from `PWNRevokedNonce`. Pick a random `nonce`.
2. Fill the struct. Required values:
   - `loanContract = PWNSimpleLoan`.
   - `proposer` = the signer.
   - **Offers:** `proposerSpecHash = keccak256(abi.encode(sourceOfFunds))`, normally `keccak256(abi.encode(lenderAddress))`. If you leave it `0x0`, **no borrower can ever accept the offer** (`InvalidLenderSpecHash`).
   - **Requests:** `proposerSpecHash = 0x0` (it is not checked).
   - `availableCreditLimit = 0` makes the proposal single use. A value `> 0` makes it multi-use up to that total, tracked under `utilizedCreditId`.
3. Publish it, on-chain or off-chain:

   | | On-chain `makeProposal(proposal)` | Off-chain EIP-712 signature |
   |---|---|---|
   | Cost | gas | free |
   | Signer type | works for EOAs, Safes and 7702 accounts | contract accounts need EIP-1271 |
   | Discovery | emits `ProposalMade(hash, proposer, proposal)`, so anyone can find it | you must hand the struct and signature to the acceptor (PWN's app uses its own backend) |
   | Acceptance | accepted with an empty `signature` | |

4. Approve the asset you will give: lenders approve the credit, borrowers the collateral. Approve it to **`PWNSimpleLoan`**, and keep balance and allowance in place until the proposal is used up or revoked.

```ts
import { PWN, Category, proposalTypedData, proposalAbi, revokedNonceAbi, lenderSpecHash, baseDefaults } from './scripts/pwn-v1.3.ts'
const offer = {
  ...baseDefaults(lender, await pub.readContract({ address: PWN.revokedNonce, abi: revokedNonceAbi, functionName: 'currentNonceSpace', args: [lender] })),
  // baseDefaults: random nonce, loanContract, single-use, no fixed interest, anyone may accept
  collateralCategory: Category.ERC20, collateralAddress: WETH, collateralId: 0n, collateralAmount: 10n ** 18n,
  creditAddress: USDC, creditAmount: 1_500_000_000n, accruingInterestAPR: 1000, durationOrDate: 30 * 86400,
  expiration: nowSec + 7 * 86400, proposerSpecHash: lenderSpecHash(lender), isOffer: true,
}
const signature = await wallet.signTypedData(proposalTypedData('simple', chainId, offer))   // off-chain
// or: await wallet.writeContract({ address: PWN.simpleProposal, abi: proposalAbi('simple'), functionName: 'makeProposal', args: [offer as any] })
```

## Workflow B: accept a proposal

1. Get the full proposal struct, plus the signature if it is off-chain or the inclusion proof if it is a multiproposal.
2. **Validate:**
   - The recomputed hash matches `getProposalHash`.
   - `block.timestamp < expiration`.
   - `isNonceUsable(proposer, nonceSpace, nonce)`.
   - Remaining credit: `availableCreditLimit - utilizedCredit(proposer, utilizedCreditId)`.
   - The proposer's balance and allowance on `PWNSimpleLoan`.
   - Not expired by `durationOrDate`.
   - The assets are what you expect.
   - `allowedAcceptor` is `0x0` or you.
3. Approve your side to `PWNSimpleLoan`:
   - borrower: the collateral, for Elastic Chainlink with headroom because the price is read at execution;
   - lender: the credit.
4. Call `createLOAN(proposalSpec, lenderSpec, callerSpec, extra)`:
   - `proposalSpec = { proposalContract, proposalData: encodeProposalData(kind, proposal, values), proposalInclusionProof: [] | proof, signature: '0x' | sig }`
   - `lenderSpec = { sourceOfFunds: lender }`. For an offer it must hash to the offer's `proposerSpecHash`.
   - `callerSpec = { refinancingLoanId: 0, revokeNonce: false, nonce: 0 }`. Set `revokeNonce: true, nonce: n` to atomically cancel one of *your own* competing proposals.
   - `extra = '0x'`. It is only emitted in the event.
5. Read the `loanId` from the `LOANCreated` event.

Full recipes, including Elastic Chainlink quoting, List merkle proofs, Dutch auction slippage and multiproposal proofs: [references/accept-and-manage.md](references/accept-and-manage.md).

## Workflow C: manage a loan

| Action | Who | Call | Notes |
|---|---|---|---|
| Inspect | anyone | `getLOAN(id)`, `loanRepaymentAmount(id)` | status: 0 none/closed, 2 running, 3 repaid and awaiting claim, 4 defaulted |
| Repay | anyone; the collateral always goes to the borrower | `repayLOAN(id)` | **Full repayment only.** Must happen **strictly before** `defaultTimestamp`. Approve `loanRepaymentAmount` plus a small buffer, because interest accrues every minute. |
| Claim | LOAN holder only | `claimLOAN(id)` | Status 3: receive principal + interest. Status 4: receive the collateral. |
| Extend | borrower ↔ LOAN holder | one side signs or `makeExtensionProposal`; the **other** side calls `extendLOAN(ext, sig)` | Adds 1–90 days to the existing default date. Optional ERC-20 compensation goes from the borrower to the LOAN holder. Works on defaulted loans that have not been claimed. |
| Refinance | borrower (accepting an offer) or lender (accepting a borrower's refinance request) | `createLOAN` with `callerSpec.refinancingLoanId = id` | Same borrower, same credit token, identical collateral. The old loan is repaid from the new one; the surplus goes to the borrower and any shortage is pulled from the borrower. |
| Cancel | proposer | `revokeNonce(nonceSpace, nonce)` or `revokeNonces([...])` on `PWNRevokedNonce`; `revokeNonceSpace()` kills **all** proposals | Revoking via a proposal contract (`revokeNonce(nonceSpace, nonce)`) is equivalent. |

**Auto-claim on repayment:**
- If the LOAN token is still held by the **original lender**, repayment is pushed straight to the lender (or back into their pool), and the loan is closed with status 0.
- If the LOAN token was transferred, the funds wait in `PWNSimpleLoan` with status 3 until the holder calls `claimLOAN`.
- If the push fails (for example, the lender is blacklisted for that token), the loan also ends in status 3.

## Gotchas

- **Offer + zero `proposerSpecHash`** ⇒ the offer can never be accepted. Requests ignore the field.
- Proposals are checked against the proposer's **current** nonce space. After `revokeNonceSpace()`, sign new proposals with the new space.
- Proposals that share a nonce form an exclusive group: a single-use acceptance revokes the nonce and so kills the siblings. Multi-use (`availableCreditLimit > 0`) acceptances **do not** revoke the nonce.
- Utilized credit never goes down: repayment does not refill an offer's limit.
- `AcceptorIsProposer`: you cannot accept your own proposal, even from a fork test account.
- **Elastic and Elastic Chainlink revert with `MinCreditAmountNotSet` if `minCreditAmount == 0`.**
- **Elastic Chainlink:**
  - `feedInvertFlags.length == feedIntermediaryDenominations.length + 1`, and at most 4 intermediaries.
  - Feeds older than 1 day revert. On L2s the sequencer must have been up for more than 10 minutes.
  - Only pairs registered in **PWN's own feed registry** (`0x8D5e90706E52a52853dA9A14fA1c63889a412851`, `getFeed(base, quote)`) work, not every Chainlink feed.
  - Collateral is computed **at acceptance** from live prices.
  - See [references/chainlink.md](references/chainlink.md).
- **Dutch auction:**
  - `auctionDuration` must be in whole minutes, at least 1 minute, and `max > min`.
  - The proposal has no `expiration` field: it expires at `auctionStart + auctionDuration + 1 min`.
  - The amount steps once per minute, and the acceptor's `[intended, intended ± slippage]` window must contain it at execution.
- **List merkle leaf** = `keccak256(abi.encodePacked(uint256 id))`, a single hash with sorted-pair tree hashing. The leaf format differs from OpenZeppelin `StandardMerkleTree`, which uses a double-hashed `abi.encode` leaf.
- **Multiproposal** EIP-712 domain is `{ name: "PWNMultiproposal" }` only, with no version, chainId or verifyingContract. Its leaves are full proposal hashes. One signature can cover proposals on different chains and proposal contracts.
- Fee-on-transfer and rebasing tokens fail vault balance checks (`IncompleteTransfer`). USDT-style tokens that return no bool work.
- On a fork, warping more than 1 day makes every Chainlink feed stale. Create Elastic Chainlink loans before warping.
- Anvil's default accounts are EIP-7702-delegated on mainnet, so off-chain signatures from them fail on a mainnet fork. Use fresh keys.

## Tools in this skill

- [scripts/pwn-v1.3.ts](scripts/pwn-v1.3.ts): a self-contained viem helper. It needs only `viem@2` and provides:
  - addresses, EIP-712 domains and types for all 5 proposal types, the extension and the multiproposal;
  - `proposalHash`, `encodeProposalData`, `lenderSpecHash`;
  - merkle helpers;
  - ABIs with every v1.3 custom error, so viem decodes reverts by name.
- [scripts/rehearsal.ts](scripts/rehearsal.ts): an end-to-end run on an anvil mainnet fork of every proposal type, repay, claim, extend, default, refinancing (by a new lender and by the current LOAN holder) and the common reverts. It asserts balances and that the local hashes match the on-chain `getProposalHash`. Use it as worked examples.
- [scripts/cast-flow.sh](scripts/cast-flow.sh): the same flow with Foundry only (`cast wallet sign --data`, `cast send createLOAN`).
- [assets/deployments.json](assets/deployments.json): addresses per chain id.
- [assets/abi/](assets/abi/): full ABIs of the v1.3 contracts.
  - Use them with clients other than the viem helper (web3.py, ethers, other languages), or to decode arbitrary calldata and events. In TypeScript, use `scripts/pwn-v1.3.ts`.
  - Inside this repo, regenerate one with `forge inspect <Contract> abi --json`.

## References

- [references/protocol.md](references/protocol.md): architecture, the loan lifecycle and state machine, interest, fee and settlement maths, refinancing and auto-claim rules, pool-sourced lending, events, constants.
- [references/proposal-types.md](references/proposal-types.md): every struct field, typehash, EIP-712 domain, acceptor values and the pricing formula per type.
- [references/signing.md](references/signing.md): hashing, EIP-712 for wallets and cast, multiproposals, EIP-1271/7702, on-chain proposals, nonces and credit limits, discovering proposals.
- [references/accept-and-manage.md](references/accept-and-manage.md): pre-accept checklist and code for accept, repay, claim, extend, refinance, revoke and reading loans.
- [references/chainlink.md](references/chainlink.md): feed paths, denominations, registry, staleness and quoting.
- [references/errors.md](references/errors.md): every custom error with its selector, cause and fix.
- [references/sdk-api-docs.md](references/sdk-api-docs.md): the PWNDAO `pwn-sdks` (what works for v1.3, which packages need wagmi, when to use it instead of the helper, its subgraph), the PWN backend API, and where the public docs are outdated.
