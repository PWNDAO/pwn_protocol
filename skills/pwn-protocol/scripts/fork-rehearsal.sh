#!/usr/bin/env bash
# fork-rehearsal.sh — rehearse the whole PWN v1.5 loan lifecycle on a local anvil fork.
#
# Start a fork first, e.g.:
#   anvil --fork-url "$MAINNET_RPC" --port 8546
# then:
#   ETH_RPC_URL=http://127.0.0.1:8546 ./fork-rehearsal.sh
#
# What it does (all on the fork, with throwaway keys), asserting the outcome of each step:
#   1. funds a fresh lender with USDC (impersonating CREDIT_WHALE) and a fresh borrower with WETH
#   2. lender publishes an on-chain Installments OFFER with a multi-use credit limit
#   3. `scan` discovers it, borrower `check`s and `accept`s it
#   4. borrower publishes an on-chain REQUEST, lender accepts it (the offer stays funded)
#   5. borrower signs a request off-chain, lender accepts it with the signature
#   6. borrower fills the multi-use offer a second time; the credit limit tracks both fills
#   7. dry run: `accept --approve` prints the unsigned txs and changes nothing
#   8. lender withdraws the offer; scan, check and accept all see it as dead
#   9. 3 days later: partial repay, claim, full repay, claim; the loan ends DEAD, the lender received
#      exactly what the borrower paid, and the interest matches the product's formula
#  10. 5 more days: the unpaid request loan defaults; the borrower can't liquidate it, the lender can
#
# Env overrides (defaults are Ethereum mainnet):
#   CREDIT (USDC), COLLATERAL (WETH), CREDIT_WHALE, FEED_DENOMS ("[]"), FEED_INVERT ("[false]")
#
# Uses anvil-only RPC methods (anvil_setBalance, anvil_impersonateAccount, evm_increaseTime).
# Never point this at a real network. The throwaway keys are passed with --private-key, which is
# fine here and only here (see PWN_SIGNER in pwn.sh).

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
ok() { echo "  ok: $*" >&2; }
fail() { echo "FAILED: $*" >&2; exit 1; }
expect() { # expect <description> <actual> <expected>
  [[ "$2" == "$3" ]] || fail "$1: got '$2', expected '$3'"
  ok "$1 = $3"
}
expect_revert() { # expect_revert <description> <error name> <error selector> <command...>
  local what="$1" name="$2" selector="$3" out; shift 3
  if out="$("$@" 2>&1)"; then fail "$what succeeded"; fi
  grep -q -e "$name" -e "$selector" <<<"$out" || fail "$what reverted, but not with $name: $(tail -1 <<<"$out")"
  ok "$what reverts with $name"
}
# Amounts below stay under 2^63, so plain bash arithmetic is exact.
bal() { cast call "$1" "balanceOf(address)(uint256)" "$2" | awk '{print $1}'; }
allowance() { cast call "$1" "allowance(address,address)(uint256)" "$2" "$("$PWN" addresses | jq -r .loan)" | awk '{print $1}'; }
loan_field() { "$PWN" loan "$1" | jq -r "$2"; }
warp() { cast rpc evm_increaseTime "$1" >/dev/null; cast rpc evm_mine >/dev/null; }
as_lender() { PWN_SIGNER="--private-key $LPK" "$PWN" "$@"; }
as_borrower() { PWN_SIGNER="--private-key $BPK" "$PWN" "$@"; }

TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
LPK="$(cast wallet new --json | jq -r '.[0].private_key')"; LENDER="$(cast wallet address --private-key "$LPK")"
BPK="$(cast wallet new --json | jq -r '.[0].private_key')"; BORROWER="$(cast wallet address --private-key "$BPK")"

step "1. fund lender $LENDER and borrower $BORROWER"
for a in "$LENDER" "$BORROWER" "$CREDIT_WHALE"; do cast rpc anvil_setBalance "$a" 0x56BC75E2D63100000 >/dev/null; done
cast rpc anvil_impersonateAccount "$CREDIT_WHALE" >/dev/null
cast send --unlocked --from "$CREDIT_WHALE" "$CREDIT" "transfer(address,uint256)" "$LENDER" 20000000000 >/dev/null
cast send --unlocked --from "$CREDIT_WHALE" "$CREDIT" "transfer(address,uint256)" "$BORROWER" 1000000000 >/dev/null
cast send --private-key "$BPK" "$COLLATERAL" "deposit()" --value 8ether >/dev/null
echo "lender credit: $(bal "$CREDIT" "$LENDER")  borrower collateral: $(bal "$COLLATERAL" "$BORROWER")" >&2

START_BLOCK="$(cast block-number)"

step "2. lender publishes an on-chain offer (up to 10,000 USDC across fills)"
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
as_lender propose "$TMP/offer.json" >"$TMP/made.json"
as_lender approve "$CREDIT" 10000000000 >/dev/null
OFFER_HASH="$(jq -r .hash "$TMP/made.json")"
ok "offer $OFFER_HASH"

step "3. borrower scans, checks and accepts 1,000 USDC"
"$PWN" scan --from-block "$START_BLOCK" --product installments >"$TMP/scan.jsonl"
expect "live offers found by scan" "$(jq -r --arg h "$OFFER_HASH" 'select(.hash == $h) | .live' "$TMP/scan.jsonl")" "true"
jq -c --arg h "$OFFER_HASH" 'select(.hash == $h)' "$TMP/scan.jsonl" >"$TMP/offer-doc.json"
"$PWN" check "$TMP/offer-doc.json" --credit-amount 1000000000 2>/dev/null >"$TMP/check.json"
jq -c '{acceptableNow, quote}' "$TMP/check.json" >&2
expect "check acceptableNow" "$(jq -r .acceptableNow "$TMP/check.json")" "true"
ID1="$(as_borrower accept "$TMP/offer-doc.json" --credit-amount 1000000000 --approve | jq -r .loanId)"
"$PWN" loan "$ID1" | jq -c '{loanId: "'"$ID1"'", statusName, principal, debt, limit: .productData.currentDebtLimit}' >&2
expect "loan $ID1 status" "$(loan_field "$ID1" .statusName)" "RUNNING"

step "4. borrower publishes an on-chain request; lender accepts 500 USDC"
jq '.proposal.isProposerLender = false | .proposal.availableCreditLimit = "0"' "$TMP/offer.json" >"$TMP/request.json"
as_borrower propose "$TMP/request.json" >"$TMP/req-made.json"
as_borrower approve "$COLLATERAL" max >/dev/null
ID2="$(as_lender accept "$TMP/req-made.json" --credit-amount 500000000 --approve | jq -r .loanId)"
expect "loan $ID2 lender" "$(loan_field "$ID2" '.loanOwner | ascii_downcase')" "$(tr '[:upper:]' '[:lower:]' <<<"$LENDER")"
# --approve added 500 to the allowance and the loan pulled it, so the offer's remaining 9,000 stays funded.
expect "lender allowance still backing the offer" "$(allowance "$CREDIT" "$LENDER")" "9000000000"

step "5. off-chain variant: borrower signs a request digest, lender accepts 200 USDC with the signature"
as_borrower sign "$TMP/request.json" >"$TMP/req-signed.json"
jq -c '{hash, signature: (.signature[0:20] + "...")}' "$TMP/req-signed.json" >&2
ID3="$(as_lender accept "$TMP/req-signed.json" --credit-amount 200000000 --approve | jq -r .loanId)"
expect "loan $ID3 status" "$(loan_field "$ID3" .statusName)" "RUNNING"

step "6. borrower fills the multi-use offer again (500 USDC)"
ID4="$(as_borrower accept "$TMP/offer-doc.json" --credit-amount 500000000 --approve | jq -r .loanId)"
expect "loan $ID4 status" "$(loan_field "$ID4" .statusName)" "RUNNING"
expect "offer remaining credit after two fills" \
  "$("$PWN" check "$TMP/offer-doc.json" 2>/dev/null | jq -r .remainingCredit)" "8500000000"

step "7. dry run: accept --approve prints unsigned txs and sends nothing"
before="$(allowance "$COLLATERAL" "$BORROWER")"
PWN_DRY_RUN=1 PWN_FROM="$BORROWER" "$PWN" accept "$TMP/offer-doc.json" --credit-amount 100000000 --approve >"$TMP/dry.jsonl"
jq -c '{to, description, data: (.data[0:18] + "...")}' "$TMP/dry.jsonl" >&2
expect "dry-run tx count" "$(wc -l <"$TMP/dry.jsonl" | tr -d ' ')" "2"
expect "dry-run txs" "$(jq -r .description "$TMP/dry.jsonl" | cut -d'(' -f1 | paste -sd, -)" "approve,create"
expect "collateral allowance unchanged by dry run" "$(allowance "$COLLATERAL" "$BORROWER")" "$before"

step "8. lender withdraws the offer"
as_lender withdraw "$OFFER_HASH" >/dev/null
expect "offer live after withdraw" \
  "$("$PWN" scan --from-block "$START_BLOCK" --product installments --all | jq -r --arg h "$OFFER_HASH" 'select(.hash == $h) | .live')" "false"
expect "check onChainAcceptable after withdraw" \
  "$("$PWN" check "$TMP/offer-doc.json" 2>/dev/null | jq -r .onChainAcceptable)" "false"
expect_revert "accepting the withdrawn offer" InvalidSignatureLength 0x2c33b568 \
  as_borrower accept "$TMP/offer-doc.json" --credit-amount 100000000

# Oracle-priced acceptance needs Chainlink feeds updated within the last day,
# so every accept above happens before warping time forward.
step "9. 3 days later: repay loan $ID1 in two parts, lender claims both"
warp 259200
lender_before="$(bal "$CREDIT" "$LENDER")"; borrower_before="$(bal "$CREDIT" "$BORROWER")"
as_borrower repay "$ID1" 400000000 --approve >/dev/null
"$PWN" loan "$ID1" | jq -c '{statusName, principal, debt, unclaimedRepayment}' >&2
expect "unclaimed repayment after partial repay" "$(loan_field "$ID1" .unclaimedRepayment)" "400000000"
as_lender claim "$ID1" >/dev/null
as_borrower repay "$ID1" 0 --approve >/dev/null
expect "loan $ID1 status after full repay" "$(loan_field "$ID1" .statusName)" "REPAID"
as_lender claim "$ID1" >/dev/null
expect "loan $ID1 status after final claim" "$(loan_field "$ID1" .statusName)" "DEAD"

paid=$(( borrower_before - $(bal "$CREDIT" "$BORROWER") ))
received=$(( $(bal "$CREDIT" "$LENDER") - lender_before ))
interest=$(( paid - 1000000000 ))
# The product computes principal * floor(apr * elapsed / 365 days) / 1e4: accrual moves in whole
# APR basis points (every 8.76 hours at 10% APR) and each repayment drops the remainder. 3 days
# (plus a few seconds of block time) of 10% APR on 1,000 USDC is therefore 8 bps = 0.8 USDC, and the
# full repay seconds later adds nothing.
expected=$(( 1000000000 * (1000 * 259200 / (365 * 86400)) / 10000 ))
echo "  borrower paid $paid, lender received $received, interest $interest" >&2
expect "lender received what the borrower paid" "$received" "$paid"
expect "interest (whole-bps accrual)" "$interest" "$expected"

step "10. 5 more days: request loan $ID2 (never repaid) defaults; only the LOAN holder can liquidate"
warp 432000
"$PWN" loan "$ID2" | jq -c '{statusName, debt, limit: .productData.currentDebtLimit}' >&2
expect "loan $ID2 status" "$(loan_field "$ID2" .statusName)" "DEFAULTED"
collateral="$(loan_field "$ID2" .collateral.amount)"
expect_revert "liquidation by the borrower" LiquidatorNotLoanOwner 0xfaa7c3dc as_borrower liquidate "$ID2"
lender_coll_before="$(bal "$COLLATERAL" "$LENDER")"
as_lender liquidate "$ID2" >/dev/null
expect "collateral received by the lender" "$(( $(bal "$COLLATERAL" "$LENDER") - lender_coll_before ))" "$collateral"
expect "loan $ID2 status after liquidation" "$(loan_field "$ID2" .statusName)" "DEAD"

echo "lender credit: $(bal "$CREDIT" "$LENDER")  borrower collateral: $(bal "$COLLATERAL" "$BORROWER")" >&2
step "done: all checks passed"
