#!/bin/sh
# Create a local, self-signed code-signing identity so Lanes Helper keeps its
# Accessibility grant across rebuilds. Asks for your login password once (hidden).
set -eu
NAME="Mac Control Lanes Local Signing"
KC="$HOME/Library/Keychains/login.keychain-db"
if security find-identity -p codesigning 2>/dev/null | grep -q "\"$NAME\""; then echo "Identity already exists."; exit 0; fi
d=$(mktemp -d); trap 'rm -rf "$d"' EXIT; chmod 700 "$d"
printf '[req]\ndistinguished_name=dn\nx509_extensions=ext\nprompt=no\n[dn]\nCN=%s\n[ext]\nbasicConstraints=critical,CA:false\nkeyUsage=critical,digitalSignature\nextendedKeyUsage=critical,codeSigning\n' "$NAME" > "$d/cfg"
openssl req -x509 -newkey rsa:2048 -nodes -keyout "$d/k.pem" -out "$d/c.pem" -days 3650 -config "$d/cfg" 2>/dev/null
pw=$(openssl rand -hex 16)
openssl pkcs12 -export -legacy -inkey "$d/k.pem" -in "$d/c.pem" -out "$d/id.p12" -passout "pass:$pw" -name "$NAME" 2>/dev/null \
  || openssl pkcs12 -export -inkey "$d/k.pem" -in "$d/c.pem" -out "$d/id.p12" -passout "pass:$pw" -name "$NAME"
security import "$d/id.p12" -k "$KC" -P "$pw" -T /usr/bin/codesign >/dev/null
printf 'Mac login password (lets codesign use the key without prompts): '
stty -echo; read -r lp; stty echo; echo
security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$lp" -D "$NAME" -t private "$KC" >/dev/null
echo "Created \"$NAME\". Rebuild Lanes Helper with ./install.sh, then re-enable it in Accessibility once."
