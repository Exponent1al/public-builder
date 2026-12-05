#!/usr/bin/env bash
# The whole build, with every byte of output sent to a file that is encrypted and stored in
# private R2. The only thing written to the public log is the final PASS/FAIL line.
#
# Inputs:  $GITHUB_EVENT_PATH (project, ref, os), PB_SOURCES, and a store: S3 via OIDC
#          (PB_AWS_ROLE_ARN, PB_S3_*; preferred, no stored key) or R2 (PB_R2_*).
# Sources: PB_SOURCES holds one line per private repo the build needs, the FIRST being the one
#          to build:  <owner>/<repo> <base64 of a read-only deploy key (OpenSSH private key)>
#          Each repo gets its own ssh alias and a git insteadOf, so `https://github.com/<o>/<r>`
#          URLs (Cargo, npm, submodules) resolve through its deploy key.
# Recipe:  the private repo's  .public-builder/<macos|linux|windows>.sh , run from the checkout
#          root with $PB_OUT (put shippable outputs there) and $PB_WORK (scratch). Its exit code
#          is the result.

# --- Nothing below this line reaches stdout/stderr of the job. ---------------------------
exec 3>&1 4>&2
WORK="${RUNNER_TEMP:-/tmp}/pb"
rm -rf "$WORK"; mkdir -p "$WORK"
LOG="$WORK/build.log"
exec >"$LOG" 2>&1
set -uo pipefail

say() { printf '%s\n' "$*" >&3; }   # the ONLY path to the public log
HERE="$(cd "$(dirname "$0")/.." && pwd)"
PUBKEY="$HERE/keys/log-recipient.pem"
START=$(date +%s)

PY=python3; command -v python3 >/dev/null 2>&1 || PY=python
inaws_oidc() {  # GitHub OIDC -> role credentials (S3 path; no stored secret)
  local jwt creds
  SHIP_ERR=oidc
  jwt=$(curl -sf -H "Authorization: bearer $ACTIONS_ID_TOKEN_REQUEST_TOKEN"     "$ACTIONS_ID_TOKEN_REQUEST_URL&audience=sts.amazonaws.com" | "$PY" -c 'import json,sys;print(json.load(sys.stdin)["value"])') || return 1
  SHIP_ERR=assume
  creds=$(AWS_ACCESS_KEY_ID= AWS_SECRET_ACCESS_KEY= aws sts assume-role-with-web-identity --region "$PB_S3_REGION"     --role-arn "$PB_AWS_ROLE_ARN" --role-session-name "pb-$RUN_KEY" --web-identity-token "$jwt"     --query 'Credentials.[AccessKeyId,SecretAccessKey,SessionToken]' --output text) || return 1
  read -r S3_AK S3_SK S3_ST <<<"$creds"
}

put() {  # put <file> <key>
  if [ -n "${PB_AWS_ROLE_ARN:-}" ]; then
    [ -n "${S3_AK:-}" ] || aws_oidc || return 1
    SHIP_ERR=put
    AWS_ACCESS_KEY_ID="$S3_AK" AWS_SECRET_ACCESS_KEY="$S3_SK" AWS_SESSION_TOKEN="$S3_ST"       aws s3 cp --only-show-errors --region "$PB_S3_REGION" "$1" "s3://$PB_S3_BUCKET/$2"
  else
    AWS_ACCESS_KEY_ID="$PB_R2_ACCESS_KEY_ID" AWS_SECRET_ACCESS_KEY="$PB_R2_SECRET_ACCESS_KEY"     AWS_DEFAULT_REGION=auto AWS_REQUEST_CHECKSUM_CALCULATION=when_required     AWS_RESPONSE_CHECKSUM_VALIDATION=when_required       aws s3 cp --only-show-errors "$1" "s3://$PB_R2_BUCKET/$2" --endpoint-url "$PB_R2_ENDPOINT"
  fi
}

SHIPPED=ok; SHIP_ERR=""
PREFIX="$PROJECT/$RUN_KEY"
[[ "$PROJECT" =~ ^[A-Z0-9_]{1,32}$ ]] || PREFIX="_invalid/$RUN_KEY"
seal "$LOG" "$WORK/log.pbenc" && put "$WORK/log.pbenc" "$PREFIX/log.pbenc" || SHIPPED=no
if [ -n "$(ls -A "$PB_OUT" 2>/dev/null)" ]; then
  tar czf "$WORK/outputs.tgz" -C "$PB_OUT" . && seal "$WORK/outputs.tgz" "$WORK/outputs.pbenc" \
    && put "$WORK/outputs.pbenc" "$PREFIX/outputs.pbenc" || SHIPPED=no
fi
rm -rf "$WORK"

if [ "$CODE" = 0 ] && [ "$SHIPPED" = ok ]; then RESULT=PASS; else RESULT=FAIL; fi
[ "$SHIPPED" = ok ] || [ "$CODE" != 0 ] || CODE=70
say "$RESULT exit=$CODE log=$([ "$SHIPPED" = ok ] && echo stored || echo "NOT-stored ship=$SHIP_ERR openssl=$(openssl version 2>/dev/null | cut -d' ' -f1)")"
exit "$CODE"
