#!/usr/bin/env bash
# Stores the Orders signing secret in the org (Orders Settings custom setting, org default).
# The secret is typed at a hidden prompt: it is never written to a file, the repo or shell history.
#
# Usage: scripts/set-signing-secret.sh [org-alias]
set -euo pipefail

ORG="${1:-}"
read -r -s -p "Orders signing secret: " SECRET
echo
[ -n "$SECRET" ] || { echo "Secret is empty, nothing changed." >&2; exit 1; }
case "$SECRET" in *"'"*|*"\\"*) echo "Secret contains a quote or backslash; set it in Setup instead (see README)." >&2; exit 1 ;; esac

sf apex run ${ORG:+--target-org "$ORG"} <<APEX | grep -E "Compiled|Executed|Error" || true
Orders_Settings__c s = Orders_Settings__c.getOrgDefaults();
s.Signing_Secret__c = '$SECRET';
upsert s;
APEX
echo "Signing secret saved."
