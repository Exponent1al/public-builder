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
command -v cygpath >/dev/null 2>&1 && WORK="$(cygpath -u "$WORK")"   # Windows runners give a D:\ path; msys tools want /d/...
rm -rf "$WORK"; mkdir -p "$WORK"
LOG="$WORK/build.log"
exec >"$LOG" 2>&1
set -uo pipefail

say() { printf '%s\n' "$*" >&3; SAID=1; }   # the ONLY path to the public log
# Any abort of this wrapper still yields one line (and never any content).
trap 'rc=$?; [ -n "${SAID:-}" ] || printf "FAIL exit=%s log=NOT-stored ship=wrapper-aborted\n" "$rc" >&3' EXIT
HERE="$(cd "$(dirname "$0")/.." && pwd)"
PUBKEY="$HERE/keys/log-recipient.pem"
START=$(date +%s)

PY=python3; command -v python3 >/dev/null 2>&1 || PY=python
input() { "$PY" -c 'import json,sys;print(json.load(open(sys.argv[1]))["inputs"][sys.argv[2]])' "$GITHUB_EVENT_PATH" "$1"; }
PROJECT="$(input project)"; REF="$(input ref)"; OS_IN="$(input os)"
RUN_KEY="${GITHUB_RUN_ID:-local}-${GITHUB_RUN_ATTEMPT:-1}"

echo "== public-builder: project=$PROJECT ref=$REF os=$OS_IN run=$RUN_KEY"
echo "== runner: $(uname -a)"

CODE=0
fail() { echo "!! $*"; CODE=${2:-1}; }

[[ "$PROJECT" =~ ^[A-Z0-9_]{1,32}$ ]] || fail "bad project alias" 2
[[ "$REF" =~ ^[0-9a-f]{40}$ ]] || fail "ref must be a full 40-char sha" 2
[ -n "${PB_SOURCES:-}" ] || fail "secret PB_${PROJECT}_SOURCES is empty or missing" 2

# --- ssh: one alias per private repo, pinned GitHub host key --------------------------------
SSHD="$WORK/ssh"; mkdir -p "$SSHD"; chmod 700 "$SSHD"
cat >"$SSHD/known_hosts" <<'EOF'
github.com ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl
EOF
: >"$SSHD/config"
export GIT_CONFIG_GLOBAL="$WORK/gitconfig"; : >"$GIT_CONFIG_GLOBAL"
MAIN_REPO=""; i=0
if [ "$CODE" = 0 ]; then
  while read -r repo key; do
    [ -n "$repo" ] || continue
    i=$((i+1))
    [[ "$repo" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || { fail "bad repo in sources line $i" 2; break; }
    printf '%s' "$key" | base64 -d >"$SSHD/key$i" 2>/dev/null || printf '%s' "$key" | base64 -D >"$SSHD/key$i"
    chmod 600 "$SSHD/key$i"
    cat >>"$SSHD/config" <<EOF
Host pb$i
  HostName github.com
  User git
  HostKeyAlias github.com
  IdentityFile $SSHD/key$i
  IdentitiesOnly yes
  UserKnownHostsFile $SSHD/known_hosts
  StrictHostKeyChecking yes
EOF
    for from in "https://github.com/$repo" "ssh://git@github.com/$repo" "git@github.com:$repo"; do
      git config --global --add "url.pb$i:$repo.insteadOf" "$from"
    done
    [ -n "$MAIN_REPO" ] || MAIN_REPO="$repo"
  done <<<"$PB_SOURCES"
  [ -n "$MAIN_REPO" ] || fail "no sources" 2
fi
export GIT_SSH_COMMAND="ssh -F $SSHD/config"
export CARGO_NET_GIT_FETCH_WITH_CLI=true
git config --global advice.detachedHead false

# --- checkout --------------------------------------------------------------------------------
SRC="$WORK/src"
if [ "$CODE" = 0 ]; then
  echo "== checkout $MAIN_REPO@$REF"
  { git init -q "$SRC" && git -C "$SRC" remote add origin "https://github.com/$MAIN_REPO" \
    && git -C "$SRC" fetch -q --depth 1 origin "$REF" && git -C "$SRC" checkout -q FETCH_HEAD; } \
    || fail "checkout failed" 3
fi

# --- recipe ----------------------------------------------------------------------------------
case "${RUNNER_OS:-$(uname -s)}" in
  macOS|Darwin) FAMILY=macos ;; Windows|MINGW*|MSYS*) FAMILY=windows ;; *) FAMILY=linux ;;
esac
export PB_OUT="$WORK/out" PB_WORK="$WORK/scratch"; mkdir -p "$PB_OUT" "$PB_WORK"
RECIPE=".public-builder/$FAMILY.sh"
if [ "$CODE" = 0 ]; then
  if [ ! -f "$SRC/$RECIPE" ]; then
    fail "no $RECIPE in the source" 4
  else
    echo "== recipe $RECIPE"
    # The recipe never sees the R2 keys or the deploy keys' secret.
    ( cd "$SRC" && env -u PB_SOURCES -u PB_R2_ACCESS_KEY_ID -u PB_R2_SECRET_ACCESS_KEY \
        -u PB_R2_ENDPOINT -u PB_R2_BUCKET -u PB_AWS_ROLE_ARN -u PB_S3_BUCKET -u PB_S3_REGION \
        -u ACTIONS_ID_TOKEN_REQUEST_URL -u ACTIONS_ID_TOKEN_REQUEST_TOKEN \
        perl -e 'alarm shift; exec @ARGV' 7800 bash "$RECIPE" ) </dev/null
    CODE=$?
    echo "== recipe exit $CODE"
  fi
fi
echo "== elapsed $(( $(date +%s) - START ))s"

# --- seal and ship ---------------------------------------------------------------------------
exec >/dev/null 2>&1          # the log is closed; nothing more is written to it

seal() {  # seal <plain file> <out .pbenc>: AES-256-CBC + HMAC-SHA256, keys RSA-OAEP to the owner
  SHIP_ERR=seal
  local in="$1" out="$2" d; d="$(mktemp -d "$WORK/seal.XXXX")"
  local k iv m
  k=$(openssl rand -hex 32); iv=$(openssl rand -hex 16); m=$(openssl rand -hex 32)
  openssl enc -aes-256-cbc -K "$k" -iv "$iv" -in "$in" -out "$d/data.ct" || return 1
  openssl dgst -sha256 -hmac "$m" "$d/data.ct" | awk '{print $NF}' >"$d/mac.txt" || return 1
  printf '%s %s %s' "$k" "$iv" "$m" | openssl pkeyutl -encrypt -pubin -inkey "$PUBKEY" \
    -pkeyopt rsa_padding_mode:oaep -out "$d/key.bin" || return 1
  printf 'pbenc1\n' >"$d/format.txt"
  ( cd "$d" && tar cf "$out" format.txt key.bin data.ct mac.txt ) || return 1
  rm -rf "$d"
}

aws_oidc() {  # GitHub OIDC -> short-lived role credentials (S3 store; no stored key)
  local jwt creds
  SHIP_ERR=oidc
  jwt=$(curl -sf -H "Authorization: bearer $ACTIONS_ID_TOKEN_REQUEST_TOKEN" \
    "$ACTIONS_ID_TOKEN_REQUEST_URL&audience=sts.amazonaws.com" \
    | "$PY" -c 'import json,sys;print(json.load(sys.stdin)["value"])') || return 1
  SHIP_ERR=assume
  creds=$(env -u AWS_ACCESS_KEY_ID -u AWS_SECRET_ACCESS_KEY aws sts assume-role-with-web-identity \
    --region "$PB_S3_REGION" --role-arn "$PB_AWS_ROLE_ARN" --role-session-name "pb-$RUN_KEY" \
    --web-identity-token "$jwt" --query 'Credentials.[AccessKeyId,SecretAccessKey,SessionToken]' \
    --output text 2>"$WORK/sts.err") || {
      # Only the AWS error code (e.g. AccessDenied) is kept for the public line; no message text.
      SHIP_ERR="assume:$(grep -o 'error occurred ([A-Za-z]*)' "$WORK/sts.err" | head -1 | tr -dc 'A-Za-z' | sed 's/^erroroccurred//')"
      return 1; }
  read -r S3_AK S3_SK S3_ST <<<"$creds"
}

put() {  # put <file> <key>
  if [ -n "${PB_AWS_ROLE_ARN:-}" ]; then
    [ -n "${S3_AK:-}" ] || aws_oidc || return 1
    SHIP_ERR=put
    AWS_ACCESS_KEY_ID="$S3_AK" AWS_SECRET_ACCESS_KEY="$S3_SK" AWS_SESSION_TOKEN="$S3_ST" \
      aws s3 cp --only-show-errors --region "$PB_S3_REGION" "$1" "s3://$PB_S3_BUCKET/$2"
  else
    SHIP_ERR=put
    AWS_ACCESS_KEY_ID="${PB_R2_ACCESS_KEY_ID:-}" AWS_SECRET_ACCESS_KEY="${PB_R2_SECRET_ACCESS_KEY:-}" \
    AWS_DEFAULT_REGION=auto AWS_REQUEST_CHECKSUM_CALCULATION=when_required \
    AWS_RESPONSE_CHECKSUM_VALIDATION=when_required \
      aws s3 cp --only-show-errors "$1" "s3://${PB_R2_BUCKET:-none}/$2" --endpoint-url "${PB_R2_ENDPOINT:-https://invalid}"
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
if [ "$SHIPPED" = ok ]; then STORE=stored
else STORE="NOT-stored ship=$SHIP_ERR openssl=$(openssl version 2>/dev/null | cut -d' ' -f1)"; fi
say "$RESULT exit=$CODE log=$STORE"
exit "$CODE"
