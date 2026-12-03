#!/usr/bin/env bash
# fork-rehearsal.sh — rehearse a full PWN v1.5 loan lifecycle on a local anvil fork.
#
# Start a fork first, e.g.:
#   anvil --fork-url "$MAINNET_RPC" --port 8546
# then:
#   ETH_RPC_URL=http://127.0.0.1:8546 ./fork-rehearsal.sh
#
# What it does (all on the fork, with throwaway keys):
#   1. funds a fresh lender with USDC (impersonating CREDIT_WHALE) and a fresh borrower with WETH
#   2. lender publishes an on-chain Installments OFFER (multi-use credit limit)
#   3. `scan` discovers it, borrower `check`s and `accept`s it
#   4. borrower publishes an on-chain REQUEST, lender accepts it
#   5. time passes, borrower repays part, lender claims, borrower repays the rest, lender claims
#
# Env overrides (defaults are Ethereum mainnet):
#   CREDIT (USDC), COLLATERAL (WETH), CREDIT_WHALE, FEED_DENOMS ("[]"), FEED_INVERT ("[false]")
#
# Uses anvil-only RPC methods (anvil_setBalance, anvil_impersonateAccount, evm_increaseTime).
# Never point this at a real network.

set -euo pipefail
: "${ETH_RPC_URL:?set ETH_RPC_URL to an anvil fork}"
export ETH_RPC_URL

PWN="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/pwn.sh"
CREDIT="${CREDIT:-0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48}"      # USDC (6 decimals)
COLLATERAL="${COLLATERAL:-0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2}" # WETH (deposit() wraps ETH)
CREDIT_WHALE="${CREDIT_WHALE:-0x37305B1cD40574E4C5Ce33f8e8306Be057fD7341}"
FEED_DENOMS="${FEED_DENOMS:-[]}"
FEED_INVERT="${FEED_INVERT:-[false]}"

client="$(cast client)"
[[ "$client" == anvil* ]] || { echo "refusing: ETH_RPC_URL is not anvil ($client)" >&2; exit 1; }

step() { printf '\n=== %s\n' "$*" >&2; }
bal() { cast call "$1" "balanceOf(address)(uint256)" "$2" | awk '{print $1}'; }

TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
LPK="$(cast wallet new --json | jq -r '.[0].private_key')"; LENDER="$(cast wallet address --private-key "$LPK")"
BPK="$(cast wallet new --json | jq -r '.[0].private_key')"; BORROWER="$(cast wallet address --private-key "$BPK")"

step "fund lender $LENDER and borrower $BORROWER"
for a in "$LENDER" "$BORROWER" "$CREDIT_WHALE"; do cast rpc anvil_setBalance "$a" 0x56BC75E2D63100000 >/dev/null; done
cast rpc anvil_impersonateAccount "$CREDIT_WHALE" >/dev/null
cast send --unlocked --from "$CREDIT_WHALE" "$CREDIT" "transfer(address,uint256)" "$LENDER" 20000000000 >/dev/null
cast send --unlocked --from "$CREDIT_WHALE" "$CREDIT" "transfer(address,uint256)" "$BORROWER" 1000000000 >/dev/null
cast send --private-key "$BPK" "$COLLATERAL" "deposit()" --value 10ether >/dev/null
echo "lender credit: $(bal "$CREDIT" "$LENDER")  borrower collateral: $(bal "$COLLATERAL" "$BORROWER")" >&2

START_BLOCK="$(cast block-number)"

step "lender publishes on-chain offer"
cat >"$TMP/offer.json" <<EOF
{
  "product": "installments",
  "proposal": {
    "collateralAddress": "$COLLATERAL",
    "creditAddress": "$CREDIT",
    "feedIntermediaryDenominations": $FEED_DENOMS,
    "feedInvertFlags": $FEED_INVERT,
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
PWN_SIGNER="--private-key $LPK" "$PWN" propose "$TMP/offer.json" >"$TMP/made.json"
PWN_SIGNER="--private-key $LPK" "$PWN" approve "$CREDIT" 10000000000 >/dev/null
jq -c '{hash, proposer}' "$TMP/made.json" >&2

step "borrower scans and checks"
"$PWN" scan --from-block "$START_BLOCK" --product installments >"$TMP/scan.jsonl"
jq -c '{hash, proposer, live}' "$TMP/scan.jsonl" >&2
head -1 "$TMP/scan.jsonl" | "$PWN" check - --credit-amount 1000000000 2>/dev/null | jq -c '{acceptableNow, quote}' >&2

step "borrower accepts (1000 credit units)"
ID="$(head -1 "$TMP/scan.jsonl" | PWN_SIGNER="--private-key $BPK" "$PWN" accept - --credit-amount 1000000000 --approve | jq -r .loanId)"
"$PWN" loan "$ID" | jq -c '{loanId: "'"$ID"'", statusName, principal, debt, limit: .productData.currentDebtLimit}' >&2

step "borrower publishes on-chain request; lender accepts"
jq '.proposal.isProposerLender = false | .proposal.availableCreditLimit = "0"' "$TMP/offer.json" >"$TMP/request.json"
PWN_SIGNER="--private-key $BPK" "$PWN" propose "$TMP/request.json" >"$TMP/req-made.json"
PWN_SIGNER="--private-key $BPK" "$PWN" approve "$COLLATERAL" max >/dev/null
"$PWN" check "$TMP/req-made.json" --credit-amount 500000000 2>/dev/null | jq -c '{acceptableNow, quote}' >&2 || true
ID2="$(PWN_SIGNER="--private-key $LPK" "$PWN" accept "$TMP/req-made.json" --credit-amount 500000000 --approve | jq -r .loanId)"
"$PWN" loan "$ID2" | jq -c '{loanId: "'"$ID2"'", statusName, borrower, loanOwner, principal}' >&2

step "off-chain variant: borrower signs a request digest, lender accepts with the signature"
PWN_SIGNER="--private-key $BPK" "$PWN" sign "$TMP/request.json" >"$TMP/req-signed.json"
jq -c '{hash, signature: (.signature[0:20] + "...")}' "$TMP/req-signed.json" >&2
ID3="$(PWN_SIGNER="--private-key $LPK" "$PWN" accept "$TMP/req-signed.json" --credit-amount 200000000 --approve | jq -r .loanId)"
"$PWN" loan "$ID3" | jq -c '{loanId: "'"$ID3"'", statusName, principal}' >&2

# Note: oracle-priced acceptance needs Chainlink feeds updated within the last day,
# so every accept happens before warping time forward.
step "3 days later: partial repay 400, lender claims"
cast rpc evm_increaseTime 259200 >/dev/null; cast rpc evm_mine >/dev/null
PWN_SIGNER="--private-key $BPK" "$PWN" repay "$ID" 400000000 --approve >/dev/null
"$PWN" loan "$ID" | jq -c '{statusName, principal, debt, unclaimedRepayment}' >&2
PWN_SIGNER="--private-key $LPK" "$PWN" claim "$ID" >/dev/null

step "full repay, lender claims"
PWN_SIGNER="--private-key $BPK" "$PWN" repay "$ID" 0 --approve >/dev/null
"$PWN" loan "$ID" | jq -c '{statusName, unclaimedRepayment}' >&2
PWN_SIGNER="--private-key $LPK" "$PWN" claim "$ID" >/dev/null
"$PWN" loan "$ID" | jq -c '{statusName}' >&2
echo "lender credit: $(bal "$CREDIT" "$LENDER")  borrower collateral: $(bal "$COLLATERAL" "$BORROWER")" >&2

step "done"
