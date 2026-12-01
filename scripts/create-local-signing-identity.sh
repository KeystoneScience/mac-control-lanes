#!/bin/sh
# Create a local, self-signed code-signing identity so Lanes Helper keeps its
# Accessibility grant across rebuilds. `security` asks for your login password once
# (its own hidden prompt; the password never appears in a process argument).
#   --fix-access  only re-run the "let codesign use the key without prompts" step
set -eu
NAME="Mac Control Lanes Local Signing"
KC="$HOME/Library/Keychains/login.keychain-db"

allow_codesign() {
    echo "Enter your Mac login password when asked (lets codesign use the key without prompts)."
    security set-key-partition-list -S apple-tool:,apple:,codesign: -s -D "$NAME" -t private "$KC" >/dev/null
}

if security find-identity -p codesigning 2>/dev/null | grep -q "\"$NAME\""; then
    if [ "${1:-}" = "--fix-access" ]; then
        allow_codesign
        echo "Updated key access for \"$NAME\"."
    else
        echo "Identity already exists. If codesign still asks for keychain access, rerun with --fix-access."
    fi
    exit 0
fi
d=$(mktemp -d); trap 'rm -rf "$d"' EXIT; chmod 700 "$d"
printf '[req]\ndistinguished_name=dn\nx509_extensions=ext\nprompt=no\n[dn]\nCN=%s\n[ext]\nbasicConstraints=critical,CA:false\nkeyUsage=critical,digitalSignature\nextendedKeyUsage=critical,codeSigning\n' "$NAME" > "$d/cfg"
openssl req -x509 -newkey rsa:2048 -nodes -keyout "$d/k.pem" -out "$d/c.pem" -days 3650 -config "$d/cfg" 2>/dev/null
pw=$(openssl rand -hex 16)  # throwaway transport password for the temporary .p12 only
openssl pkcs12 -export -legacy -inkey "$d/k.pem" -in "$d/c.pem" -out "$d/id.p12" -passout "pass:$pw" -name "$NAME" 2>/dev/null \
  || openssl pkcs12 -export -inkey "$d/k.pem" -in "$d/c.pem" -out "$d/id.p12" -passout "pass:$pw" -name "$NAME"
security import "$d/id.p12" -k "$KC" -P "$pw" -T /usr/bin/codesign >/dev/null
if ! allow_codesign; then
    echo "Identity imported, but key access was not updated. Rerun: $0 --fix-access" >&2
    exit 1
fi
echo "Created \"$NAME\". Rebuild Lanes Helper with ./install.sh, then re-enable it in Accessibility once."
