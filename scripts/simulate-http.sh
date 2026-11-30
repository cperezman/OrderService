#!/usr/bin/env bash
# Sends a signed Orders event to the deployed endpoint over HTTP, as Orders would.
#
# Usage:
#   ORDERS_SECRET='<shared secret>' scripts/simulate-http.sh scripts/payloads/1-evt_001-inProgress.json [org-alias]
#
# All five sample events, in the spec's order:
#   for f in scripts/payloads/*.json; do scripts/simulate-http.sh "$f" [org-alias]; done
#
# The signature is computed with openssl over the file's exact bytes, outside Salesforce,
# the way Orders computes it. The request is sent with `sf api request rest`, which logs in
# with your CLI session (the CLI no longer prints access tokens, so plain curl can't be used).
set -euo pipefail

PAYLOAD="${1:?Usage: ORDERS_SECRET=... $0 <payload.json> [org-alias]}"
ORG="${2:-}"
: "${ORDERS_SECRET:?Set ORDERS_SECRET to the shared secret}"

SIGNATURE="$(openssl dgst -sha256 -hmac "$ORDERS_SECRET" -hex < "$PAYLOAD" | awk '{print $NF}')"

sf api request rest "/services/apexrest/orders/events" ${ORG:+--target-org "$ORG"} \
  --method POST \
  --header "Content-Type:application/json" \
  --header "Orders-Signature:$SIGNATURE" \
  --body @"$PAYLOAD" \
  --include 2>/dev/null | grep -vE "^[A-Za-z-]+: " | tr -s '\n'
