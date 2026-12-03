# PWN v1.5 products

A product implements four modules for the loans it creates: proposal (accept and price), interest, default and liquidation. Every product shares these conventions:

- `loanToValue`, `acceptableLoanToValue` and `liquidationLoanToValue` have **4 decimals** (`10000` = 100%) and must be ≤ 10000.
- `interestAPR` has **4 decimals** (`1000` = 10%/year). A year is `365 days`.
- `duration` is in seconds and must be ≥ `MIN_DURATION` (10 minutes). Default timestamp = acceptance time + `duration`.
- `minCreditAmount` must be > 0, and the acceptor's `creditAmount` must be ≥ it.
- `expiration` is a unix timestamp. The proposal can't be accepted at or after it.
- `allowedAcceptor = 0x0` means anyone except the proposer can accept.
- The collateral amount is computed from Chainlink at acceptance: `collateral = convert(creditAmount, credit→collateral) × 10000 / LTV`. The feed path is `creditAddress → feedIntermediaryDenominations… → collateralAddress`. `feedInvertFlags[i] = true` means the hop's feed exists only as `next/current` instead of `current/next`. At most 4 intermediaries. Each feed must be updated within the last 1 day. On L2s the sequencer must be up for at least 10 minutes.

| Product | Deployed | Proposer can be | Collateral | Interest | Default when | Liquidation |
|---|---|---|---|---|---|---|
| Installments | mainnet, Sepolia | lender or borrower | ERC-20 | simple, on outstanding principal, in whole-bps steps | debt > linearly falling debt limit | **LOAN holder only**, takes all collateral, pays nothing |
| Fixed | no | lender or borrower | ERC-20 | the full-term interest is owed from day 0 | `duration` elapsed **or** collateral ≤ debt at LLTV | anyone: pays debt (+ surplus to borrower), takes collateral |
| Stable | no | lender or borrower | ERC-20 | simple, in whole-bps steps | same as Fixed | same as Fixed |
| Uniswap V3 Individual | no | **borrower only** | one specific Uniswap V3 LP NFT | whole-bps steps | `duration` elapsed or debt ≥ LP value × LLTV | same as Fixed, valued on the LP |
| Uniswap V3 Set | no | **lender only** | any LP NFT whose pair is in the allowlists | whole-bps steps | same as Individual | same as Individual |

## Installments (`PWNInstallmentsProduct`, name "PWN Installments Product", version "1.5")

```solidity
struct Proposal {
    address collateralAddress;             // ERC-20 collateral
    address creditAddress;                 // ERC-20 credit
    address[] feedIntermediaryDenominations;
    bool[] feedInvertFlags;                // length = intermediaries + 1
    uint256 loanToValue;                   // exact LTV used for pricing collateral (1..10000)
    uint256 interestAPR;                   // 4 decimals
    uint256 postponement;                  // seconds; must be < duration
    uint256 duration;                      // seconds; ≥ 10 min
    uint256 minCreditAmount;               // > 0
    uint256 availableCreditLimit;          // 0 = single use
    bytes32 utilizedCreditId;
    uint256 nonceSpace;
    uint256 nonce;
    uint256 expiration;
    bytes32 proposerSpecHash;              // 0x0 for no hooks
    bool isProposerLender;
    address allowedAcceptor;
    address loanContract;                  // PWNLoan
}
struct AcceptorValues { uint256 creditAmount; }
```

**Interest:** `principal × floor(apr × (now − lastUpdate) / 365 days) / 10^4`. The inner division rounds down, so interest grows in steps of one basis point of principal, every `365 days / apr` seconds (8.76 hours at 10% APR). A loan repaid within the first step pays nothing, and each repayment resets `lastUpdate`, which drops the unfinished step. Unpaid interest rolls into `pastAccruedInterest` on each repayment, and repayments pay interest first, then principal. Stable and both Uniswap V3 products use the same formula.

**Default (the important part):** at acceptance the product stores
`debtLimitTangent = creditAmount × 1e8 / (duration − postponement)` and `defaultTimestamp = start + duration`.
At any time, `debtLimit(t) = debtLimitTangent × (defaultTimestamp − t) / 1e8`, and the loan is DEFAULTED when `getLOANDebt > debtLimit`.

The limit starts at `principal × duration / (duration − postponement)`, falls to exactly `principal` at `t = start + postponement`, and reaches 0 at maturity. So after the postponement window the borrower must keep repaying faster than the line falls, **plus** interest. Missing the line by one block makes the loan liquidatable.

Read `getDefaultDebtLimit(loanContract, loanId, timestamp)` (`0` = now) to plan payments. For example, to stay safe until time `T`, keep `debt(T) ≤ getDefaultDebtLimit(loan, id, T)`.

Example: 1000 USDC, 30-day duration, 7-day postponement. The limit starts at 1304 USDC and reaches 1000 at day 7, 869 at day 10 and 0 at day 30. At 10% APR, a borrower who has repaid nothing defaults just before day 7, as soon as the debt (principal plus about 1.9 USDC of interest) is above the limit. The postponement only delays principal payments: the interest must be paid before it ends.

**Liquidation:** only the LOAN token holder can call `PWNLoan.liquidate(id, "")`. It receives **all** of the collateral, with no surplus returned to the borrower, and `liquidationAmount` is 0. The `PWNCrowdsourceLenderVault` does this automatically on withdraw or redeem.

## Fixed (`PWNFixedProduct`) and Stable (`PWNStableProduct`)

Both products use the same struct:

```solidity
struct Proposal {
    address collateralAddress; address creditAddress;
    address[] feedIntermediaryDenominations; bool[] feedInvertFlags;
    uint256 acceptableLoanToValue;   // lender proposer: max LTV acceptor may pick; borrower proposer: exact LTV
    uint256 interestAPR;
    uint256 duration;
    uint256 liquidationLoanToValue;  // LLTV, must be ≥ acceptableLoanToValue and ≤ 10000
    uint256 minCreditAmount; uint256 availableCreditLimit; bytes32 utilizedCreditId;
    uint256 nonceSpace; uint256 nonce; uint256 expiration;
    bytes32 proposerSpecHash; bool isProposerLender; address allowedAcceptor; address loanContract;
}
struct AcceptorValues { uint256 creditAmount; uint256 loanToValue; }
```

- If the proposer is the lender, the borrower picks any `loanToValue ≤ acceptableLoanToValue`: a lower LTV means more collateral. If the proposer is the borrower, the lender must pass `loanToValue == acceptableLoanToValue`.
- **Fixed interest:** while no repayment has happened (`lastUpdateTimestamp == loanStart`), the interest owed is `principal × apr × duration / (365 days × 10^4)`, the full term, immediately. After any repayment, no new interest accrues beyond what's carried in `pastAccruedInterest`.
- **Stable interest:** the same whole-bps-step formula as Installments.
- **Default:** `now ≥ defaultTimestamp`, **or** `collateralAmount ≤ getCollateralAmount(credit, debt, collateral, feeds, LLTV)`, i.e. the debt has reached the LLTV of the collateral value. If the oracle call reverts (e.g. a stale feed), `PWNLoan` treats the loan as **not** defaulted.
- **Liquidation (anyone):** the liquidator must have approved the credit token **to the product contract**, not `PWNLoan`. It pays `debt` (forwarded to the lender) and, if `collateralValue × LLTV > debt`, the difference to the borrower. In return it receives the collateral.

## Uniswap V3 Individual (`PWNUniswapV3IndividualProduct`)

The borrower proposes against one LP position (`isProposerLender` is always false):

```solidity
struct Proposal {
    uint256 collateralId; bool token0Denominator; address creditAddress; uint256 creditAmount;
    address[] feedIntermediaryDenominations; bool[] feedInvertFlags;
    uint256 acceptableLoanToValue; uint256 interestAPR; uint256 duration; uint256 liquidationLoanToValue;
    uint256 nonceSpace; uint256 nonce; uint256 expiration; bytes32 proposerSpecHash;
    address allowedAcceptor; address loanContract;
}
// proposalData = abi.encode(proposal)   (no AcceptorValues)
```

At acceptance the LP is valued in credit terms via Chainlink, and `creditAmount / lpValue` must be ≤ `acceptableLoanToValue`. The collateral is the position manager NFT, so the borrower approves it (`approve(PWNLoan, tokenId)`).

## Uniswap V3 Set (`PWNUniswapV3SetProduct`)

The lender proposes a credit line against any LP whose pair matches the allowlists (`isProposerLender` is always true):

```solidity
struct Proposal {
    address[] tokenAAllowlist; address[] tokenBAllowlist; address creditAddress;
    address[] feedIntermediaryDenominations; bool[] feedInvertFlags;
    uint256 acceptableLoanToValue; uint256 interestAPR; uint256 duration; uint256 liquidationLoanToValue;
    uint256 minCreditAmount; uint256 availableCreditLimit; bytes32 utilizedCreditId;
    uint256 nonceSpace; uint256 nonce; uint256 expiration; bytes32 proposerSpecHash;
    address allowedAcceptor; address loanContract;
}
struct AcceptorValues { uint256 collateralId; uint256 tokenAIndex; uint256 tokenBIndex; uint256 creditAmount; }
```

## Crowdsource lender vault (`PWNCrowdsourceLenderVault`, ERC-4626)

The vault pools one credit asset from many depositors (idle funds go to Aave when a market exists). At deployment it publishes **one** on-chain Installments offer whose lender is the vault, with lender hooks pointing at itself. Its stages:

1. **POOLING:** deposit and withdraw freely.
2. **RUNNING:** one borrower accepted the offer. No deposits. Withdrawals claim repayments as they arrive.
3. **ENDING:** the loan was repaid or defaulted. `redeem` returns credit plus, after a default, a pro-rata share of the collateral (it liquidates automatically).

Mainnet `crowdsourceLenderVault` (`0x77A63952572Dd0EAa7Fd21a3fDeaa80b4071A5e8`) is one specific USDC vault instance. Inspect `asset()`, `loanId()` and `totalAssets()` before depositing. Its proposal terms are in the `ProposalAcceptable` event emitted at its deployment, with the proposer being the vault address. The offer's `proposerSpecHash` commits to the vault as both create and repayment hook, so an acceptor must pass that lender spec: `scan` adds it to the document as `.proposerSpec`. Because the vault is its own repayment hook, repayments go to it directly and nobody calls `claim`.
