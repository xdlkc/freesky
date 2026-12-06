#!/bin/bash
# Creates the certificate FreeSky is signed with, so that macOS keeps its privacy grants
# across rebuilds. Everything happens on this Mac; the private key never leaves it.
#
#   scripts/make-signing-identity.sh          # once; the name is kept in .signing-identity
#
# Two steps need you: macOS asks for your login password to trust the certificate for code
# signing, and the first build that uses it shows a keychain window for codesign: choose
# "Always Allow".
set -euo pipefail
cd "$(dirname "$0")/.."

name="FreeSky Local Signing"
# Use Apple's /usr/bin/openssl so pkcs12 export stays compatible with macOS `security import`
# even when Homebrew OpenSSL 3 is earlier on PATH.
openssl_bin="/usr/bin/openssl"
[ -x "$openssl_bin" ] || openssl_bin="openssl"

if security find-identity -v -p codesigning 2> /dev/null | grep -qF "\"$name\""; then
  echo "The identity \"$name\" already exists in your keychain."
else
  work="$(mktemp -d "${TMPDIR:-/tmp}/freesky-identity.XXXXXX")"
  trap 'rm -rf "$work"' EXIT
  cat > "$work/req.cnf" <<CONFIG
[req]
distinguished_name = dn
x509_extensions = v3
prompt = no
[dn]
CN = $name
[v3]
basicConstraints = CA:false
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
CONFIG
  if ! "$openssl_bin" req -x509 -newkey rsa:2048 -nodes -keyout "$work/key.pem" -out "$work/cert.pem" -days 3650 -config "$work/req.cnf" 2> "$work/openssl.err"; then
    cat "$work/openssl.err" >&2
    exit 1
  fi
  password="$("$openssl_bin" rand -hex 18)"
  if ! "$openssl_bin" pkcs12 -export -out "$work/identity.p12" -inkey "$work/key.pem" -in "$work/cert.pem" -passout "pass:$password" 2> "$work/openssl.err"; then
    cat "$work/openssl.err" >&2
    exit 1
  fi
  security import "$work/identity.p12" -k "$HOME/Library/Keychains/login.keychain-db" -P "$password" -T /usr/bin/codesign -T /usr/bin/security
  echo "Imported the certificate. macOS now asks for your login password to trust it for code signing."
  security add-trusted-cert -r trustRoot -p codeSign -k "$HOME/Library/Keychains/login.keychain-db" "$work/cert.pem"
fi
printf '%s\n' "$name" > .signing-identity
echo "scripts/build.sh now signs with \"$name\". The first build shows a keychain window: choose Always Allow."
