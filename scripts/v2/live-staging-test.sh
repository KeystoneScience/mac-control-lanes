#!/bin/bash
set -euo pipefail
unset CDPATH
umask 077
here=$(cd -- "$(dirname -- "$0")" && pwd -P)
exec /usr/bin/python3 -IB "$here/live_staging.py" "$@"
