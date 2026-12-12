#!/usr/bin/env bash
# Sign a Diplomat.app with this Mac's own signing identity, made on first use.
# Usage: ./install/sign-app.sh <bundle>      (assemble-app.sh calls it before the swap)
#
# macOS ties what an app is allowed (App Management, the Documents folder) to its
# designated requirement. An ad-hoc signature's is the build's hash, new every build; a
# certificate's is the bundle id and the certificate, the same for every build. The
# certificate is self-signed and kept with its key in the default keychain.
#
# codesign waits on a password prompt for a locked keychain, so with it locked or
# missing (ssh, a scratch HOME) the bundle keeps the linker's ad-hoc signature.
set -euo pipefail
[ "$#" -eq 1 ] || { echo "usage: $0 <bundle>" >&2; exit 2; }
APP="$1"
NAME="Diplomat Local Signing"

/usr/bin/python3 -I -c '
import ctypes, sys
sec = ctypes.CDLL("/System/Library/Frameworks/Security.framework/Security")
kc, status = ctypes.c_void_p(), ctypes.c_uint32()
if sec.SecKeychainCopyDefault(ctypes.byref(kc)) or sec.SecKeychainGetStatus(kc, ctypes.byref(status)):
    sys.exit(1)
sys.exit(0 if status.value & 1 else 1)  # kSecUnlockStateStatus
' || {
  echo "sign-app.sh: the default keychain is locked or missing, so this build keeps its ad-hoc" \
       "signature: macOS takes it for a new app and asks for its permissions again" >&2
  exit 0
}

# The lowest SHA-1 of those named $NAME, so two first builds racing to make one agree.
identity() {
  security find-identity -p codesigning | awk -v n="\"$NAME\"" 'index($0, n) { print $2 }' | sort -u | head -1
}
SHA="$(identity)"
if [ -z "$SHA" ]; then
  TMP="$(mktemp -d)"
  trap 'rm -rf "$TMP"' EXIT
  /usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -days 36500 -subj "/CN=$NAME" \
    -addext "keyUsage=critical,digitalSignature" -addext "extendedKeyUsage=critical,codeSigning" \
    -keyout "$TMP/key.pem" -out "$TMP/cert.pem" 2>/dev/null
  /usr/bin/openssl pkcs12 -export -inkey "$TMP/key.pem" -in "$TMP/cert.pem" -passout pass:p12 -out "$TMP/id.p12"
  security import "$TMP/id.p12" -P p12 -T /usr/bin/codesign >/dev/null
  SHA="$(identity)"
fi
codesign --force --timestamp=none --sign "$SHA" "$APP"