# Elastic Chainlink pricing

The contract is `PWNSimpleLoanElasticChainlinkProposal` v1.0, whose address differs per chain, together with the library `src/loan/lib/Chainlink.sol`.

## Formula

```
price, priceDecimals = price of 1 credit unit expressed in collateral, walked along the feed path
if collDec > credDec: creditAmount *= 10^(collDec - credDec)
collateral = creditAmount * price / 10^priceDecimals
collateral = collateral * 1e4 / loanToValue
if collDec < credDec: collateral /= 10^(credDec - collDec)
```

- Decimals come from `decimals()`; a token without it counts as 0 decimals.
- WETH is replaced by `ETH` (`0xEeee…EEeE`) when looking up feeds. Each deployment hard-codes its chain's WETH.
- **The path you choose changes the result.** For example, USDC → WETH via the direct USDC/ETH feed and via USD return different collateral amounts, because the feeds update independently. Quote each candidate path with `getCollateralAmount` before choosing.

## Feed path

- `feedIntermediaryDenominations` lists the hops between the credit asset and the collateral asset: `credit → d[0] → … → d[n-1] → collateral`. There are at most 4 intermediaries, so at most 5 feeds (`IntermediaryDenominationsOutOfBounds`).
- `feedInvertFlags` has length `n + 1`, otherwise `ChainlinkInvalidInputLenghts`. For hop `i`, from `a` to `b`:
  - `false` reads the feed `getFeed(a, b)`, meaning "price of a in b";
  - `true` reads `getFeed(b, a)` and inverts it.

Denomination pseudo-addresses:

| | Address |
|---|---|
| ETH | `0xEeeeeEeeeEeEeeEeEeEeeEEEeeeeEeeeeeeeEEeE` |
| BTC | `0xbBbBBBBbbBBBbbbBbbBbbbbBBbBbbbbBbBbbBBbB` |
| USD | `0x0000000000000000000000000000000000000348` |
| EUR | `0x00000000000000000000000000000000000003d2` |

The EUR address comes from the SDK. Mainnet's registry had no EUR/USD feed when last verified.

Common paths. Each one quoted successfully on mainnet when last verified; confirm the feeds before use, especially on other chains:

| Credit → Collateral | intermediaries | invert flags | feeds read |
|---|---|---|---|
| USDC → WETH | `[]` | `[false]` | USDC/ETH |
| USDC → WETH | `[USD]` | `[false, true]` | USDC/USD, then ETH/USD inverted |
| USDT → WETH | `[USD]` | `[false, true]` | USDT/USD, then ETH/USD inverted |
| WETH → USDC | `[USD]` | `[false, true]` | ETH/USD, then USDC/USD inverted |
| USDC → WBTC | `[USD, BTC]` | `[false, true, true]` | USDC/USD, BTC/USD inverted, WBTC/BTC inverted |

## Feed registry

Pricing uses **PWN's own** Chainlink-style registry, `chainlinkFeedRegistry` in `assets/deployments.json` (`0x8D5e90706E52a52853dA9A14fA1c63889a412851` on the chains that have it). It is not Chainlink's official FeedRegistry.

- Only pairs the PWN DAO registered work.
- Check a pair with `cast call <registry> "getFeed(address,address)(address)" <base> <quote>`. It reverts with "Feed not found" if the pair is missing.

Mainnet pairs present when last verified. APE/ETH, for example, was **not** registered, even though Chainlink publishes it:

| Pair | Feed |
|---|---|
| ETH/USD | `0x5f4eC3Df9cbd43714FE2740f5E3616155c5b8419` |
| USDC/USD | `0x8fFfFfd4AfB6115b954Bd326cbe7B4BA576818f6` |
| USDT/USD | `0x3E7d1eAB13ad0104d2750B8863b489D65364e32D` |
| DAI/USD | `0xAed0c38402a5d19df6E4c03F4E2DceD6e29c1ee9` |
| BTC/USD | `0xF4030086522a5bEEa4988F8cA5B36dbC97BeE88c` |
| WBTC/BTC | `0xfdFD9C85aD200c506Cf9e21F1FD8dd01932FBB23` |
| USDC/ETH | `0x986b5E1e1755e3C2440e960477f25201B0a8bbD4` |
| BTC/ETH | `0xdeb288F737066589598e9214E782fa5A8eD689e8` |

## Failure modes at acceptance

| Error | Cause |
|---|---|
| `ChainlinkFeedPriceTooOld(feed, updatedAt)` | A feed on the path was last updated more than 1 day ago. Low-heartbeat feeds can hit this in quiet markets. On a fork, don't warp before accepting. |
| `ChainlinkFeedReturnedNegativePrice` | The feed returned a negative answer |
| "Feed not found" (string revert from the registry) | The pair is not registered: use another path |
| `L2SequencerDown` / `GracePeriodNotOver` | On L2s the sequencer uptime feed reports down, or it has been up for 10 minutes or less |
| `ChainlinkInvalidInputLenghts` | The flags length is not intermediaries length + 1 |
| `MinCreditAmountNotSet`, `InsufficientCreditAmount` | `minCreditAmount` is 0, or the acceptor's `creditAmount` is below it |

## Notes for proposers

- **Lender (offer):** the LTV is your safety margin at origination only. Nothing liquidates the loan later; the loan defaults only on time. Size `durationOrDate` and LTV for that.
- **Borrower (request):** the collateral pulled from you is computed at the lender's acceptance. Your **allowance is your cap**: approve at most the collateral you are willing to lock.
- The SDK's `getFeedData` helper has a static routing table for 9 chains. The on-chain registry is the source of truth.
