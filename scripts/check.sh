#!/usr/bin/env bash
# The gate: `check` (devenv) runs this. `check fast` is the quick tier (format + compile);
# plain `check` is the full gate, run once before handing work back.
set -euo pipefail

cd "$(dirname "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")")"

mode=full
case "${1:-}" in
  "") ;;
  fast) mode=fast ;;
  *)
    echo "usage: check [fast]" >&2
    exit 2
    ;;
esac

mix local.hex --force --if-missing >/dev/null
mix deps.get --check-locked
mix format --check-formatted
mix compile --warnings-as-errors
[ "$mode" = fast ] && exit 0

scripts/with-postgres.sh mix test --warnings-as-errors
MIX_ENV=prod mix release --overwrite --quiet
shellcheck scripts/*.sh
typos
