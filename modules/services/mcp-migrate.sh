# mcp-migrate BASE SERVICE_USER DEPLOY_USER SERVICE_UNIT
#
# Lays out BASE so the server cannot change the code it runs:
#   BASE          root        nobody can swap repo/ for another directory
#   BASE/repo     DEPLOY_USER checkout + .venv, read-only to the server
#   BASE/.cache   DEPLOY_USER uv cache
#   BASE/state    SERVICE_USER token DB, learn DB
# Until 2026-12 the server owned all of BASE and kept its state inside repo/.
# That tree is set aside whole rather than chowned: the server could have
# written to .git/config, the venv and the uv cache, and each of those runs as
# whoever uses the checkout next. The deploy script then clones afresh.
set -euo pipefail
base=$1 svc=$2 deploy=$3 unit=$4
state=$base/state repo=$base/repo
stamp=$(date +%Y%m%dT%H%M%S)

install -d -o root -g root -m 0755 "$base"
install -d -o "$svc" -g "$svc" -m 0700 "$state"

if [ -d "$repo" ] && [ "$(stat -c %U "$repo")" != "$deploy" ]; then
  # It rewrites the token DB on every request; a copy moved from under it
  # would lose whatever it writes next.
  if systemctl is-active --quiet "$unit"; then
    echo "$unit is still running on the old layout; stop it first" >&2
    exit 1
  fi
  for f in .token_db.json .learn.db .learn.db-wal .learn.db-shm; do
    [ -e "$repo/$f" ] || continue
    # The copy in repo/ is the one the server last used.
    [ ! -e "$state/$f" ] || mv -n -- "$state/$f" "$state/$f.superseded-$stamp"
    mv -n -- "$repo/$f" "$state/$f"
    # mv -n declines silently.
    [ ! -e "$repo/$f" ]
    echo "moved $f into $state"
  done
  old=$base/old-layout-$stamp
  install -d -o root -g root -m 0700 "$old"
  mv -- "$repo" "$old/repo"
  for f in "$base"/.cache "$base"/token_db.backup-*.json; do
    [ ! -e "$f" ] || mv -- "$f" "$old/"
  done
  echo "old checkout set aside in $old"
fi

install -d -o "$deploy" -g "$deploy" -m 0755 "$repo"
install -d -o "$deploy" -g "$deploy" -m 0700 "$base/.cache"
