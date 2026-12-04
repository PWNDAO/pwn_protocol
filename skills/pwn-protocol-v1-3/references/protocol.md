# PWN v1.3 protocol mechanics

Source of truth: `src/loan/terms/simple/loan/PWNSimpleLoan.sol`, `src/loan/terms/simple/proposal/*.sol`, `src/loan/vault/PWNVault.sol` (branch `master`).

## Architecture

```
            ┌─────────────────── PWNHub (tags) ───────────────────┐
            │ PWN_LOAN_PROPOSAL: proposal contracts               │
            │ PWN_ACTIVE_LOAN:   PWNSimpleLoan                    │
            │ PWN_NONCE_MANAGER: loan + proposal contracts        │
            └─────────────────────────────────────────────────────┘
 acceptor ──createLOAN──▶ PWNSimpleLoan (loan logic + vault) ──acceptProposal──▶ Proposal contract
                             │   │                                              │ checks signature or proposalsMade,
                             │   │ mint/burn                                    │ nonce, expiry, credit limit,
                             │   ▼                                              │ then builds Terms
                             │  PWNLOAN (ERC-721, id = loanId)                  ├─▶ PWNRevokedNonce
                             │                                                  └─▶ PWNUtilizedCredit
                             └─▶ PWNConfig (fee, feeCollector, pool adapters, fingerprint computers)
```

- **The loan contract is the vault.** It pulls collateral from the borrower and credit from the lender (or from a pool, via an adapter). All approvals go to `PWNSimpleLoan`.
- **Proposal contracts never hold funds.** They validate a proposal and turn it into `Terms`:

  ```
  { lender, borrower, duration, collateral (MultiToken.Asset), credit (ERC20 Asset),
    fixedInterestAmount, accruingInterestAPR, lenderSpecHash, borrowerSpecHash }
  ```

  - `lender = isOffer ? proposer : acceptor`
  - `borrower = isOffer ? acceptor : proposer`
  - The proposal's `proposerSpecHash` becomes `lenderSpecHash` for offers and `borrowerSpecHash` for requests. `borrowerSpecHash` is never checked in v1.3.
- **Ownership:** PWN DAO, through timelocks, owns Hub, Config (an upgradeable proxy) and the MultiToken category registry. Hub tags only gate *new* loans; running loans cannot be changed by governance.

## `createLOAN` step by step

`createLOAN(ProposalSpec, LenderSpec, CallerSpec, bytes extra)` is `nonReentrant`. It runs these steps:

1. `hub.hasTag(proposalContract, PWN_LOAN_PROPOSAL)`, otherwise `AddressMissingHubTag`.
2. If `callerSpec.revokeNonce`: revoke `callerSpec.nonce` of **msg.sender** in their current nonce space. This reverts with `NonceAlreadyRevoked` if it is already revoked.
3. If `refinancingLoanId != 0`: the old loan must be running and not defaulted. It is marked repaid: status 3, with interest frozen.
4. `proposalContract.acceptProposal(msg.sender, refinancingLoanId, proposalData, proof, signature)` runs these checks, in order:
   1. `msg.sender == proposal.loanContract`, and the loan contract has the `ACTIVE_LOAN` tag.
   2. Signature:
      - if `proof` is empty: `proposalsMade[hash]`, or a valid signature over `hash`;
      - otherwise: a valid signature over the multiproposal hash of the merkle root.
   3. `proposer != acceptor` (`AcceptorIsProposer`).
   4. Refinancing id rules (see below).
   5. `block.timestamp < expiration` (`Expired`).
   6. `isNonceUsable(proposer, nonceSpace, nonce)` (`NonceNotUsable`).
   7. `allowedAcceptor == 0 || allowedAcceptor == acceptor` (`CallerNotAllowedAcceptor`).
   8. Credit limit:
      - `availableCreditLimit == 0`: the proposer's nonce is **revoked** (single use);
      - otherwise: `utilizedCredit[proposer][utilizedCreditId] += creditAmount`, which must stay `<= availableCreditLimit` (`AvailableCreditLimitExceeded`).
   9. Collateral state fingerprint, if `checkCollateralStateFingerprint` is set.
5. If `msg.sender != lender`: `terms.lenderSpecHash == keccak256(abi.encode(lenderSpec))`, otherwise `InvalidLenderSpecHash`. This is why **offers need a non-zero `proposerSpecHash`**: the borrower is the caller, so the check runs.
6. `duration >= 10 minutes` and `accruingInterestAPR <= 16e6`.
7. New loan:
   - both assets must pass `MultiToken.isValid(asset, categoryRegistry)`, which checks the category via the registry or ERC-165 and the format rules;
   - for a refinance, borrower, credit and collateral must match instead.
8. Mint the LOAN token to the lender. Store the loan with `defaultTimestamp = now + duration`.
9. Emit `LOANCreated(loanId, proposalHash, proposalContract, refinancingLoanId, terms, lenderSpec, extra)`.
10. Settle the new loan:
    1. Pull the collateral from the borrower into the vault.
    2. If `sourceOfFunds != lender`, withdraw the credit from the pool to the lender via the adapter.
    3. `fee = credit * config.fee() / 1e4` goes from the lender to `feeCollector`, and `credit - fee` goes from the lender to the borrower.

## Loan record and status

`getLOAN(id)` returns `(status, startTimestamp, defaultTimestamp, borrower, originalLender, loanOwner, accruingInterestAPR, fixedInterestAmount, credit Asset{amount = principal}, collateral Asset, originalSourceOfFunds, repaymentAmount)`.

| status | meaning | possible actions |
|---|---|---|
| 0 | never existed, or closed (claimed or auto-claimed; the LOAN token is burned and the data deleted) | none |
| 2 | running, `now < defaultTimestamp` | repay, extend, refinance |
| 3 | repaid, the credit waits in the vault for the LOAN holder | `claimLOAN` |
| 4 | defaulted: stored status 2 and `now >= defaultTimestamp`. This value is computed, not stored | `claimLOAN` (collateral to the LOAN holder), extend |

## Interest

```
minutes  = floor((now - startTimestamp) / 60)
accrued  = fixedInterestAmount + floor(principal * accruingInterestAPR * minutes / (100 * 525600 * 100))
debt     = principal + accrued                       // loanRepaymentAmount(id)
```

- APR has 2 decimals and a year is 525,600 minutes. Interest is simple, not compounding, and accrues per whole minute.
- `fixedInterestAmount` is charged even on an immediate repayment.
- Example: 1,000 USDC at 12% (`1200`) for 5 days is `1000e6 * 1200 * 7200 / 5_256_000_000 = 1,643,835`, about 1.64 USDC. This matches on-chain.
- On repayment, the interest is frozen into `fixedInterestAmount` and `accruingInterestAPR` is set to 0.
- There is **no partial repayment** in v1.3.

## Repay, claim and auto-claim

`repayLOAN(id)` can be called by anyone. It:

1. Requires status 2 and `now < defaultTimestamp` (otherwise `LoanDefaulted`).
2. Sets status 3 and freezes interest.
3. Pulls `debt` of the credit token from **msg.sender**.
4. Pushes the collateral back to the **borrower**.
5. Calls `tryClaimRepaidLOAN`. If the LOAN holder is still the `originalLender`, the loan is deleted, the LOAN token burned and the debt sent to `originalSourceOfFunds`: either the lender, or supplied back to the pool via its adapter. If any of that reverts, the loan stays in status 3 and the LOAN holder later calls `claimLOAN(id)`.

`claimLOAN(id)` can only be called by the LOAN holder:
- status 3: they receive the frozen debt;
- status 4: they receive the collateral.

In both cases the loan is deleted and the LOAN token burned.

## Extension

The `ExtensionProposal` fields are `{loanId, compensationAddress, compensationAmount, duration, expiration, proposer, nonceSpace, nonce}`. It uses its own EIP-712 domain: `name "PWNSimpleLoan"`, `version "1.3"`, chainId, `verifyingContract = PWNSimpleLoan`.

- The proposer either signs it off-chain or calls `makeExtensionProposal(ext)`, which requires `msg.sender == proposer` and emits `ExtensionProposalMade`.
- `extendLOAN(ext, sig)` must be called by the counterparty:
  - the LOAN holder calls it when the proposer is the borrower;
  - the borrower calls it when the proposer is the LOAN holder;
  - anyone else gets `InvalidExtensionCaller` / `InvalidExtensionSigner`.
- Checks: the loan exists and is not repaid (status 2 or 4); `now < expiration`; the nonce is usable; `1 day <= duration <= 90 days`.
- Effects: the nonce is revoked and `defaultTimestamp += duration`. If `compensationAddress != 0 && amount > 0`, the ERC-20 compensation moves from the **borrower** to the LOAN holder, so the borrower must approve it to `PWNSimpleLoan`.
- Extensions can be repeated without limit, and they work on defaulted loans that have not been claimed.

## Refinancing

Call `createLOAN` with `callerSpec.refinancingLoanId = oldId`.

**Proposal-side rules (`InvalidRefinancingLoanId`):**
- For a new loan (`refinancingLoanId == 0`), the proposal's `refinancingLoanId` must be 0.
- For a refinance, `proposal.refinancingLoanId` must equal `oldId`, **or** be 0 when the proposal is an **offer**. An offer with id 0 can refinance any loan.

**Loan-side rules:**
- The old loan must be repayable.
- Same borrower (`RefinanceBorrowerMismatch`).
- Same credit token, and the new amount must be non-zero (`RefinanceCreditMismatch`).
- **Identical** collateral: category, address, id **and amount** (`RefinanceCollateralMismatch`). Elastic and Chainlink proposals rarely produce the exact same collateral amount, so in practice refinance with **Simple** offers.

**Who can refinance:**
- The borrower, by accepting an offer.
- A lender, by accepting a borrower's request that names `refinancingLoanId`.
- A stranger cannot: the borrower would be the stranger.

**Settlement:** let `new = credit - fee` and `old = debt of the old loan`.
- The fee is paid by the new lender.
- If `new > old`: the surplus goes to the borrower.
- If `new < old`: the shortage is pulled from the **borrower**, who must approve the credit token.
- The old LOAN holder is paid `old`: auto-claimed if they are the original lender, otherwise via `claimLOAN`.
- **What the new lender must fund.** Let `common = min(new, old)`. Usually the new lender funds the whole `credit` (fee + `common` + surplus).
  - The one exception: the new lender is the current LOAN holder, **and** the original lender, **and** uses the same `sourceOfFunds` as the old loan. Then `common` does not move, and only `fee + surplus` (`credit - old` when there is a surplus) leaves the lender.
  - If the new lender holds the LOAN but is **not** the original lender, auto-claim fails (`LoanNotAutoclaimable`, caught). The full `common` is still pulled from the new lender, the old loan stays in status 3, and the holder must call `claimLOAN(oldId)` to get `old` back. Approving only the net amount makes `createLOAN` revert.
- The collateral never leaves the vault.

## Pool-sourced lending (`LenderSpec.sourceOfFunds != lender`)

A lender can keep their credit earning yield and have it withdrawn only when a loan is created. Requirements:

1. A pool adapter must be registered: `config.getPoolAdapter(pool) != 0`, otherwise `InvalidSourceOfFunds`. On Ethereum mainnet, when last verified:
   - Aave V3 Pool `0x87870Bca3F3fD6335C3F4ce8392D69350B4fA4E2` uses adapter `0xFedadA9277D81B44b63362492bB6EFe4B18E8FA7`;
   - Compound V3 cUSDCv3 `0xc3d688B66703497DAA19211EEdff47f25384cdc3` and cWETHv3 `0xA17581A9E3356d9A858b789D68B4d866e593aE94` use adapter `0x037eC401a14b6cF24E7f69e51D29047f5d3b1592`.
   - Check other pools and chains on-chain.
2. The offer's `proposerSpecHash = keccak256(abi.encode(poolAddress))`, and the acceptor passes `lenderSpec = { sourceOfFunds: poolAddress }`.
3. The lender gives the adapter permission over their pool position. The adapter source is in `PWNDAO/pwn_contracts_periphery` `src/pool-adapter/`:
   - **Aave:** approve the **aToken** to the adapter. The adapter pulls aTokens, then withdraws to the lender. Afterwards the lender's health factor must stay `>=` `minHealthFactor[lender]`, which defaults to 1.2e18.
   - **Compound V3:** `comet.allow(adapter, true)`. The adapter calls `withdrawFrom(lender, lender, asset, amount)`.
   - **ERC-4626:** approve vault **shares** to the adapter. The adapter calls `vault.withdraw(amount, lender, lender)`.
4. The lender **also** approves the credit token to `PWNSimpleLoan`: the funds land in the lender's wallet and are then pushed to the borrower.
5. On repayment, if the original lender still holds the LOAN token, the repayment is supplied back into the same pool on the lender's behalf.

## Events worth indexing

| Contract | Event |
|---|---|
| PWNSimpleLoan | `LOANCreated(uint256 indexed loanId, bytes32 indexed proposalHash, address indexed proposalContract, uint256 refinancingLoanId, Terms terms, LenderSpec lenderSpec, bytes extra)` |
| PWNSimpleLoan | `LOANPaidBack(uint256 indexed loanId)`, `LOANClaimed(uint256 indexed loanId, bool indexed defaulted)`, `LOANExtended(uint256 indexed loanId, uint40 originalDefaultTimestamp, uint40 extendedDefaultTimestamp)`, `ExtensionProposalMade(bytes32 indexed extensionHash, address indexed proposer, ExtensionProposal proposal)` |
| each proposal contract | `ProposalMade(bytes32 indexed proposalHash, address indexed proposer, Proposal proposal)` (on-chain proposals only) |
| PWNRevokedNonce | `NonceRevoked(address indexed owner, uint256 indexed nonceSpace, uint256 indexed nonce)`, `NonceSpaceRevoked(address indexed owner, uint256 indexed nonceSpace)` |
| PWNLOAN | `LOANMinted(uint256 indexed loanId, address indexed loanContract, address indexed owner)`, `LOANBurned(uint256 indexed loanId)`, plus ERC-721 `Transfer` |

## Constants

| Constant | Value |
|---|---|
| `MIN_LOAN_DURATION` | 10 minutes |
| `MAX_ACCRUING_INTEREST_APR` | 16,000,000 (160,000%) |
| `MIN_EXTENSION_DURATION` / `MAX_EXTENSION_DURATION` | 1 day / 90 days |
| `PWNConfig.MAX_FEE` | 1000 bps (10%) |
| Elastic `CREDIT_PER_COLLATERAL_UNIT_DENOMINATOR` | 1e38 |
| Chainlink `LOAN_TO_VALUE_DENOMINATOR` | 1e4 |
| `MAX_INTERMEDIARY_DENOMINATIONS` | 4 |
| `MAX_CHAINLINK_FEED_PRICE_AGE` | 1 day |
| `L2_GRACE_PERIOD` | 10 minutes |

## MultiToken assets

`Asset { uint8 category; address assetAddress; uint256 id; uint256 amount; }`, with categories 0 ERC20, 1 ERC721, 2 ERC1155, 3 CryptoKitties.

- **Validity:**
  - The category must match the MultiToken Category Registry (`0xbB2168d5546A94AE2DA9254e63D88F7f137B2534`, `registeredCategoryValue(addr)`). If the token isn't registered, the category is checked via ERC-165.
  - ERC20 needs `id == 0`; ERC721 and CryptoKitties need `amount == 0`.
  - An ERC-1155 with `amount == 0` is transferred as 1.
- **Credit** is always ERC-20.
- **Collateral** can be any category. To post an NFT, approve it to `PWNSimpleLoan`: `approve(loan, id)` or `setApprovalForAll`.
- The vault pulls ERC-721 with `transferFrom` and returns it with `safeTransferFrom`, so a contract borrower or lender must implement `onERC721Received`.
- The vault rejects tokens sent to it directly (`UnsupportedTransferFunction`).
- Bundles: PWN's TokenBundler wraps many assets into one ERC-1155 that can serve as collateral.
