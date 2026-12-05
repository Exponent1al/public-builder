#!/usr/bin/env bash
# One build of a private commit. Every byte of output goes to a file that is sealed to the owner's key and stored in
# private S3; the public log gets one line: PASS|FAIL exit=N log=stored|NOT-stored [ship=<stage>] t=<seconds>.
#
# Inputs:  $GITHUB_EVENT_PATH (project, ref, os, release, mode); PB_SOURCES; PB_AWS_ROLE_ARN, PB_S3_BUCKET, PB_S3_REGION.
# Sources: PB_SOURCES holds one line per private repo the build needs, the FIRST being the one to build:
#            <owner>/<repo> <base64 of a read-only deploy key (OpenSSH private key)>
#          Each repo gets its own ssh alias and git insteadOf, so https://github.com/<o>/<r> URLs (Cargo, npm,
#          submodules) resolve through its deploy key.
# Recipe:  the private repo's .public-builder/<macos|linux|windows>.sh, run from the checkout root with $PB_OUT
#          (shippable outputs) and $PB_WORK (scratch), and PB_RELEASE=1 when the dispatch asked for a release build
#          (the recipe then builds what ships, at its shipping profile), and PB_MODE=<mode> when the dispatch named
#          a mode (a project's own extra job, such as a long test; empty for the default build). Its exit code is the
#          result.
# Store:   GitHub OIDC -> a role that can only s3:PutObject into the bucket; no stored key.
# Seal:    pbenc1 = tar of format.txt, key.bin (RSA-OAEP of "<aes hex> <iv hex> <mac hex>"), data.ct (AES-256-CBC),
#          mac.txt (HMAC-SHA256 hex). Opened by MicroHydra's microci (ci_log).

# --- Nothing below this line reaches the job's stdout/stderr except say(). ---------------------------------------
exec 3>&1
WORK="${RUNNER_TEMP:-/tmp}/pb"
command -v cygpath >/dev/null 2>&1 && WORK="$(cygpath -u "$WORK")"   # Windows runners give D:\...; msys wants /d/...
rm -rf "$WORK"; mkdir -p "$WORK/ship"
LOG="$WORK/build.log"
exec >"$LOG" 2>&1
set -uo pipefail

# The ONLY path to the public log; also an annotation (no content either), which outlives the scrubbed log.
say() { printf '%s\n::notice title=result::%s\n' "$*" "$*" >&3; SAID=1; }
trap 'rc=$?; [ -n "${SAID:-}" ] || say "FAIL exit=$rc log=NOT-stored ship=wrapper-aborted"' EXIT

now() { perl -MTime::HiRes=time -e 'printf "%.2f", time'; }
T0=$(now); TL=$T0
mark() { local t; t=$(now); echo "== t $1 $(perl -e "printf '%.2f', $t-$TL")"; TL=$t; }   # phase timing, private log

HERE="$(cd "$(dirname "$0")/.." && pwd)"
PUBKEY="$HERE/keys/log-recipient.pem"
PY=python3; command -v python3 >/dev/null 2>&1 || PY=python
py() { "$PY" "$@" | tr -d '\r'; }   # Windows' python ends lines with \r\n, which would ride into captured values
# release arrives as true/false (a boolean input; a string from an older dispatcher) or not at all (before it existed).
# mode arrives as a string, empty or absent for the default build. It is printed as "." when empty (so read keeps the
# fields apart) and as "!" when it is anything but 1-32 of a-z, 0-9 and "-" (a newline would otherwise end read's line
# early and pass the check below on its first line).
read -r PROJECT REF OS_IN RELEASE MODE < <(py -c 'import json,re,sys;i=json.load(open(sys.argv[1]))["inputs"];m=str(i.get("mode") or "").strip();print(i["project"],i["ref"],i["os"],"yes" if str(i.get("release","")).lower()=="true" else "no",m if re.fullmatch(r"[a-z0-9-]{1,32}",m) else ("." if not m else "!"))' "$GITHUB_EVENT_PATH")
[ "$MODE" = . ] && MODE=""
RUN_KEY="${GITHUB_RUN_ID:-local}-${GITHUB_RUN_ATTEMPT:-1}"
echo "== public-builder: project=$PROJECT ref=$REF os=$OS_IN release=$RELEASE mode=${MODE:--} run=$RUN_KEY"
echo "== runner: $(uname -a)"

CODE=0
fail() { echo "!! $1"; CODE=${2:-1}; }
[[ "$PROJECT" =~ ^[A-Z0-9_]{1,32}$ ]] || fail "bad project alias" 2
[[ "$REF" =~ ^[0-9a-f]{40}$ ]] || fail "ref must be a full 40-char sha" 2
[[ "$MODE" =~ ^[a-z0-9-]{0,32}$ ]] || fail "bad mode" 2
[ -n "${PB_SOURCES:-}" ] || fail "secret PB_${PROJECT}_SOURCES is empty or missing" 2
mark setup

# --- ssh: one alias per private repo, pinned GitHub host key ----------------------------------------------------
SSHD="$WORK/ssh"; mkdir -p "$SSHD"; chmod 700 "$SSHD"
echo 'github.com ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl' >"$SSHD/known_hosts"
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
    printf 'Host pb%s\n  HostName github.com\n  User git\n  HostKeyAlias github.com\n  IdentityFile %s\n  IdentitiesOnly yes\n  UserKnownHostsFile %s\n  StrictHostKeyChecking yes\n' \
      "$i" "$SSHD/key$i" "$SSHD/known_hosts" >>"$SSHD/config"
    for from in "https://github.com/$repo" "ssh://git@github.com/$repo" "git@github.com:$repo"; do
      git config --global --add "url.pb$i:$repo.insteadOf" "$from"
    done
    [ -n "$MAIN_REPO" ] || MAIN_REPO="$repo"
  done <<<"$PB_SOURCES"
  [ -n "$MAIN_REPO" ] || fail "no sources" 2
fi
export GIT_SSH_COMMAND="ssh -F $SSHD/config" CARGO_NET_GIT_FETCH_WITH_CLI=true
git config --global advice.detachedHead false

# --- checkout ---------------------------------------------------------------------------------------------------
SRC="$WORK/src"
if [ "$CODE" = 0 ]; then
  echo "== checkout $MAIN_REPO@$REF"
  { git init -q "$SRC" && git -C "$SRC" remote add origin "https://github.com/$MAIN_REPO" \
    && git -C "$SRC" fetch -q --depth 1 origin "$REF" && git -C "$SRC" checkout -q FETCH_HEAD; } || fail "checkout failed" 3
fi
mark checkout

# --- recipe -----------------------------------------------------------------------------------------------------
case "${RUNNER_OS:-$(uname -s)}" in
  macOS|Darwin) FAMILY=macos ;; Windows|MINGW*|MSYS*) FAMILY=windows ;; *) FAMILY=linux ;;
esac
export PB_OUT="$WORK/out" PB_WORK="$WORK/scratch"; mkdir -p "$PB_OUT" "$PB_WORK"
RECIPE=".public-builder/$FAMILY.sh"
RELEASE_ENV=(); [ "$RELEASE" = yes ] && RELEASE_ENV=(PB_RELEASE=1)
[ -n "$MODE" ] && RELEASE_ENV+=(PB_MODE="$MODE")

# sts <session> <seconds> [session policy JSON]: OIDC -> AssumeRoleWithWebIdentity (unsigned, so curl, no aws CLI
# start). Sets AK SK ST, or STS_ERR to the stage that failed.
sts() {
  local jwt xml; STS_ERR=oidc
  jwt=$(curl -sf -H "Authorization: bearer $ACTIONS_ID_TOKEN_REQUEST_TOKEN" \
    "$ACTIONS_ID_TOKEN_REQUEST_URL&audience=sts.amazonaws.com" \
    | py -c 'import json,sys;print(json.load(sys.stdin)["value"])') || return 1
  STS_ERR=assume
  xml=$(curl -s --data-urlencode "Action=AssumeRoleWithWebIdentity" --data-urlencode "Version=2011-06-15" \
    --data-urlencode "RoleArn=$PB_AWS_ROLE_ARN" --data-urlencode "RoleSessionName=$1" \
    --data-urlencode "WebIdentityToken=$jwt" --data-urlencode "DurationSeconds=$2" \
    ${3:+--data-urlencode "Policy=$3"} "https://sts.$PB_S3_REGION.amazonaws.com/") || return 1
  read -r AK SK ST < <(printf '%s' "$xml" | py -c '
import re,sys
x=sys.stdin.read(); g=lambda t:(re.search("<%s>([^<]*)</%s>"%(t,t),x) or [None,""])[1]
c=g("Code"); print("ERR",c or "unknown","-") if c or not g("AccessKeyId") else print(g("AccessKeyId"),g("SecretAccessKey"),g("SessionToken"))')
  [ "$AK" != ERR ] || { STS_ERR="assume:$SK"; return 1; }
}

# Compile cache for the recipe: credentials that can read and write cache/<PROJECT>/<runner>/ and nothing else
# (a session policy narrows the role), handed over as sccache's S3 settings. Optional: a recipe that sets
# RUSTC_WRAPPER=sccache uses it; without it nothing changes. A failure here only means a cold build.
CACHE_ENV=()
if [ "$CODE" = 0 ] && [ -n "${PB_AWS_ROLE_ARN:-}" ]; then
  CP="cache/$PROJECT/$OS_IN"
  # ListBucket only makes a missing cache entry a 404 rather than a 403 (sccache needs that); it shows key names, never content.
  POL='{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Action":["s3:GetObject","s3:PutObject"],"Resource":"arn:aws:s3:::'"$PB_S3_BUCKET/$CP"'/*"},{"Effect":"Allow","Action":"s3:ListBucket","Resource":"arn:aws:s3:::'"$PB_S3_BUCKET"'"}]}'
  if sts "pbc-$RUN_KEY" 14400 "$POL"; then
    CACHE_ENV=(AWS_ACCESS_KEY_ID="$AK" AWS_SECRET_ACCESS_KEY="$SK" AWS_SESSION_TOKEN="$ST" AWS_REGION="$PB_S3_REGION"
      SCCACHE_BUCKET="$PB_S3_BUCKET" SCCACHE_REGION="$PB_S3_REGION" SCCACHE_S3_KEY_PREFIX="$CP/" PB_CACHE=s3)
    echo "== cache s3 $CP"
  else
    echo "== cache unavailable ($STS_ERR)"
  fi
fi
mark cache-creds

if [ "$CODE" = 0 ]; then
  if [ ! -f "$SRC/$RECIPE" ]; then
    fail "no $RECIPE in the source" 4
  elif [ -n "$MODE" ] && ! grep -q 'PB_MODE' "$SRC/$RECIPE"; then
    # A recipe that never reads PB_MODE would run its default build and pass, reading as if the mode had run.
    fail "$RECIPE has no modes (it never reads PB_MODE)" 4
  else
    echo "== recipe $RECIPE${RELEASE_ENV[@]+ (${RELEASE_ENV[*]})}"
    # The recipe never sees the deploy keys' secret, the store's names or the OIDC request token; it gets only the
    # cache-scoped credentials above.
    ( cd "$SRC" && env -u PB_SOURCES -u PB_AWS_ROLE_ARN -u PB_S3_BUCKET -u PB_S3_REGION \
        -u ACTIONS_ID_TOKEN_REQUEST_URL -u ACTIONS_ID_TOKEN_REQUEST_TOKEN -u PB_RELEASE -u PB_MODE \
        ${CACHE_ENV[@]+"${CACHE_ENV[@]}"} ${RELEASE_ENV[@]+"${RELEASE_ENV[@]}"} \
        perl -e 'alarm shift; exec @ARGV' 7800 bash "$RECIPE" ) </dev/null
    CODE=$?
    echo "== recipe exit $CODE"
  fi
fi
mark recipe

# --- seal and ship ----------------------------------------------------------------------------------------------
SHIP_ERR=""
seal() {  # seal <plain file> <out .pbenc>
  SHIP_ERR=seal
  local d k iv m; d="$(mktemp -d "$WORK/seal.XXXX")"
  k=$(openssl rand -hex 32); iv=$(openssl rand -hex 16); m=$(openssl rand -hex 32)
  openssl enc -aes-256-cbc -K "$k" -iv "$iv" -in "$1" -out "$d/data.ct" || return 1
  openssl dgst -sha256 -hmac "$m" "$d/data.ct" | awk '{print $NF}' >"$d/mac.txt" || return 1
  printf '%s %s %s' "$k" "$iv" "$m" | openssl pkeyutl -encrypt -pubin -inkey "$PUBKEY" \
    -pkeyopt rsa_padding_mode:oaep -out "$d/key.bin" || return 1
  printf 'pbenc1\n' >"$d/format.txt"
  ( cd "$d" && tar cf "$2" format.txt key.bin data.ct mac.txt ) || return 1
  rm -rf "$d"
}

ship() {  # one recursive upload of the sealed files
  sts "pb-$RUN_KEY" 900 || { SHIP_ERR=$STS_ERR; return 1; }
  SHIP_ERR=put
  AWS_ACCESS_KEY_ID="$AK" AWS_SECRET_ACCESS_KEY="$SK" AWS_SESSION_TOKEN="$ST" \
    aws s3 cp --recursive --only-show-errors --region "$PB_S3_REGION" "$WORK/ship" "s3://$PB_S3_BUCKET/$PREFIX/"
}

PREFIX="$PROJECT/$RUN_KEY"
[[ "$PROJECT" =~ ^[A-Z0-9_]{1,32}$ ]] || PREFIX="_invalid/$RUN_KEY"
if [ -n "$(ls -A "$PB_OUT" 2>/dev/null)" ]; then
  # COPYFILE_DISABLE: macOS tar would add an AppleDouble ._<name> beside every file that has extended attributes.
  COPYFILE_DISABLE=1 tar czf "$WORK/outputs.tgz" -C "$PB_OUT" . && seal "$WORK/outputs.tgz" "$WORK/ship/outputs.pbenc" || echo "!! outputs not sealed"
fi
mark seal-outputs
echo "== t total $(perl -e "printf '%.2f', $(now)-$T0")"
exec >/dev/null 2>&1          # the log is closed; nothing more is written to it
SHIPPED=no
seal "$LOG" "$WORK/ship/log.pbenc" && ship && SHIPPED=ok
T=$(perl -e "printf '%.0f', $(now)-$T0")
rm -rf "$WORK"

if [ "$CODE" = 0 ] && [ "$SHIPPED" = ok ]; then RESULT=PASS; else RESULT=FAIL; fi
[ "$SHIPPED" = ok ] || [ "$CODE" != 0 ] || CODE=70
if [ "$SHIPPED" = ok ]; then STORE=stored; else STORE="NOT-stored ship=$SHIP_ERR"; fi
say "$RESULT exit=$CODE log=$STORE t=${T}s"
exit "$CODE"
