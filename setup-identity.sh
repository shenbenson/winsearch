#!/bin/bash
# Creates the self-signed "WinSearch Local" code-signing identity in the login
# keychain so build.sh can sign WinSearch with a stable identity (Accessibility
# grants then survive rebuilds). Run once per machine.
set -euo pipefail
cd "$(dirname "$0")"

if security find-identity -v -p codesigning 2>/dev/null | grep -q '"WinSearch Local"'; then
    echo "Identity 'WinSearch Local' already exists — nothing to do."
    exit 0
fi

mkdir -p certs
openssl req -x509 -newkey rsa:3072 \
    -keyout certs/key.pem -out certs/cert.pem -days 3650 -nodes \
    -subj "/CN=WinSearch Local/O=$(id -un)" \
    -addext "keyUsage=digitalSignature" \
    -addext "extendedKeyUsage=1.3.6.1.5.5.7.3.3" \
    -addext "basicConstraints=critical,CA:TRUE"
chmod 600 certs/key.pem

security import certs/key.pem -k "$HOME/Library/Keychains/login.keychain-db" -T /usr/bin/codesign
security import certs/cert.pem -k "$HOME/Library/Keychains/login.keychain-db" -T /usr/bin/codesign
security add-trusted-cert -r trustRoot -p codeSign -k "$HOME/Library/Keychains/login.keychain-db" certs/cert.pem

# The key lives in the keychain now; keep only the public cert for
# security remove-trusted-cert during uninstall.
rm certs/key.pem

security find-identity -v -p codesigning | grep -m1 "WinSearch Local"
echo "Identity created. Next: ./build.sh && ./install.sh"
