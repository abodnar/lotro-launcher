#!/bin/bash
# Makes a certificate for signing the app on this Mac, so macOS remembers its permissions after a rebuild.
# It stays in the login keychain, and its key can't be exported.
set -euo pipefail

name="LOTRO Launcher Local Signing"
if security find-certificate -c "$name" >/dev/null 2>&1; then echo "\"$name\" is already in your keychain."; exit; fi

umask 077
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
cat > "$work/settings" <<SETTINGS
[req]
distinguished_name = subject
x509_extensions = signing
prompt = no
[subject]
CN = $name
[signing]
basicConstraints = critical, CA:false
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
SETTINGS

# The password only protects the file between these commands.
PASS="$(/usr/bin/openssl rand -hex 24)"; export PASS
/usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -config "$work/settings" -keyout "$work/key" -out "$work/certificate" 2>/dev/null
/usr/bin/openssl pkcs12 -export -inkey "$work/key" -in "$work/certificate" -name "$name" -passout env:PASS -out "$work/identity.p12"
security import "$work/identity.p12" -k "$(security login-keychain | sed 's/^ *"//; s/"$//')" -P "$PASS" -x -T /usr/bin/codesign >/dev/null
echo "Added \"$name\" to your keychain. If macOS asks whether codesign may use it, choose Always Allow."
