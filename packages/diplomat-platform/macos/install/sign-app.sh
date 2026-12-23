#!/usr/bin/env bash
# Sign a Diplomat.app with this Mac's own signing identity, made on first use.
# Usage: ./install/sign-app.sh <bundle>      (assemble-app.sh calls it before the swap)
#
# macOS ties what an app is allowed (App Management, the Documents folder) to its
# designated requirement. An ad-hoc signature's is the build's hash, new every build; a
# certificate's is the bundle id and the certificate, the same for every build. The
# certificate is self-signed and kept with its key in a keychain of their own.
#
# Only a keychain's password lets codesign use a key without a prompt, which waits with
# no one to answer it in a self-update or CI: so this keychain's password is no secret.
set -euo pipefail
[ "$#" -eq 1 ] || { echo "usage: $0 <bundle>" >&2; exit 2; }
APP="$1"
NAME="Diplomat Local Signing"
STEM="$HOME/Library/Keychains/diplomat-signing"
PASS=diplomat

# securityd can refuse a keychain its right password at one path and open a copy of it at
# another. A copy has the same certificate, so builds keep their permissions; -new has its own.
for n in "" -2 -3 -4 -new; do
  KC="$STEM$n.keychain-db"
  if [ ! -e "$KC" ]; then
    case "$n" in
      -[234]) cp "$STEM.keychain-db" "$KC" ;;
      *) [ -z "$n" ] || echo "sign-app.sh: no copy of $STEM.keychain-db opens, so this build gets a" \
           "new certificate: macOS takes it for a new app and asks for its permissions again" >&2
         security create-keychain -p "$PASS" "$KC" || [ -e "$KC" ] ;;   # or a racing build made it
    esac
  fi
  security unlock-keychain -p "$PASS" "$KC" 2>/dev/null && break
done
# codesign finds an identity only in a keychain on the search list. Of these, only $KC is on
# it: codesign could pick the same certificate in a locked one, and prompt.
listed() { security list-keychains -d user | sed -E 's/^[[:space:]]*"(.*)"$/\1/'; }
if [ "$(listed | grep -F "$STEM")" != "$KC" ]; then
  KEEP=(); while IFS= read -r k; do [[ "$k" == "$STEM"* ]] || KEEP+=("$k"); done < <(listed)
  security list-keychains -d user -s "${KEEP[@]+"${KEEP[@]}"}" "$KC"
fi
listed | grep -xF "$KC" >/dev/null || {
  echo "sign-app.sh: this HOME has no keychain search list, so this build keeps its ad-hoc" \
       "signature: macOS takes it for a new app and asks for its permissions again" >&2
  exit 0
}
security unlock-keychain -p "$PASS" "$KC"

# The lowest SHA-1 of those named $NAME, so two first builds racing to make one agree.
identity() {
  security find-identity -p codesigning "$KC" | awk -v n="\"$NAME\"" 'index($0, n) { print $2 }' | sort -u | head -1
}
SHA="$(identity)"
if [ -z "$SHA" ]; then
  TMP="$(mktemp -d)"
  trap 'rm -rf "$TMP"' EXIT
  /usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -days 36500 -subj "/CN=$NAME" \
    -addext "keyUsage=critical,digitalSignature" -addext "extendedKeyUsage=critical,codeSigning" \
    -keyout "$TMP/key.pem" -out "$TMP/cert.pem" 2>/dev/null
  /usr/bin/openssl pkcs12 -export -inkey "$TMP/key.pem" -in "$TMP/cert.pem" -passout pass:p12 -out "$TMP/id.p12"
  security import "$TMP/id.p12" -k "$KC" -P p12 -T /usr/bin/codesign >/dev/null
  SHA="$(identity)"
fi
# Lets codesign use the key unprompted. After identity(), so it also covers a key a racing
# first build imported and has yet to do this for.
security set-key-partition-list -S apple-tool:,apple: -s -k "$PASS" "$KC" >/dev/null
codesign --force --timestamp=none --sign "$SHA" "$APP"
