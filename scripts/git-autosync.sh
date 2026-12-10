#!/bin/bash
# Keeps origin/main close to the working tree, on one or several machines.
# Wired in .claude/settings.json by scripts/install.sh:
#   SessionStart -> "start"  commit leftovers, pull (rebase) + push now, in the foreground
#   Stop         -> "turn"   commit, pull (rebase) + push in the background, throttled (AUTOSYNC_THROTTLE_MIN, default 10)
#   PreCompact   -> "flush"  same as turn, no throttle
#   SessionEnd   -> "flush"
# Manual: "status" prints ahead/behind, dirty count, alert state and the log tail.
#
# Two machines (laptop + always-on box) push to the same main. What keeps them in sync:
#   1. Every sync pulls before it pushes: fetch, rebase local commits on origin/main (--autostash), push.
#      A push rejected by a race is retried up to 3 times.
#   2. Append-only notes (daily, MOCs, session INDEX, logbooks, MEMORY.md) use git's built-in
#      merge=union driver via .gitattributes (install.sh writes it), so both machines appending
#      to the same list keeps both lines instead of stopping the rebase.
#   3. A lock (mkdir, stale after 5 min) stops two syncs from racing each other.
#   4. A real conflict is never auto-resolved: the rebase is aborted, local commits stay, the state is
#      flagged in .claude/state/autosync.alert, Claude is told on every turn until it is fixed, and
#      .claude/autosync-alert.sh (optional, per repo, e.g. Telegram) is called once, but only if the
#      problem is still open after AUTOSYNC_ALERT_GRACE_MIN (default 15; 0 = at once), so a race that
#      the next sync heals never reaches the phone. When an alert that was sent clears,
#      .claude/autosync-clear.sh REPO LOGFILE (optional) is called once.
# Never blocks Claude: always exits 0. Safety comes from the pre-commit secret scan
# (git-hooks/pre-commit, via core.hooksPath). Log: .claude/state/autosync.log
# Manual run: bash .claude/skills/git-autosync/scripts/git-autosync.sh flush

MODE="${1:-turn}"
# Drain hook JSON on stdin. Hooks close stdin; a manual run from a non-tty shell (Claude's
# Bash tool) leaves it open, so a plain `cat` would block forever. Read with a timeout instead.
if [ "$MODE" != "status" ] && [ ! -t 0 ]; then
  while IFS= read -r -t 2 _; do :; done 2>/dev/null
fi

ROOT="${CLAUDE_PROJECT_DIR:-$(git rev-parse --show-toplevel 2>/dev/null)}"
cd "$ROOT" 2>/dev/null || exit 0
GIT_DIR=$(git rev-parse --git-dir 2>/dev/null) || exit 0

STATE="$ROOT/.claude/state"
mkdir -p "$STATE"
LOG="$STATE/autosync.log"
STAMP="$STATE/autosync.last"
LOCK="$STATE/autosync.lock"
ALERT="$STATE/autosync.alert"
ALERT_SINCE="$STATE/autosync.alert.since"
ALERT_SENT="$STATE/autosync.alert.sent"
GRACE_MIN="${AUTOSYNC_ALERT_GRACE_MIN:-15}"
THROTTLE_MIN="${AUTOSYNC_THROTTLE_MIN:-10}"
SELF="$ROOT/.claude/skills/git-autosync/scripts/git-autosync.sh"

log() { echo "$(date '+%F %T') [$MODE] $*" >>"$LOG"; }
notify() { printf '{"systemMessage": "git autosync: %s"}\n' "$1"; }

# Flag a state that needs a human. External alert fires once per problem, after the grace period.
raise() {
  log "ALERT: $1"
  [ -f "$ALERT" ] || date +%s >"$ALERT_SINCE"
  echo "$1" >"$ALERT"
  maybe_alert
}
# Called on every hook run, so a problem that outlives the grace period is sent on the next turn.
maybe_alert() {
  [ -f "$ALERT" ] && [ ! -f "$ALERT_SENT" ] || return 0
  local since; since=$(cat "$ALERT_SINCE" 2>/dev/null || echo 0)
  [ $(( $(date +%s) - since )) -ge $(( GRACE_MIN * 60 )) ] || return 0
  touch "$ALERT_SENT"
  log "alert sent (open since $(date -r "$since" '+%T' 2>/dev/null || echo '?'))"
  if [ -x "$ROOT/.claude/autosync-alert.sh" ]; then
    "$ROOT/.claude/autosync-alert.sh" "$(basename "$ROOT")" "$(cat "$ALERT")" "$LOG" >/dev/null 2>&1 || true
  fi
}
clear_alert() {
  [ -f "$ALERT" ] || return 0
  rm -f "$ALERT" "$ALERT_SINCE"
  log "alert cleared, in sync"
  if [ -f "$ALERT_SENT" ]; then
    rm -f "$ALERT_SENT"
    [ -x "$ROOT/.claude/autosync-clear.sh" ] && \
      "$ROOT/.claude/autosync-clear.sh" "$(basename "$ROOT")" "$LOG" >/dev/null 2>&1 || true
  fi
  return 0
}

if [ "$MODE" = "status" ]; then
  git fetch -q origin main 2>/dev/null
  echo "branch:  $(git rev-parse --abbrev-ref HEAD)"
  echo "ahead:   $(git rev-list --count origin/main..main 2>/dev/null)"
  echo "behind:  $(git rev-list --count main..origin/main 2>/dev/null)"
  echo "dirty:   $(git status --porcelain | wc -l | tr -d ' ') paths"
  echo "hooks:   $(git config core.hooksPath || echo 'core.hooksPath unset, NO secret scan')"
  echo "union:   $(grep -c 'merge=union' .gitattributes 2>/dev/null || echo 0) .gitattributes rules"
  echo "alert:   $(cat "$ALERT" 2>/dev/null || echo none)"
  echo "--- log"; tail -n 15 "$LOG" 2>/dev/null
  exit 0
fi

# Only the main checkout on main. Worktrees and other branches are left alone.
[ "$(git rev-parse --abbrev-ref HEAD 2>/dev/null)" = "main" ] || exit 0
[ "$(git rev-parse --git-common-dir)" = "$GIT_DIR" ] || exit 0

# Cloud sync clients (Drive, Dropbox) have deleted .gitignore before. Without it, add -A would stage .env and
# every gigabyte of media. Stop until it is back.
if [ ! -s "$ROOT/.gitignore" ]; then
  log "skip: .gitignore missing or empty"
  notify ".gitignore is missing (sync client?). Nothing committed. Restore it with: git checkout -- .gitignore"
  exit 0
fi

busy() {
  # An in-flight git operation (or a stale lock left by a sync client) means hands off.
  local f
  for f in index.lock MERGE_HEAD rebase-merge rebase-apply CHERRY_PICK_HEAD; do
    [ -e "$GIT_DIR/$f" ] && { log "skip: $f present"; return 0; }
  done
  return 1
}

take_lock() {
  if mkdir "$LOCK" 2>/dev/null; then echo $$ >"$LOCK/pid"; return 0; fi
  local age=$(( $(date +%s) - $(stat -f %m "$LOCK" 2>/dev/null || stat -c %Y "$LOCK" 2>/dev/null || echo 0) ))
  if [ "$age" -gt 300 ]; then
    rm -rf "$LOCK"; log "removed stale lock (${age}s)"
    mkdir "$LOCK" 2>/dev/null && { echo $$ >"$LOCK/pid"; return 0; }
  fi
  log "skip: another sync holds the lock"
  return 1
}

commit_all() {
  [ -z "$(git status --porcelain)" ] && return 1
  git add -A >>"$LOG" 2>&1
  local files areas n
  files=$(git diff --cached --name-only)
  [ -z "$files" ] && return 1
  n=$(echo "$files" | wc -l | tr -d ' ')
  areas=$(echo "$files" | awk -F/ '{ if ($1==".claude" && NF>2) print $1"/"$2; else if (NF>1) print $1; else print "root" }' | sort -u | head -6 | paste -sd, -)
  if git commit -q -m "autosync: $areas ($n files)" >>"$LOG" 2>&1; then
    log "committed $n files: $areas"
    return 0
  fi
  # Commit refused. Unstage so nothing half-done lingers.
  git reset -q >/dev/null 2>&1
  if [ -z "$(git config user.email)" ] && tail -n 20 "$LOG" | grep -q "Author identity unknown"; then
    log "COMMIT BLOCKED: no git identity (user.email unset)"
    notify "commit failed, no git identity. Run: git config user.name \\\"...\\\" && git config user.email \\\"...\\\""
    return 2
  fi
  log "COMMIT BLOCKED by pre-commit, see lines above"
  notify "commit blocked by the secret scan. Check .claude/state/autosync.log and move the key to .env or gitignore the file."
  return 2
}

# Pull (rebase) then push. Returns 0 when local main == origin/main.
sync_now() {
  local try ahead behind
  for try in 1 2 3; do
    git fetch -q origin main >>"$LOG" 2>&1 || { log "fetch failed (offline?)"; return 1; }
    behind=$(git rev-list --count main..origin/main 2>/dev/null || echo 0)
    if [ "$behind" -gt 0 ]; then
      if git rebase -q --autostash origin/main >>"$LOG" 2>&1; then
        log "rebased on $behind remote commits"
      else
        local files
        files=$(git diff --name-only --diff-filter=U 2>/dev/null | paste -sd, -)
        git rebase --abort >/dev/null 2>&1
        if [ -n "$files" ]; then
          raise "rebase conflict with origin/main in: $files. Local commits kept, nothing pushed. Fix by hand: git pull --rebase, resolve, git push."
        else
          # No conflicted file: the rebase was interrupted (index.lock held by another git process,
          # or a file changed under it). Usually heals on the next sync.
          raise "rebase interrupted, git was busy (no conflicting files). Local commits kept, nothing pushed. Retried on the next sync."
        fi
        return 1
      fi
    fi
    ahead=$(git rev-list --count origin/main..main 2>/dev/null || echo 0)
    [ "$ahead" -eq 0 ] && { clear_alert; return 0; }
    if git push -q origin main >>"$LOG" 2>&1; then
      log "pushed $ahead commits"
      clear_alert
      return 0
    fi
    log "push rejected (try $try), refetching"
    sleep $((try * 2))
  done
  raise "push failed 3 times. Run: bash .claude/skills/git-autosync/scripts/git-autosync.sh status"
  return 1
}

# Background worker: re-entered detached so the Stop hook returns instantly.
if [ "$MODE" = "_bg" ]; then
  take_lock || exit 0
  trap 'rm -rf "$LOCK"' EXIT
  busy && exit 0
  sync_now
  exit 0
fi

# Tell Claude about an open problem on every turn, not only at session start.
[ -f "$ALERT" ] && { notify "OUT OF SYNC: $(cat "$ALERT")"; maybe_alert; }

busy && exit 0

case "$MODE" in
  start)
    take_lock || exit 0
    trap 'rm -rf "$LOCK"' EXIT
    commit_all
    [ "$?" = 2 ] && exit 0
    sync_now
    touch "$STAMP"
    ;;
  turn|flush)
    if [ "$MODE" = "turn" ] && [ -f "$STAMP" ]; then
      age=$(( $(date +%s) - $(stat -f %m "$STAMP" 2>/dev/null || stat -c %Y "$STAMP" 2>/dev/null || echo 0) ))
      [ "$age" -lt $(( THROTTLE_MIN * 60 )) ] && exit 0
    fi
    take_lock || exit 0
    commit_all
    rc=$?
    rm -rf "$LOCK"
    [ "$rc" = 2 ] && exit 0
    touch "$STAMP"
    nohup bash "$SELF" _bg >/dev/null 2>&1 &
    ;;
esac
exit 0
