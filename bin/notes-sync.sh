#!/bin/bash
# notes-sync — commit / merge / push loop for Mac/Linux vaults (every 3 min)
# Strategy: MERGE, never rebase. Real conflicts surface as markers inside the
# note; non-conflict git failures keep their real error message instead of
# claiming "MERGE CONFLICT". Every run writes a JSON status file atomically
# so pi-web-notes can display sync issues at the top of the UI.

NOTES_DIR="${NOTES_DIR:-$HOME/Notes}"
GIT_KEY="${GIT_KEY:-$HOME/.ssh/notes_git}"
NOTES_SYNC_CONF="${NOTES_SYNC_CONF:-$HOME/.config/notes-sync.conf}"
[ -r "$NOTES_SYNC_CONF" ] && . "$NOTES_SYNC_CONF"
STATUS_FILE="${NOTES_SYNC_STATUS_FILE:-$NOTES_DIR/.git/notes-sync-status.json}"
export GIT_SSH_COMMAND="ssh -i $GIT_KEY -o IdentitiesOnly=yes -o BatchMode=yes"

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/notes-sync.XXXXXX")"
FETCH_ERR="$TMP_DIR/fetch.err"
COMMIT_ERR="$TMP_DIR/commit.err"
MERGE_ERR="$TMP_DIR/merge.err"
PUSH_ERR="$TMP_DIR/push.err"
trap 'rm -rf "$TMP_DIR"' EXIT

say() {
  local msg="$1"
  echo "notes-sync: $msg" >&2
  if command -v osascript >/dev/null 2>&1; then
    local safe
    safe="$(printf '%s' "$msg" | tr '\r\n\t' '   ' | sed 's/\\/\\\\/g; s/"/\\"/g' | cut -c1-240)"
    osascript -e "display notification \"$safe\" with title \"Notes sync\"" 2>/dev/null || true
  fi
}

first_err_line() {
  local f="$1"
  local line=""
  [ -r "$f" ] || { printf '%s' ""; return 0; }
  line="$(grep -iE -m1 'CONFLICT|fatal:|error:|Aborting|Unable to|cannot|ssh:|Could not|Permission denied|rejected' "$f" 2>/dev/null || true)"
  if [ -z "$line" ]; then
    line="$(grep -m1 '[^[:space:]]' "$f" 2>/dev/null || true)"
  fi
  printf '%s' "$line" | tr '\r\n' '  ' | sed 's/[[:space:]]*$//' | cut -c1-240
}

write_status() {
  local state="$1"
  local error_msg="$2"
  local files_nl="$3"
  command -v python3 >/dev/null 2>&1 || return 0

  local head_sha="" origin_sha="" behind_count="0" ahead_count="0" counts=""
  head_sha="$(git rev-parse --short HEAD 2>/dev/null || true)"
  origin_sha="$(git rev-parse --short origin/main 2>/dev/null || true)"
  counts="$(git rev-list --left-right --count HEAD...origin/main 2>/dev/null || true)"
  if [ -n "$counts" ]; then
    ahead_count="$(printf '%s' "$counts" | awk '{print $1+0}')"
    behind_count="$(printf '%s' "$counts" | awk '{print $2+0}')"
  fi

  SYNC_STATUS_FILE="$STATUS_FILE" \
  SYNC_STATE="$state" \
  SYNC_ERROR="$error_msg" \
  SYNC_FILES_NL="$files_nl" \
  SYNC_BEHIND="$behind_count" \
  SYNC_AHEAD="$ahead_count" \
  SYNC_HEAD="$head_sha" \
  SYNC_ORIGIN_HEAD="$origin_sha" \
  python3 - <<'PY' 2>/dev/null || true
import datetime, json, os, tempfile

path = os.environ["SYNC_STATUS_FILE"]
state = os.environ["SYNC_STATE"]
error = os.environ.get("SYNC_ERROR") or None
files = [f for f in os.environ.get("SYNC_FILES_NL", "").split("\n") if f]
now = datetime.datetime.now(datetime.timezone.utc).replace(microsecond=0).isoformat().replace("+00:00", "Z")

prev = {}
try:
    with open(path, "r", encoding="utf-8") as fh:
        data = json.load(fh)
        if isinstance(data, dict):
            prev = data
except Exception:
    pass

last_ok_at = now if state == "ok" else prev.get("lastOkAt")
if state == "ok":
    since = None
elif prev.get("state") == state and prev.get("since"):
    since = prev.get("since")
else:
    since = now

payload = {
    "state": state,
    "checkedAt": now,
    "lastOkAt": last_ok_at,
    "since": since,
    "behindCount": int(os.environ.get("SYNC_BEHIND") or "0"),
    "aheadCount": int(os.environ.get("SYNC_AHEAD") or "0"),
    "files": files,
    "error": error,
    "head": os.environ.get("SYNC_HEAD") or None,
    "originHead": os.environ.get("SYNC_ORIGIN_HEAD") or None,
}

parent = os.path.dirname(path) or "."
os.makedirs(parent, exist_ok=True)
fd, tmp = tempfile.mkstemp(prefix=".notes-sync-status-", dir=parent)
try:
    with os.fdopen(fd, "w", encoding="utf-8") as fh:
        json.dump(payload, fh, ensure_ascii=False, indent=2)
        fh.write("\n")
    os.chmod(tmp, 0o644)
    os.replace(tmp, path)
except Exception:
    try:
        os.unlink(tmp)
    except Exception:
        pass
PY
}

if [ -z "${TAILNET_URL:-}" ]; then
  say "TAILNET_URL missing — create $NOTES_SYNC_CONF"
  exit 1
fi

fetch_all() {
  # primary: public hostname; fallback: tailnet IP (updates the same tracking ref)
  git fetch origin -q 2>"$FETCH_ERR" && return 0
  git fetch "$TAILNET_URL" +refs/heads/main:refs/remotes/origin/main -q 2>>"$FETCH_ERR" && return 0
  return 1
}

push_all() {
  git push -q 2>"$PUSH_ERR" && return 0
  git push -q "$TAILNET_URL" main 2>>"$PUSH_ERR" && return 0
  return 1
}

cd "$NOTES_DIR" || exit 0

# 1. A merge left waiting for human resolution? Finish it once markers are gone.
if git rev-parse -q --verify MERGE_HEAD >/dev/null 2>&1; then
  unresolved_nl=""
  unresolved_csv=""
  while IFS= read -r -d '' f; do
    if grep -qE '^(<<<<<<<|>>>>>>>) ' "$f" 2>/dev/null; then
      if [ -n "$unresolved_nl" ]; then
        unresolved_nl="$unresolved_nl
$f"
        unresolved_csv="$unresolved_csv, $f"
      else
        unresolved_nl="$f"
        unresolved_csv="$f"
      fi
    fi
  done < <(git diff --name-only --diff-filter=U -z)
  if [ -n "$unresolved_nl" ]; then
    reason="Conflict markers still in: $unresolved_csv"
    write_status "conflict" "$reason" "$unresolved_nl"
    say "$reason — reopen the note, remove markers"
    exit 0
  fi
  if ! git add -A 2>"$COMMIT_ERR"; then
    reason="$(first_err_line "$COMMIT_ERR")"
    write_status "commit_failed" "${reason:-git add failed}" ""
    say "commit failed: ${reason:-git add failed}"
    exit 0
  fi
  if ! git commit -q --no-edit 2>"$COMMIT_ERR"; then
    reason="$(first_err_line "$COMMIT_ERR")"
    write_status "commit_failed" "${reason:-git commit failed}" ""
    say "commit failed: ${reason:-git commit failed}"
    exit 0
  fi
  if ! push_all; then
    reason="$(first_err_line "$PUSH_ERR")"
    write_status "push_failed" "${reason:-git push failed}" ""
    say "resolved but push failed: ${reason:-retrying next tick}"
    exit 0
  fi
  write_status "ok" "" ""
  say "conflict resolved — synced $(date +%H:%M)"
  exit 0
fi

# 2. Commit local changes (FSNotes/other editors write plain files)
if ! git add -A 2>"$COMMIT_ERR"; then
  reason="$(first_err_line "$COMMIT_ERR")"
  write_status "commit_failed" "${reason:-git add failed}" ""
  say "commit failed: ${reason:-git add failed}"
  exit 0
fi
if ! git diff --cached --quiet; then
  if ! git commit -q -m "autosync $(date '+%F %T')" 2>"$COMMIT_ERR"; then
    reason="$(first_err_line "$COMMIT_ERR")"
    write_status "commit_failed" "${reason:-git commit failed}" ""
    say "commit failed: ${reason:-git commit failed}"
    exit 0
  fi
fi

# 3. Integrate remote: merge (fast-forward when clean, markers when not)
if ! fetch_all; then
  reason="$(first_err_line "$FETCH_ERR")"
  write_status "fetch_failed" "${reason:-git fetch failed}" ""
  say "fetch failed (public + tailnet): ${reason:-unknown error}"
  exit 0
fi

if [ -n "$(git rev-list main..origin/main 2>/dev/null)" ]; then
  if ! git merge --no-edit origin/main >"$MERGE_ERR" 2>&1; then
    reason="$(first_err_line "$MERGE_ERR")"
    if git rev-parse -q --verify MERGE_HEAD >/dev/null 2>&1; then
      conflict_nl=""
      conflict_csv=""
      while IFS= read -r -d '' f; do
        if [ -n "$conflict_nl" ]; then
          conflict_nl="$conflict_nl
$f"
          conflict_csv="$conflict_csv, $f"
        else
          conflict_nl="$f"
          conflict_csv="$f"
        fi
      done < <(git diff --name-only --diff-filter=U -z)
      if [ -n "$conflict_nl" ]; then
        write_status "conflict" "${reason:-Merge conflict}" "$conflict_nl"
        say "MERGE CONFLICT in $conflict_csv — ${reason:-remove <<<<<<< markers and save}"
        exit 0
      fi
    fi
    write_status "merge_failed" "${reason:-git merge failed}" ""
    say "merge failed: ${reason:-unknown error}"
    exit 0
  fi
fi

# 4. Publish
if ! push_all; then
  reason="$(first_err_line "$PUSH_ERR")"
  write_status "push_failed" "${reason:-git push failed}" ""
  say "push failed: ${reason:-unknown error}"
  exit 0
fi

write_status "ok" "" ""
exit 0
