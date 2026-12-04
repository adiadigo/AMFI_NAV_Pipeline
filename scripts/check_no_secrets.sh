#!/usr/bin/env bash
# Fails if any tracked or about-to-be-committed file holds a real account value.
# Run before every push:   bash scripts/check_no_secrets.sh
# CI runs the same script (.github/workflows/secret-scan.yml).
#
# Placeholders like <BUCKET> and <AWS_ACCOUNT_ID> pass. Object names
# (AMFI_NAV, RAW.NAVALL_LINES, AMFI_WH) are not secrets and also pass.
set -u
PATTERNS='arn:aws:iam::[0-9]{12}|s3://[a-z0-9][a-z0-9.-]{2,}/|AKIA[0-9A-Z]{16}|-----BEGIN [A-Z ]*PRIVATE KEY-----|[A-Za-z0-9-]+\.snowflakecomputing\.com|github_pat_[A-Za-z0-9_]{20,}'

if grep -rnIE "$PATTERNS" --exclude-dir=.git --exclude=check_no_secrets.sh . ; then
  echo
  echo "STOP: real account values found above. Replace them with placeholders."
  echo "If one was a credential (key, token), rotate it even if you never pushed."
  exit 1
fi
echo "OK: no real account values found."
