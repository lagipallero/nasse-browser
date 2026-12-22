#!/bin/bash
# Creates a self-signed code-signing certificate "nasse-browser Local Signing" in the login keychain.
# build.sh signs the app with it, so rebuilt apps keep their Keychain access (no password prompts).
set -euo pipefail
NAME="nasse-browser Local Signing"
if security find-identity -p codesigning | grep -q "\"$NAME\""; then
    echo "\"$NAME\" already exists."; exit 0
fi
D="$(mktemp -d)"; trap 'rm -rf "$D"' EXIT
cat > "$D/cert.cnf" <<CNF
[ req ]
distinguished_name = dn
x509_extensions = ext
prompt = no
[ dn ]
CN = $NAME
[ ext ]
basicConstraints = critical, CA:false
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
CNF
/usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -keyout "$D/key.pem" -out "$D/cert.pem" -days 3650 -config "$D/cert.cnf" 2>/dev/null
PASS="$(/usr/bin/openssl rand -hex 16)"
/usr/bin/openssl pkcs12 -export -inkey "$D/key.pem" -in "$D/cert.pem" -name "$NAME" -out "$D/id.p12" -passout "pass:$PASS" 2>/dev/null
security import "$D/id.p12" -k ~/Library/Keychains/login.keychain-db -P "$PASS" -T /usr/bin/codesign
echo "Created \"$NAME\"."
