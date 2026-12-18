# Deploys origin/master when it has moved: verify the signature, build and
# switch to exactly that commit, and only then advance the checkout. A failed
# run leaves HEAD behind, so the next run tries again.
set -euo pipefail

cd "$NIXOS_DIR"

# Allow root to access the user-owned repo.
git config --global --get-all safe.directory | grep -qxF "$NIXOS_DIR" \
  || git config --global --add safe.directory "$NIXOS_DIR"

# As the owner: root-owned files in .git (config, fetched objects) lock the
# owner out of their own checkout.
runuser -u "$OWNER" -- git remote set-url origin "$ORIGIN_URL"
runuser -u "$OWNER" -- git fetch --no-tags origin

LOCAL=$(git rev-parse HEAD)
# The full ref: a pushed tag named origin/master would shadow the short name
# and pin REMOTE to an old commit with no error.
REMOTE=$(git rev-parse refs/remotes/origin/master)
FAILED="$STATE_DIRECTORY/failed"

if [ "$LOCAL" = "$REMOTE" ]; then
  rm -f "$FAILED"
  echo "Up to date at $LOCAL"
  exit 0
fi

COMMIT_LOG=$(git log --oneline "HEAD..$REMOTE" | head -10)
# The verified commit itself: not the worktree, and not whatever origin
# points at by the time the build starts.
FLAKE="git+file://$NIXOS_DIR?rev=$REMOTE"

deploy() {
  if ! git -c gpg.ssh.allowedSignersFile="$ALLOWED_SIGNERS" -c gpg.ssh.program="$SSH_KEYGEN" verify-commit "$REMOTE"; then
    echo "REFUSED: $REMOTE is not signed by a key in $ALLOWED_SIGNERS"
    return 1
  fi
  # No rollback to an older signed commit via a force-push.
  if ! git merge-base --is-ancestor HEAD "$REMOTE"; then
    echo "REFUSED: $REMOTE is not a descendant of $LOCAL"
    return 1
  fi
  # Before anything is built: a cache miss on something big has hung the Pi
  # for 10h.
  local plan heavy
  if ! plan=$(nix build --dry-run "$FLAKE#nixosConfigurations.ahiru.config.system.build.toplevel" 2>&1); then
    echo "$plan"
    return 1
  fi
  if ! heavy=$(analyze-flake-update heavy <<<"$plan"); then
    echo "REFUSED: not in the binary caches, and too heavy to compile on the Pi:"
    echo "$heavy"
    echo "Wait for the caches, or build it elsewhere and copy the closure over."
    return 1
  fi
  nixos-rebuild switch --flake "$FLAKE#ahiru" || return 1
  # As the owner, or the files it creates in the checkout belong to root.
  runuser -u "$OWNER" -- git merge --ff-only "$REMOTE"
}

LOG=$(mktemp)
trap 'rm -f "$LOG"' EXIT
NOW=$(date +%s)

if deploy 2>&1 | tee "$LOG"; then
  rm -f "$FAILED"
  SUBJECT="NixOS config updated successfully"
  SUMMARY="NixOS config on ahiru.pl has been updated to $REMOTE."
else
  # Retried on every run, but mailed once per commit and then at most daily
  # (20h, because the timer jitters by an hour).
  read -r failed_rev mailed_at 2>/dev/null <"$FAILED" || true
  if [ "${failed_rev:-}" = "$REMOTE" ] && [ $((NOW - mailed_at)) -lt 72000 ]; then
    echo "Deploy of $REMOTE failed again; already reported"
    exit 0
  fi
  echo "$REMOTE $NOW" >"$FAILED"
  SUBJECT="NixOS config update FAILED"
  SUMMARY="Deploying $REMOTE on ahiru.pl FAILED; the box stays on $LOCAL.
Every run retries. The next mail comes when origin/master moves, or in a day."
fi

NOTIFY_EMAIL=$(yq -r '.notify_email // empty' "$NOTIFY_CONFIG" || true)
if [ -z "$NOTIFY_EMAIL" ]; then
  echo "No notify_email in $NOTIFY_CONFIG - not mailing: $SUBJECT"
  exit 0
fi

msmtp -t <<EOF
Subject: [ahiru] $SUBJECT
To: $NOTIFY_EMAIL
Content-Type: text/plain; charset=utf-8

$SUMMARY

=== Commits ===
$COMMIT_LOG

=== Output (last 50 lines) ===
$(tail -50 "$LOG")

---
Sent from ahiru.pl auto-updater
EOF
