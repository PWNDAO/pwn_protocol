# Error selectors (PWN v1.5)

Decode reverts with `cast decode-error <revertData>` first; if cast does not know the selector, look it up here.
Generated from `src/**/*.sol` (+ MultiToken) with `cast sig`. Common causes are listed for the errors agents hit most.

| Selector | Error | Defined in | Common cause |
|---|---|---|---|
| `0xf6b4f42e` | `ChainlinkFeedPriceTooOld(address,uint256)` | Chainlink.sol | A feed on the path is >1 day old (stale feed, or a fork that was time-warped). Retry later / pick another path. |
| `0xdb2ca651` | `ChainlinkFeedReturnedNegativePrice(address,int256,uint256)` | Chainlink.sol |  |
| `0x36cb02c7` | `ChainlinkInvalidInputLenghts()` | Chainlink.sol | feedInvertFlags.length must equal feedIntermediaryDenominations.length + 1. |
| `0xf52960e8` | `GracePeriodNotOver(uint256,uint256)` | Chainlink.sol | L2 sequencer recently restarted; wait out the grace period. |
| `0x4aa6900e` | `IntermediaryDenominationsOutOfBounds(uint256,uint256)` | Chainlink.sol | More than 4 intermediary denominations. |
| `0xfe6001e8` | `L2SequencerDown()` | Chainlink.sol | L2 sequencer down; wait. |
| `0xb251f346` | `UnsupportedCategory(uint8)` | MultiToken.sol |  |
| `0x9c4d7658` | `InvalidLenderDataLength()` | PWN4626VaultLenderHook.sol, PWNCompoundLenderHook.sol |  |
| `0x2878377c` | `InvalidVaultAsset(address,address)` | PWN4626VaultLenderHook.sol |  |
| `0x6a91f93d` | `LenderZeroAddress()` | PWN4626VaultLenderHook.sol, PWNAaveLenderHook.sol, PWNCompoundLenderHook.sol, PWNDirectLenderRepaymentHook.sol |  |
| `0x006f8d4b` | `RepaymentZero()` | PWN4626VaultLenderHook.sol, PWNAaveLenderHook.sol, PWNCompoundLenderHook.sol, PWNDirectLenderRepaymentHook.sol |  |
| `0x3ed89a2e` | `DataNotEmpty()` | PWNAaveLenderHook.sol, PWNDirectLenderRepaymentHook.sol |  |
| `0xb3b1672e` | `HealthFactorBelowMin(uint256,uint256)` | PWNAaveLenderHook.sol |  |
| `0x4397288a` | `PoolZeroAddress()` | PWNAaveLenderHook.sol |  |
| `0xda6a56c3` | `InvalidPoolAddress()` | PWNCompoundLenderHook.sol |  |
| `0xe12aeae7` | `InvalidComputerContract(address,address)` | PWNConfig.sol |  |
| `0xf6696bd5` | `InvalidFeeValue(uint256,uint256)` | PWNConfig.sol |  |
| `0xbf67d0ce` | `ZeroFeeCollector()` | PWNConfig.sol |  |
| `0xa9fcf0f5` | `ZeroLoanContract()` | PWNConfig.sol |  |
| `0xc0eb92aa` | `CallerNotAllowedAcceptor(address,address)` | every product | proposal.allowedAcceptor is set to someone else. |
| `0xa4ce7f29` | `CallerNotLoanContract(address,address)` | every product | proposal.loanContract is not the PWNLoan being called. |
| `0x25c36367` | `DurationTooShort()` | every product | duration < 10 minutes. |
| `0xaa2fd925` | `Expired(uint256,uint256)` | every product | block.timestamp >= proposal.expiration. |
| `0xd0b75397` | `InsufficientCreditAmount(uint256,uint256)` | every product | creditAmount < minCreditAmount. |
| `0x6f26fc9d` | `InvalidAcceptableLoanToValue()` | PWNFixedProduct.sol, PWNStableProduct.sol, PWNUniswapV3IndividualProduct.sol, PWNUniswapV3SetProduct.sol | acceptableLoanToValue is 0 or > 10000. |
| `0x3bd75c4f` | `InvalidLiquidationLoanToValue()` | PWNFixedProduct.sol, PWNStableProduct.sol, PWNUniswapV3IndividualProduct.sol, PWNUniswapV3SetProduct.sol | liquidationLoanToValue < acceptableLoanToValue or > 10000. |
| `0x43e47d75` | `InvalidLoanToValue()` | PWNFixedProduct.sol, PWNInstallmentsProduct.sol, PWNStableProduct.sol | LTV out of range. Installments: 0 or > 10000. Fixed/Stable: acceptor LTV above acceptableLoanToValue, or not equal to it when the proposer is the borrower. |
| `0x51f961c2` | `LiquidationDataNotEmpty()` | every product |  |
| `0xa6f5a38b` | `LoanNotInitialized()` | every product |  |
| `0xb07c23c6` | `LoanToValueZero()` | PWNFixedProduct.sol, PWNInstallmentsProduct.sol, PWNStableProduct.sol |  |
| `0xde191c82` | `MinCreditAmountNotSet()` | every product | Proposal has minCreditAmount = 0 (invalid). |
| `0x7016bd9b` | `InvalidInputData()` | PWNHub.sol |  |
| `0xfaa7c3dc` | `LiquidatorNotLoanOwner(address,address,address,uint256)` | PWNInstallmentsProduct.sol | Installments loans can only be liquidated by the LOAN token owner. |
| `0x96749c83` | `PostponementBiggerThanDuration()` | PWNInstallmentsProduct.sol | Installments: postponement must be < duration. |
| `0xf8932b2d` | `CallerMissingHubTag(bytes32)` | PWNLOAN.sol |  |
| `0xe8ed1892` | `InvalidLoanContractCaller()` | PWNLOAN.sol |  |
| `0x4d56343a` | `AcceptorIsProposer(address)` | PWNLoan.sol | You tried to accept your own proposal. Use another wallet. |
| `0x3c698d79` | `CallerNotBorrower()` | PWNLoan.sol |  |
| `0x54147b02` | `CallerNotLOANTokenHolder()` | PWNLoan.sol | Only the current LOAN token owner can claim. |
| `0xedd7338f` | `CallerNotVault()` | PWNLoan.sol |  |
| `0x796f2494` | `DefaultedOnCreation()` | PWNLoan.sol | Terms would already be in default at creation (e.g. LTV/LLTV vs. current price). |
| `0x9c99add5` | `HookZeroAddress()` | PWNLoan.sol |  |
| `0xe114b9ef` | `InvalidHookReturnValue(bytes32,bytes32)` | PWNLoan.sol |  |
| `0x0642c7c2` | `InvalidMultiTokenAsset(uint8,address,uint256,uint256)` | PWNLoan.sol | Asset fails MultiToken validation (wrong category, ERC20 with id != 0, ...). |
| `0x83e171e6` | `InvalidProposerSpecHash(bytes32,bytes32)` | PWNLoan.sol | Proposer spec (hooks) passed at acceptance does not hash to proposal.proposerSpecHash. With no hooks both must be empty / 0x0. |
| `0xf36c015e` | `InvalidRepaymentAmount(uint256,uint256)` | PWNLoan.sol | Repayment larger than current debt; pass 0 to repay everything. |
| `0x1792c4a5` | `LoanContextLocked(uint256)` | PWNLoan.sol | Reentrancy into the same loan id (usually a hook calling back). |
| `0xeba87568` | `LoanNotDefaulted()` | PWNLoan.sol | liquidate() on a loan that is not DEFAULTED. |
| `0x31fe4d5d` | `LoanNotRunning()` | PWNLoan.sol | Repay on a loan that is DEFAULTED, REPAID or does not exist. Check `loan <id>` (installments default early if debt exceeds the debt limit). |
| `0x969bf728` | `NothingToClaim()` | PWNLoan.sol | No unclaimedRepayment for this loan. |
| `0x2cfac27c` | `ZeroPrincipal()` | PWNLoan.sol | creditAmount is 0. |
| `0xb41f6d39` | `BorrowerMismatch()` | PWNRefinanceBorrowerCreateHook.sol |  |
| `0x8ec64059` | `BorrowerZeroAddress()` | PWNRefinanceBorrowerCreateHook.sol |  |
| `0x50a17f14` | `CallerNotActiveLoan()` | PWN4626VaultLenderHook.sol, PWNAaveLenderHook.sol, PWNCompoundLenderHook.sol, PWNRefinanceBorrowerCreateHook.sol |  |
| `0x4a2aecd4` | `CollateralMismatch()` | PWNRefinanceBorrowerCreateHook.sol |  |
| `0xdf7d5123` | `CreditMismatch()` | PWNRefinanceBorrowerCreateHook.sol |  |
| `0x1239b8fc` | `CreditZeroAddress()` | PWN4626VaultLenderHook.sol, PWNAaveLenderHook.sol, PWNCompoundLenderHook.sol, PWNDirectLenderRepaymentHook.sol, PWNRefinanceBorrowerCreateHook.sol |  |
| `0x76a60be9` | `HubZeroAddress()` | PWN4626VaultLenderHook.sol, PWNAaveLenderHook.sol, PWNCompoundLenderHook.sol, PWNRefinanceBorrowerCreateHook.sol |  |
| `0xab93927b` | `PrincipalZero()` | PWN4626VaultLenderHook.sol, PWNAaveLenderHook.sol, PWNCompoundLenderHook.sol, PWNRefinanceBorrowerCreateHook.sol |  |
| `0x1725d64a` | `AddressMissingHubTag(address,bytes32)` | every product, PWNRevokedNonce.sol, PWNUtilizedCredit.sol | Product/loan not registered in PWNHub (wrong address or undeployed product). |
| `0xea3651f8` | `NonceAlreadyRevoked(address,uint256,uint256)` | PWNRevokedNonce.sol |  |
| `0x4211860a` | `NonceNotUsable(address,uint256,uint256)` | PWNRevokedNonce.sol | Proposal nonce already consumed (single-use proposal accepted), revoked, or the proposer moved to a new nonce space. |
| `0x0e96aab8` | `InvalidSignature(address,bytes32)` | PWNSignatureChecker.sol | Not published on-chain for this proposer+hash and the signature does not match. Wrong proposer, modified proposal fields, wrong product address, or signed with eth_signTypedData (sign the raw digest instead). |
| `0x2c33b568` | `InvalidSignatureLength(uint256)` | PWNSignatureChecker.sol | Empty or malformed signature on a proposal that was never published on-chain (or was retracted with makeProposalUnacceptable). |
| `0x780785a5` | `InvalidLPTokenPair()` | PWNUniswapV3IndividualProduct.sol, PWNUniswapV3SetProduct.sol |  |
| `0xb22155cd` | `InvalidLoanToValue(uint256,uint256)` | PWNUniswapV3IndividualProduct.sol, PWNUniswapV3SetProduct.sol | Uniswap V3: credit amount / LP value is above acceptableLoanToValue. |
| `0x366bb281` | `AvailableCreditLimitExceeded(address,bytes32,uint256,uint256)` | PWNUtilizedCredit.sol | Multi-use proposal budget (availableCreditLimit for utilizedCreditId) is used up; lower creditAmount. |
| `0x8bff8a7a` | `IncompleteTransfer()` | PWNVault.sol | Token moved a different amount than requested (fee-on-transfer / rebasing token). |
| `0x82a1dea1` | `UnsupportedTransferFunction()` | PWNVault.sol |  |
| `0xbb773373` | `VaultTransferSameSourceAndDestination(address)` | PWNVault.sol |  |
