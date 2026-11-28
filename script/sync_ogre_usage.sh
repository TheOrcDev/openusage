#!/bin/bash
# Pull Ogre's Claude/Codex session logs onto this Mac so OrcUsage can count them.
# Read-only on Ogre, incremental rsync, jsonl (and zst) only. No credentials or config.
set -u
PATH=/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin
SSH_HOST="${OGRE_SSH:-orcdev@192.168.1.138}"
SSH=(ssh -o BatchMode=yes -o ConnectTimeout=8 -o StrictHostKeyChecking=accept-new)
MIRROR="${ORCUSAGE_OGRE_MIRROR:-$HOME/Library/Application Support/OrcUsage/ogre-mirror}"
LOG="${ORCUSAGE_OGRE_SYNC_LOG:-$HOME/Library/Logs/OrcUsage/ogre-sync.log}"
mkdir -p "$MIRROR" "$(dirname "$LOG")" || exit 0

ts() { date '+%F %T %Z'; }
log() { echo "$(ts) $*" >>"$LOG"; }

if ! "${SSH[@]}" "$SSH_HOST" 'echo ok' >/dev/null 2>>"$LOG"; then
  log "ssh to $SSH_HOST failed; skipping"
  exit 0
fi

# Unique remote trees (follow symlinks like ~/.claude-hub/projects -> ~/.claude/projects once).
REMOTE_MAP="$("${SSH[@]}" "$SSH_HOST" 'python3 -c "
import os, glob
home = os.path.expanduser(\"~\")
seen = set()
for prefix, subdirs in ((\".claude\", (\"projects\",)), (\".codex\", (\"sessions\", \"archived_sessions\"))):
    for d in sorted(glob.glob(os.path.join(home, prefix + \"*\"))):
        if not os.path.isdir(d):
            continue
        label = os.path.basename(d)[1:] if os.path.basename(d).startswith(\".\") else os.path.basename(d)
        for sub in subdirs:
            p = os.path.join(d, sub)
            if not os.path.isdir(p):
                continue
            real = os.path.realpath(p)
            if real in seen:
                continue
            seen.add(real)
            print(label + \"\t\" + sub)
"' 2>>"$LOG")" || true

if [ -z "${REMOTE_MAP:-}" ]; then
  log "no remote session trees listed; skipping"
  exit 0
fi

copied=0
failed=0
while IFS=$'\t' read -r label sub; do
  [ -n "$label" ] && [ -n "$sub" ] || continue
  dest="$MIRROR/$label/$sub"
  mkdir -p "$dest" || continue
  # Trailing slashes: copy directory contents, not a symlink node.
  if /usr/bin/rsync -a --include='*/' --include='*.jsonl' --include='*.jsonl.zst' --exclude='*' \
      -e "${SSH[*]}" "$SSH_HOST:.$label/$sub/" "$dest/" >>"$LOG" 2>&1; then
    copied=$((copied + 1))
  else
    failed=$((failed + 1))
    log "rsync failed for .$label/$sub"
  fi
done <<<"$REMOTE_MAP"

# Decompress any .jsonl.zst in the mirror so OrcUsage can read them (add-only).
ZSTD=/opt/homebrew/bin/zstd
[ -x "$ZSTD" ] || ZSTD="$(command -v zstd || true)"
unz=0
if [ -n "$ZSTD" ]; then
  while IFS= read -r -d '' z; do
    out="${z%.zst}"
    [ -e "$out" ] && continue
    tmp="$out.tmp.$$"
    if "$ZSTD" -q -dc "$z" >"$tmp" 2>/dev/null && [ -s "$tmp" ]; then
      touch -r "$z" "$tmp" && mv -n "$tmp" "$out" && unz=$((unz + 1))
    fi
    rm -f "$tmp" 2>/dev/null
  done < <(find "$MIRROR" -type f -name '*.jsonl.zst' -print0 2>/dev/null)
fi

# Antigravity / agy conversation DBs (optional — only if Ogre has them).
AGY_REMOTE=".gemini/antigravity-cli/conversations"
if "${SSH[@]}" "$SSH_HOST" "test -d \$HOME/$AGY_REMOTE" >/dev/null 2>>"$LOG"; then
  dest="$MIRROR/gemini-antigravity-cli/conversations"
  mkdir -p "$dest" || true
  if /usr/bin/rsync -a --include='*/' --include='*.db' --include='*.db-wal' --include='*.db-shm' --exclude='*' \
      -e "${SSH[*]}" "$SSH_HOST:$AGY_REMOTE/" "$dest/" >>"$LOG" 2>&1; then
    copied=$((copied + 1))
  else
    failed=$((failed + 1))
    log "rsync failed for $AGY_REMOTE"
  fi
fi

# Keep the existing Mac-only zstd archive helper if present (does not touch Ogre).
if [ -x "$HOME/bin/codex-unz-archive.sh" ]; then
  "$HOME/bin/codex-unz-archive.sh" >>"$LOG" 2>&1 || true
fi

log "done trees_ok=$copied trees_failed=$failed zst_unz=$unz dest=$MIRROR"
exit 0
