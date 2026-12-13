# PWN Protocol

PWN is a protocol for peer-to-peer (P2P) loans. Its smart contracts support ERC20, ERC721 and ERC1155 assets.

> This branch contains **PWN v1.5**. For v1.3 (`PWNSimpleLoan` and its proposals), which is still live on many chains, see [Previous versions](#previous-versions).

## About

In v1.5, loans are built from pluggable modules and product contracts. A product combines the proposal, interest, default and liquidation logic for one kind of loan. This lets PWN offer pool-like lending products while keeping every loan P2P.

- **Installments product**: long-term loans that the borrower repays over time. Collateral is priced by Chainlink, interest is a fixed APR, and the debt limit decreases linearly to zero over the loan's duration. If the debt goes above the limit, the lender can take the collateral.
- **Crowdsourced lending**: `PWNCrowdsourceLenderVault` pools liquidity from many lenders into a single Installments proposal. It is an ERC4626 vault, so depositors receive vault shares.
- **Hooks**: lenders and borrowers can attach create and repayment hooks, for example to source credit from Aave, Compound or ERC4626 vaults.

The repo also contains the Stable, Fixed and Uniswap v3 products. They are not deployed yet.

## Developer Documentation

The [PWN Developer Docs](https://dev-docs.pwn.xyz/) and the [user docs](https://docs.pwn.xyz/) currently cover v1.3. They don't document v1.5 yet. For v1.5, read the Solidity source in this repo, [`deployments/protocol/v1.5.json`](deployments/protocol/v1.5.json) and the `pwn-protocol-v1-5` [agent skill](#ai-agents).

For the new crowdsource vault claim interface, transfer semantics, and settlement accounting, see [Crowdsource repayment claims](docs/crowdsource-repayments.md).

## Deployment

v1.5 is deployed on Ethereum and Sepolia.

| Name                     | Ethereum (1)                               | Sepolia (11155111)                         |
|--------------------------|--------------------------------------------|--------------------------------------------|
| Loan                     | 0xc58791ec351349a82036aE712976109C10e34217 | 0xc58791ec351349a82036aE712976109C10e34217 |
| Installments Product     | 0xE24D470DfDA38Ace1E154f55997DF34859892970 | 0x366a95aDB86282d53c905F9b7d62746b02C4F679 |

Each deal gets its own `PWNCrowdsourceLenderVault`, so vault addresses aren't listed here.

### Shared contracts

v1.5 uses these contracts together with v1.3. They have the same address on every chain where PWN is deployed. The only exception is the Chainlink Feed Registry, which isn't deployed on Unichain or World Chain:

| Name                     | Address                                    |
|--------------------------|--------------------------------------------|
| Config                   | 0xd52a2898d61636bB3eEF0d145f05352FF543bdCC |
| Hub                      | 0x37807A2F031b3B44081F4b21500E5D70EbaDAdd5 |
| LOAN Token               | 0x4440C069272cC34b80C7B11bEE657D0349Ba9C23 |
| Revoked Nonce            | 0x972204fF33348ee6889B2d0A3967dB67d7b08e4c |
| Utilized Credit          | 0x8E6F44DEa3c11d69C63655BDEcbA25Fa986BCE9D |
| Category Registry        | 0xbB2168d5546A94AE2DA9254e63D88F7f137B2534 |
| Chainlink Feed Registry  | 0x8D5e90706E52a52853dA9A14fA1c63889a412851 |

Both versions mint loans as the same LOAN token. `PWNLOAN.loanContract(id)` returns the loan contract that a LOAN id belongs to.

You can find all v1.5 addresses in [`deployments/protocol/v1.5.json`](deployments/protocol/v1.5.json).

## Previous versions

### v1.3

v1.3 (`PWNSimpleLoan` with the Simple, List, Elastic, Elastic Chainlink and Dutch Auction proposals) is still live on Ethereum, Optimism, Binance Smart Chain, Gnosis Chain, Unichain, Polygon, Sonic, World Chain, Base, Arbitrum, Celo, Ink, Linea and Sepolia. The Elastic Chainlink Proposal isn't deployed on Unichain, World Chain or Ink.

- **Source code**: the [`v1.3.1` tag](https://github.com/PWNDAO/pwn_protocol/tree/v1.3.1), the last state of this repo before v1.5. The [`v1.3` tag](https://github.com/PWNDAO/pwn_protocol/tree/v1.3) predates the redeployed Elastic Chainlink Proposal and the newer chains.
- **Addresses**: the [v1.3.1 README](https://github.com/PWNDAO/pwn_protocol/tree/v1.3.1#deployment) and [`deployments/protocol/v1.3.json`](deployments/protocol/v1.3.json).

## AI agents

Two agent skills from [PWNDAO/agent-skills](https://github.com/PWNDAO/agent-skills) teach AI coding agents (Claude Code, Codex, Cursor, GitHub Copilot and others) to work with PWN:

- [`pwn-protocol-v1-5`](https://github.com/PWNDAO/agent-skills/tree/main/skills/pwn-protocol-v1-5), for the v1.5 contracts in this repo: build, publish, sign and accept Installments loan proposals; track the declining debt limit and the minimum repayment that keeps a loan safe; repay, claim, liquidate or revoke; deposit into and redeem crowdsource lender vaults; and decode reverts. Its references explain products, hooks, the Installments maths and every custom error.
- [`pwn-protocol-v1-3`](https://github.com/PWNDAO/agent-skills/tree/main/skills/pwn-protocol-v1-3), for the v1.3 contracts (`PWNSimpleLoan` and its proposal types) from the [`v1.3.1` tag](https://github.com/PWNDAO/pwn_protocol/tree/v1.3.1).

Install them with:

```sh
npx skills add PWNDAO/agent-skills
```

In Claude Code, you can also run `/plugin marketplace add PWNDAO/agent-skills` and then `/plugin install pwn-protocol-v1-5@pwn-agent-skills`. See [PWNDAO/agent-skills](https://github.com/PWNDAO/agent-skills) for details.

## Contributing

We welcome contributions from the community. If you're a developer interested in contributing to PWN, please see our developer docs for more information.

## Contact

If you have any questions or suggestions, feel free to reach out to us. We're always happy to hear from our users.
