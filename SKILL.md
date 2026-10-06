---
name: git-autosync
description: Keep a workspace's GitHub copy current without thinking about it - commit and push on session start, every ~10 minutes of turns, before compact and at session end, with a secret scan in front of every commit. Use when setting up a new workspace or repo ("ponle el autosync", "que se suba solo a GitHub", "install autosync in X"), when GitHub looks behind the local copy, when a session warns "git autosync: ...", or to check whether the last push landed. Not for curated commits with real messages (do those by hand; autosync just sweeps what is left).
---

# git-autosync

Four Claude Code hooks call one script. The working tree on `main` gets committed as
`autosync: <areas> (<n> files)` and pushed in the background. It never blocks Claude:
every path exits 0, problems go to the log and, when a person has to act, to a one-line
`systemMessage`.

| Hook | Mode | Does |
|---|---|---|
| SessionStart | `start` | commit leftovers, then pull (rebase) + push in the foreground, so the session starts current |
| Stop | `turn` | commit, then pull (rebase) + push in the background, at most once per `AUTOSYNC_THROTTLE_MIN` (default 10) minutes |
| PreCompact | `flush` | same as turn, no throttle |
| SessionEnd | `flush` | same as turn, no throttle |

## Two machines on one repo

Built for a laptop + an always-on box pushing to the same `main` (lesson 2026-10-07: the
journal indexes conflicted three times in one evening, and a push loop raced itself).

1. **Pull before push, every sync.** `fetch`, `rebase --autostash origin/main`, `push`; a push
   lost to a race is retried 3 times. Drift window = the throttle (~10 min), not a whole session.
2. **`merge=union` for append-only notes.** `install.sh` writes the rules to `.gitattributes`
   (daily, weekly, MOCs, logbooks, session `INDEX.md`, `MEMORY.md`). Both machines appending to
   the same list keep both lines, no stop. Cost: a line edited on both sides shows up twice. Never
   add files whose structure breaks with duplicate lines (JSON, code, frontmatter-heavy notes).
3. **One sync at a time.** `mkdir` lock in `.claude/state/autosync.lock`, stale after 5 minutes.
   A sync that finds it held skips; the holder sweeps everything anyway.
4. **Loud on a real conflict.** Never auto-resolved: the rebase is aborted, local commits stay,
   the problem is written to `.claude/state/autosync.alert`, Claude sees `OUT OF SYNC: ...` on
   every turn until a sync succeeds, and `.claude/autosync-alert.sh REPO MESSAGE LOG` (optional,
   executable, per repo, e.g. a Telegram relay) runs once.

## Install in a workspace

1. Copy this folder to `<repo>/.claude/skills/git-autosync/`.
2. Read the repo's `.gitignore` first. Autosync runs `git add -A`: anything not ignored gets
   committed. Check with `git add -A -n | less` and ignore media, cloud-drive shortcut files
   (`*.gdoc`, `*.gsheet`, `*.gslides`), rendered decks, temp files, nested repos.
3. Run the secret scan over what would be committed before the first sweep:
   ```bash
   P=$(grep -o "PATTERN='.*'" .claude/skills/git-autosync/git-hooks/pre-commit | sed "s/^PATTERN='//;s/'$//")
   { git diff -U0; git ls-files -o --exclude-standard -z | xargs -0 cat; } | grep -aE -- "$P"
   ```
   Empty output = clean.
4. `bash .claude/skills/git-autosync/scripts/install.sh` (idempotent). It sets
   `core.hooksPath` to `git-hooks/` unless the repo has its own (then it only checks for a
   pre-commit), adds `.claude/state/` to `.gitignore`, and wires the four hooks into
   `.claude/settings.json` without touching existing ones, and adds the `merge=union` block
   to `.gitattributes`.
4b. Optional: an executable `.claude/autosync-alert.sh` that sends `$2` somewhere a person
   will see it (Telegram, email). Called with REPO MESSAGE LOGFILE, once per new problem.
5. Hooks load on the next session. To sweep now: `bash .claude/skills/git-autosync/scripts/git-autosync.sh flush`.

## Check / fix

```bash
bash .claude/skills/git-autosync/scripts/git-autosync.sh status
```

Prints ahead/behind, dirty count, hooksPath, union rule count, open alert and the last 15 log lines (`.claude/state/autosync.log`).

| Log / message | Meaning | Fix |
|---|---|---|
| `COMMIT BLOCKED by pre-commit` | secret scan hit | move the key to `.env`, or gitignore the file. False positive only: `git commit --no-verify` by hand |
| `OUT OF SYNC: rebase conflict ... in: <files>` | both machines changed the same lines of a non-union file | `git pull --rebase`, resolve the files listed, `git rebase --continue`, `git push`. Next sync clears the alert |
| `OUT OF SYNC: push failed 3 times` | network, auth, or a protected branch | `git push` by hand and read the error |
| `skip: another sync holds the lock` | normal, two hooks fired together | nothing. A lock older than 5 min is removed on its own |
| `.gitignore missing` | a sync client (Google Drive, Dropbox) deleted it | `git checkout -- .gitignore` |
| `skip: index.lock present` | another git command running, or a stale lock left by a sync client | if no git process runs: `rm .git/index.lock` |

## Rules

- Only `main`, only the main checkout. Worktrees and branches are left alone on purpose.
- Never commits without a `.gitignore`: sync clients have deleted it, and `.env` would go up.
- Curated commits still happen by hand when a piece of work deserves a message. Autosync
  sweeps the rest; it is a backup, not a history.
- Several sessions can share a workspace: a sweep can carry another session's half-done
  files. That is accepted. The push is what matters.
