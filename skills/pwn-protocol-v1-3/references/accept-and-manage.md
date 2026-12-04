# Accepting proposals and managing loans

The snippets use viem together with `scripts/pwn-v1.3.ts`. `pub` is a `PublicClient` and `wallet` is a `WalletClient`. Accepting every proposal type, repay, claim, extend, refinance and `callerSpec.revokeNonce` run end to end in `scripts/rehearsal.ts`, so look there for complete, asserted code. The standalone revoke calls in [Cancel or revoke](#cancel-or-revoke) are not rehearsed.

```ts
import { PWN, proposalContract, proposalHash, encodeProposalData, proposalAbi, simpleLoanAbi,
         revokedNonceAbi, utilizedCreditAbi, configAbi, lenderSpecHash, merkleTree, collateralIdLeaf } from './pwn-v1.3.ts'
```

## Pre-accept checklist

1. **Identify the type and contract.**
   - `proposalSpec.proposalContract` must be the deployed contract for that type on this chain.
   - `proposal.loanContract == PWN.simpleLoan`.
2. **Recompute the hash.**
   - Off-chain: the signature must be over that hash, or over the multiproposal root plus a proof.
   - On-chain: `proposalsMade(hash) == true`.
3. **Check liveness:**
   - `now < expiration`;
   - `isNonceUsable(proposer, nonceSpace, nonce)`;
   - `allowedAcceptor ∈ {0x0, you}`;
   - `refinancingLoanId == 0` unless you are refinancing.
4. **Check the remaining credit** (multi-use): `availableCreditLimit - utilizedCredit(proposer, utilizedCreditId) >= yourCreditAmount`.
5. **Check the counterparty's funds.**
   - Offer: the lender needs `balanceOf(credit) >= amount` and `allowance(lender → PWNSimpleLoan) >= amount`.
   - Request: the borrower needs the same for the collateral.
6. **Check the terms in human units:**
   - APR (2 decimals);
   - duration (or the absolute date);
   - fixed interest;
   - fee: `config.fee()`, which reduces what the borrower receives;
   - for Chainlink, the implied collateral.
7. **For offers:** `proposerSpecHash == lenderSpecHash(proposal.proposer)` (or the pool address). If it is `0x0`, you cannot accept the offer.
8. **Simulate** `createLOAN` from your address, then send.

```ts
const [usable, used, fee] = await Promise.all([
  pub.readContract({ address: PWN.revokedNonce, abi: revokedNonceAbi, functionName: 'isNonceUsable', args: [p.proposer, p.nonceSpace, p.nonce] }),
  pub.readContract({ address: PWN.utilizedCredit, abi: utilizedCreditAbi, functionName: 'utilizedCredit', args: [p.proposer, p.utilizedCreditId] }),
  pub.readContract({ address: PWN.config, abi: configAbi, functionName: 'fee' }),
])
```

## Accept: the generic call

```ts
const { request } = await pub.simulateContract({
  account, address: PWN.simpleLoan, abi: simpleLoanAbi, functionName: 'createLOAN',
  args: [
    { proposalContract: proposalContract(kind, chainId),
      proposalData: encodeProposalData(kind, proposal, values),   // values: see below; omit for 'simple'
      proposalInclusionProof: proof ?? [],                          // multiproposal only
      signature: signature ?? '0x' },                               // '0x' for on-chain proposals
    { sourceOfFunds: lenderAddressOrPool },                         // offer: must hash to proposerSpecHash
    { refinancingLoanId: 0n, revokeNonce: false, nonce: 0n },
    '0x',
  ],
})
const receipt = await pub.waitForTransactionReceipt({ hash: await wallet.writeContract(request) })
const loanId = parseEventLogs({ abi: simpleLoanAbi, logs: receipt.logs, eventName: 'LOANCreated' })[0].args.loanId
```

`simpleLoanAbi` already includes every PWN custom error, so a revert comes back as `err.cause.data.errorName`, for example `NonceNotUsable`.

**Approvals:** always approve **`PWN.simpleLoan`**, never the proposal contract.

| You are | Approve |
|---|---|
| Borrower accepting an offer | Collateral: an ERC-20 amount, or an ERC-721 `approve(simpleLoan, id)`, or `setApprovalForAll` for ERC-721/1155 |
| Lender accepting a request | Credit amount (the full `creditAmount`; the fee is taken out of it) |

## Acceptor values per type

| Kind | `values` | How to choose |
|---|---|---|
| `simple` | none | — |
| `list` | `{ collateralId, merkleInclusionProof }` | Root `0x0`: any id, empty proof. Otherwise `merkleTree(wl.map(collateralIdLeaf)).proof(wl.indexOf(id))`. The proposer must publish the whitelist. |
| `elastic` | `{ creditAmount }` | `>= minCreditAmount`. Collateral = `creditAmount * 1e38 / creditPerCollateralUnit`. |
| `elasticChainlink` | `{ creditAmount }` | `>= minCreditAmount`. Quote the collateral with `getCollateralAmount(...)` on the proposal contract. |
| `dutchAuction` | `{ intendedCreditAmount, slippage }` | Read `getCreditAmount(proposal, expectedTimestamp)`. For an offer, set intended ≈ the current amount and slippage ≥ one or two minutes of growth. For a request, the window is below intended. |

**Elastic Chainlink quote and approval** (borrower accepting an offer):

```ts
const ecAbi = parseAbi(['function getCollateralAmount(address,uint256,address,address[],bool[],uint256) view returns (uint256)'])
const need = await pub.readContract({ address: proposalContract('elasticChainlink', chainId), abi: ecAbi, functionName: 'getCollateralAmount',
  args: [p.creditAddress, creditAmount, p.collateralAddress, p.feedIntermediaryDenominations, p.feedInvertFlags, p.loanToValue] })
// approve need * 101n / 100n: the price is re-read at execution; the allowance caps your worst case
```

**Dutch auction at the next block:**

```ts
// identical to the contract's getCreditAmount(proposal, t); valid for auctionStart <= t < auctionStart + auctionDuration + 60
const creditAt = (p, t: number) => {
  const step = (p.maxCreditAmount - p.minCreditAmount) * BigInt(Math.floor((t - p.auctionStart) / 60)) / BigInt(p.auctionDuration / 60)
  return p.isOffer ? p.minCreditAmount + step : p.maxCreditAmount - step
}
const t = Number((await pub.getBlock()).timestamp)   // latest block: inclusion happens at or after it
const intended = creditAt(p, t)
const slippage = creditAt(p, t + 120) - intended   // offer: amount grows; tolerate ~2 minutes of drift
// request: amount falls, so set intended = creditAt(p, t) and slippage = intended - creditAt(p, t + 120)
```

**Multiproposal leaf:** pass the leaf's own struct in `proposalData`, plus `proposalInclusionProof = tree.proof(index)` and the root signature.
- The proof comes from the full list of leaf hashes, which the proposer must share.
- PWN's backend serves the list at `/api/v2/pwn_contracts/all-proposal-hashes-for-root/{root}/`.

## Repay

```ts
const due = await pub.readContract({ address: PWN.simpleLoan, abi: simpleLoanAbi, functionName: 'loanRepaymentAmount', args: [loanId] })
// approve due + buffer (interest accrues per minute; ~ principal*APR/5.256e9 per minute) to PWN.simpleLoan, then:
await wallet.writeContract({ address: PWN.simpleLoan, abi: simpleLoanAbi, functionName: 'repayLOAN', args: [loanId] })
```

- Anyone can repay. The payer is `msg.sender`, but the collateral always goes to `loan.borrower`.
- Repayment is **full only**, and must happen strictly before `defaultTimestamp`. `LoanDefaulted` means it is too late: negotiate an extension with the LOAN holder.
- If the original lender still holds the LOAN token, they are paid in the same transaction and the loan disappears (status 0). Otherwise the loan goes to status 3 and the LOAN holder must claim.

## Claim (LOAN holder)

```ts
const [status, , defaultTs, , , owner] = await pub.readContract({ address: PWN.simpleLoan, abi: simpleLoanAbi, functionName: 'getLOAN', args: [loanId] })
if (status === 3 || status === 4) await wallet.writeContract({ address: PWN.simpleLoan, abi: simpleLoanAbi, functionName: 'claimLOAN', args: [loanId] })
```

- Status 3 pays out the credit. Status 4 hands over the collateral.
- On default the borrower receives nothing back, and no surplus is returned.
- A defaulted loan stays claimable indefinitely. Until someone claims it, the parties can still agree on an extension instead.

## Extend

```ts
import { extensionTypedData } from './pwn-v1.3.ts'
const ext = { loanId, compensationAddress: USDC, compensationAmount: 2_000_000n, duration: 7 * 86400,
              expiration: nowSec + 86400, proposer: borrower, nonceSpace: await currentNonceSpace(borrower), nonce: randomNonce() }
const sig = await borrowerWallet.signTypedData(extensionTypedData(chainId, ext))          // or makeExtensionProposal(ext) on-chain
// borrower approves compensation to PWN.simpleLoan; the LOAN holder then calls:
await holderWallet.writeContract({ address: PWN.simpleLoan, abi: simpleLoanAbi, functionName: 'extendLOAN', args: [ext, sig] })
```

- The lender can also propose: set `proposer = LOAN holder`, and the borrower calls `extendLOAN`.
- `duration` must be between 1 and 90 days, and it is added to the current `defaultTimestamp`.
- Cancel an extension proposal by revoking its nonce.

## Refinance

**Borrower** with a running loan `id`, accepting a new offer:

```ts
args: [proposalSpecOfNewOffer, { sourceOfFunds: newLender }, { refinancingLoanId: id, revokeNonce: false, nonce: 0n }, '0x']
```

The new offer needs:
- `refinancingLoanId ∈ {0, id}`;
- the same credit token;
- **exactly** the old collateral (category, address, id, amount), so use a Simple offer;
- `isOffer = true` when its `refinancingLoanId` is 0.

The surplus is sent to the borrower. A shortage is pulled from the borrower, who must approve the credit token. The old lender is paid off (auto-claim or claim).

The new lender approves the full `credit` amount, unless it is the current LOAN holder, the original lender and uses the same `sourceOfFunds`. A LOAN holder that is not the original lender pays the full amount and then calls `claimLOAN(oldId)`. See [protocol.md](protocol.md#refinancing).

**Lender** offering to refinance a specific loan: publish a Simple offer with `refinancingLoanId = id`. Alternatively, the borrower publishes a request with `refinancingLoanId = id`, and the lender accepts it with `callerSpec.refinancingLoanId = id`.

## Cancel or revoke

```ts
await wallet.writeContract({ address: PWN.revokedNonce, abi: revokedNonceAbi, functionName: 'revokeNonce', args: [nonceSpace, nonce] })  // one
await wallet.writeContract({ address: PWN.revokedNonce, abi: revokedNonceAbi, functionName: 'revokeNonces', args: [[n1, n2]] })      // many (current space)
await wallet.writeContract({ address: PWN.revokedNonce, abi: revokedNonceAbi, functionName: 'revokeNonceSpace' })                   // all
```

- `revokeNonce` is overloaded. With viem, if it can't pick the overload, use the full signature in `parseAbi`.
- Cheapest soft-cancel for an offer: reduce the allowance to `PWNSimpleLoan`. Acceptance then fails, but the proposal comes back to life if you re-approve. Revoke for real.
- Accept-and-cancel atomically: pass `callerSpec = { revokeNonce: true, nonce: myCompetingProposalNonce }` to `createLOAN`.

## Reading state

| What | Call |
|---|---|
| Loan | `getLOAN(id)` → status, start, default, borrower, originalLender, loanOwner, apr, fixedInterest, credit{amount = principal}, collateral, originalSourceOfFunds, repaymentAmount |
| Debt now | `loanRepaymentAmount(id)` (0 when status is 0) |
| LOAN holder | `PWNLOAN.ownerOf(id)`. Reverts once the token is burned. |
| Loans of an address | Index `PWNLOAN` `Transfer` and `LOANMinted`/`LOANBurned` for lenders, and `LOANCreated` (`terms.borrower`) for borrowers |
| Is a proposal made on-chain | `proposalsMade(hash)` on its proposal contract |
| Nonce | `currentNonceSpace(addr)`, `isNonceUsable(addr, space, nonce)`, `isNonceRevoked(...)` |
| Used credit | `PWNUtilizedCredit.utilizedCredit(owner, id)` |
| Fee | `PWNConfig.fee()` (bps), `feeCollector()` |
