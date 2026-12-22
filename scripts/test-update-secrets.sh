#!/usr/bin/env bash
# Plays an update: two builds of the app that differ like two releases, signed with the same (throwaway)
# certificate. The first one stores a sign-in, the second one must read it without a password window.
#
# usage: scripts/test-update-secrets.sh "path/to/Scribe Sync.app"     (CI only: it changes the keychain list)
set -euo pipefail
[ "${CI:-}" = true ] || { echo "only for CI"; exit 1; }
APP="$1"; W="$(mktemp -d)"; KC="$W/update.keychain-db"
BEFORE=(); while IFS= read -r k; do BEFORE+=("$(echo "$k" | sed -E 's/^ *"(.*)"$/\1/')"); done < <(security list-keychains -d user)
cleanup() { security list-keychains -d user -s "${BEFORE[@]}"; security delete-keychain "$KC" 2>/dev/null || true; rm -rf "$W"; }
trap cleanup EXIT

NAME="Scribe Sync Update Test"
openssl req -x509 -newkey rsa:2048 -keyout "$W/k.pem" -out "$W/c.pem" -days 2 -nodes -subj "/CN=$NAME" \
  -addext "keyUsage=critical,digitalSignature" -addext "extendedKeyUsage=critical,codeSigning" \
  -addext "basicConstraints=critical,CA:false" 2>/dev/null
openssl pkcs12 -export -legacy -inkey "$W/k.pem" -in "$W/c.pem" -name "$NAME" -passout pass:t -out "$W/s.p12" 2>/dev/null ||
  openssl pkcs12 -export -inkey "$W/k.pem" -in "$W/c.pem" -name "$NAME" -passout pass:t -out "$W/s.p12"
security create-keychain -p ci "$KC"
security unlock-keychain -p ci "$KC"
security import "$W/s.p12" -k "$KC" -P t -T /usr/bin/codesign >/dev/null
security list-keychains -d user -s "$KC" "${BEFORE[@]}"
security set-key-partition-list -S apple-tool:,apple: -s -k ci "$KC" >/dev/null
sudo security add-trusted-cert -d -r trustRoot -p codeSign -k /Library/Keychains/System.keychain "$W/c.pem"

for v in 1 2; do
  mkdir "$W/$v"; ditto "$APP" "$W/$v/Scribe Sync.app"
  /usr/libexec/PlistBuddy -c "Set :CFBundleVersion 90$v" "$W/$v/Scribe Sync.app/Contents/Info.plist"
  codesign --force --deep --timestamp=none --sign "$NAME" --keychain "$KC" "$W/$v/Scribe Sync.app"
  codesign -d -r- -vvv "$W/$v/Scribe Sync.app" 2>&1 | grep -E "^CDHash=|designated"
done

export SCRIBE_SYNC_HOME="$W/home"
RC=0
for step in "1 before" "2 after"; do
  set -- $step
  echo "== $2 the update"
  perl -e 'alarm 60; exec @ARGV' "$W/$1/Scribe Sync.app/Contents/MacOS/Scribe Sync" --self-test-secrets "$2" || RC=1
done
echo "== entries the app itself left in the keychain (names only)"
security dump-keychain 2>/dev/null | grep -iE '"(svce|labl|acct)"|0x00000007' | grep -iE "scribe|webkit|webcrypto" | sort -u || echo none
exit $RC
