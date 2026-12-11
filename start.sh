#!/usr/bin/env bash
set -euo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"
PORT="${PORT:-4321}"

echo "Avvio Second Brain su http://127.0.0.1:${PORT} ..."
exec /usr/bin/ruby "${DIR}/server.rb" "${PORT}"
