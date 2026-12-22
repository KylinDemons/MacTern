#!/bin/bash
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
exec /bin/bash "$here/prepare-runtime.sh"
