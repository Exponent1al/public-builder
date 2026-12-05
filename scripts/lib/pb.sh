#!/usr/bin/env bash
# Helpers a recipe opts into with:  . "$PB_LIB/pb.sh"
# Everything printed here goes to the recipe's output, which is sealed to the owner's key; still, nothing here prints
# a secret value or key material.
#
#   pb_cache_restore <name> <key> <dir>   unpack the cache <name>-<key> into <dir>; returns 1 on a miss or when the cache is unavailable
#   pb_cache_save    <name> <key> <dir>   pack <dir> as the cache <name>-<key>; never fails the build (always returns 0)
#   pb_apple_signing                      macOS, secrets run: keychain + p12 + provisioning profiles; exports PB_KEYCHAIN, PB_KEYCHAIN_PASSWORD
#
# Cache objects live at s3://$SCCACHE_BUCKET/${SCCACHE_S3_KEY_PREFIX}<name>-<key>.tar.<zst|gz>, written with the
# cache-scoped credentials run.sh hands over (PB_CACHE=s3). Keys that change when the inputs change (a lockfile's
# hash) make a stale cache a plain miss.

_pb_say() { printf '== pb: %s\n' "$*"; }

_pb_cache_ready() {  # _pb_cache_ready <fn> <name> <key> -> 0 when the cache can be used
  local fn="$1"
  if [ "${PB_CACHE:-}" != s3 ] || [ -z "${SCCACHE_BUCKET:-}" ]; then
    _pb_say "$fn: cache unavailable (this run has no cache credentials)"; return 1
  fi
  command -v aws >/dev/null 2>&1 || { _pb_say "$fn: cache unavailable (no aws CLI on this runner)"; return 1; }
  [[ "$2" =~ ^[A-Za-z0-9._-]{1,64}$ ]] || { _pb_say "$fn: bad cache name (use A-Z a-z 0-9 . _ -, up to 64)"; return 1; }
  [[ "$3" =~ ^[A-Za-z0-9._-]{1,128}$ ]] || { _pb_say "$fn: bad cache key (use A-Z a-z 0-9 . _ -, up to 128)"; return 1; }
  return 0
}

pb_cache_restore() {
  local name="${1:-}" key="${2:-}" dir="${3:-}"
  [ -n "$dir" ] || { _pb_say "pb_cache_restore: usage: <name> <key> <dir>"; return 1; }
  _pb_cache_ready pb_cache_restore "$name" "$key" || return 1
  local base="s3://$SCCACHE_BUCKET/${SCCACHE_S3_KEY_PREFIX:-}$name-$key" ext
  mkdir -p "$dir" || return 1
  for ext in zst gz; do
    [ "$ext" = zst ] && ! command -v zstd >/dev/null 2>&1 && continue
    if ( set -o pipefail
         if [ "$ext" = zst ]; then
           aws s3 cp --only-show-errors "$base.tar.zst" - 2>/dev/null | zstd -d -q | tar -xf - -C "$dir"
         else
           aws s3 cp --only-show-errors "$base.tar.gz" - 2>/dev/null | tar -xzf - -C "$dir"
         fi ) 2>/dev/null; then
      _pb_say "cache $name-$key: restored ($ext)"; return 0
    fi
  done
  _pb_say "cache $name-$key: miss"
  return 1
}

pb_cache_save() {
  local name="${1:-}" key="${2:-}" dir="${3:-}"
  [ -n "$dir" ] || { _pb_say "pb_cache_save: usage: <name> <key> <dir>"; return 0; }
  _pb_cache_ready pb_cache_save "$name" "$key" || return 0
  [ -d "$dir" ] || { _pb_say "pb_cache_save: $dir is not a folder; nothing saved"; return 0; }
  # The cache is plaintext in S3: never the secrets, the keychain or profile folders, or a folder holding them or the work folder (a subfolder of the work folder is fine).
  local d p r
  d="$(cd "$dir" && pwd -P)" || return 0
  for p in "${PB_SECRETS:-}" "${PB_WORK:-}" "$HOME/Library/Keychains" "$HOME/Library/MobileDevice"; do
    [ -n "$p" ] && [ -e "$p" ] || continue
    r="$(cd "$p" 2>/dev/null && pwd -P)" || continue
    [ "$p" = "${PB_WORK:-}" ] || case "$d/" in "$r"/*) _pb_say "pb_cache_save: $dir is inside the secrets or a keychain folder; nothing saved"; return 0 ;; esac
    case "$r/" in "$d"/*) _pb_say "pb_cache_save: $dir holds a secrets or work folder; nothing saved"; return 0 ;; esac
  done
  local base="s3://$SCCACHE_BUCKET/${SCCACHE_S3_KEY_PREFIX:-}$name-$key" ext=gz
  command -v zstd >/dev/null 2>&1 && ext=zst
  if ( set -o pipefail
       if [ "$ext" = zst ]; then
         COPYFILE_DISABLE=1 tar -cf - -C "$dir" . | zstd -q -T0 -3 | aws s3 cp --only-show-errors - "$base.tar.zst"
       else
         COPYFILE_DISABLE=1 tar -czf - -C "$dir" . | aws s3 cp --only-show-errors - "$base.tar.gz"
       fi ); then
    _pb_say "cache $name-$key: saved ($ext)"
  else
    _pb_say "cache $name-$key: not saved (upload failed); the build goes on"
  fi
  return 0
}

# pb_apple_signing: needs a secrets run (PB_SECRETS) on macOS. Exits the function with 1 and names the cause.
pb_apple_signing() {
  [ "$(uname -s)" = Darwin ] || { _pb_say "pb_apple_signing: macOS only"; return 1; }
  [ -n "${PB_SECRETS:-}" ] && [ -d "$PB_SECRETS" ] || { _pb_say "pb_apple_signing: not a secrets run (PB_SECRETS is not set)"; return 1; }
  [ -n "${PB_WORK:-}" ] || { _pb_say "pb_apple_signing: PB_WORK is not set"; return 1; }

  local p12 p12s=() f pw kc kcpw line old=() prof uuid plist name team appid dir
  while IFS= read -r f; do p12s+=("$f"); done < <(find "$PB_SECRETS" -type f -name '*.p12' | sort)
  [ "${#p12s[@]}" -eq 1 ] || { _pb_say "pb_apple_signing: expected exactly one .p12 in the secrets, found ${#p12s[@]}"; return 1; }
  p12="${p12s[0]}"
  if [ -n "${P12_PASSWORD:-}" ]; then pw="$P12_PASSWORD"
  elif [ -f "${p12%.p12}.pw" ]; then pw="$(tr -d '\r\n' <"${p12%.p12}.pw")"
  else _pb_say "pb_apple_signing: no password for ${p12##*/} (set P12_PASSWORD in the env file, or add ${p12##*/}.pw beside it, minus .p12)"; return 1; fi

  kc="$PB_WORK/pb-signing.keychain-db"
  kcpw="$(openssl rand -hex 24)"
  : >>"$PB_WORK/.pb-cleanup"
  printf 'keychain %s\n' "$kc" >>"$PB_WORK/.pb-cleanup"
  security create-keychain -p "$kcpw" "$kc" || { _pb_say "pb_apple_signing: could not create the keychain"; return 1; }
  security set-keychain-settings -lut 21600 "$kc"
  security unlock-keychain -p "$kcpw" "$kc" || return 1
  security import "$p12" -P "$pw" -f pkcs12 -k "$kc" -T /usr/bin/codesign -T /usr/bin/security -T /usr/bin/productbuild -T /usr/bin/productsign >/dev/null 2>&1 \
    || { _pb_say "pb_apple_signing: could not import ${p12##*/} (wrong password, or not a PKCS#12 file)"; return 1; }
  security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$kcpw" "$kc" >/dev/null 2>&1 \
    || { _pb_say "pb_apple_signing: set-key-partition-list failed"; return 1; }
  # Search list: ours first, the existing user list (the login keychain) kept.
  while IFS= read -r line; do line="${line#"${line%%[![:space:]]*}"}"; line="${line%\"}"; line="${line#\"}"; [ -n "$line" ] && old+=("$line"); done \
    < <(security list-keychains -d user)
  security list-keychains -d user -s "$kc" ${old[@]+"${old[@]}"} || return 1

  _pb_say "signing identities in the new keychain:"
  security find-identity -p codesigning "$kc" | sed -n 's/^ *[0-9]*) [0-9A-F]* \("[^"]*"\).*/   \1/p'

  dir="$HOME/Library/MobileDevice/Provisioning Profiles"
  mkdir -p "$dir"
  while IFS= read -r prof; do
    plist="$PB_WORK/.pb-profile.plist"
    security cms -D -i "$prof" >"$plist" 2>/dev/null \
      && uuid="$(/usr/libexec/PlistBuddy -c 'Print :UUID' "$plist" 2>/dev/null)" && [ -n "$uuid" ] \
      || { rm -f "$plist"; _pb_say "pb_apple_signing: ${prof##*/} is not a valid provisioning profile"; return 1; }
    name="$(/usr/libexec/PlistBuddy -c 'Print :Name' "$plist" 2>/dev/null)"
    team="$(/usr/libexec/PlistBuddy -c 'Print :TeamIdentifier:0' "$plist" 2>/dev/null)"
    appid="$(/usr/libexec/PlistBuddy -c 'Print :Entitlements:application-identifier' "$plist" 2>/dev/null)"
    rm -f "$plist"
    [[ "$uuid" =~ ^[A-Za-z0-9-]{8,64}$ ]] || { _pb_say "pb_apple_signing: ${prof##*/} has an odd UUID"; return 1; }
    cp "$prof" "$dir/$uuid.mobileprovision" || return 1
    printf 'profile %s\n' "$dir/$uuid.mobileprovision" >>"$PB_WORK/.pb-cleanup"
    _pb_say "profile: name=$name team=$team bundle=${appid#"$team".}"
  done < <(find "$PB_SECRETS" -type f -name '*.mobileprovision' | sort)

  export PB_KEYCHAIN="$kc" PB_KEYCHAIN_PASSWORD="$kcpw"
  return 0
}
