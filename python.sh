#!/bin/sh
set -eu
for py in "${MCL_PYTHON:-python3}" python3.14 python3.13 python3.12 python3.11; do
    if command -v "$py" >/dev/null 2>&1 && "$py" -I -B -c 'import tomllib, hashlib; assert hasattr(hashlib,"file_digest")' 2>/dev/null; then
        exec "$py" -E -s -B "$@"
    fi
done
echo 'Install Python 3.11+ or set MCL_PYTHON to its executable.' >&2
exit 1
