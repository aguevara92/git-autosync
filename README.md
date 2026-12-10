# git-autosync

A Claude Code skill that keeps your GitHub copy of a workspace up to date while you work, so you never have to remember to commit and a week of changes never lives on one laptop only.

It wires four Claude Code hooks to one shell script:

| When | What happens |
|---|---|
| Session starts | commits anything left over, pulls (rebase), pushes |
| Claude finishes a turn | commits, pulls (rebase) and pushes, at most once every 10 minutes |
| Before `/compact` | same, right away |
| Session ends | same, right away |

Commits look like `autosync: journal,scripts (4 files)`. After session start, the pull and push run in the background, so Claude never waits on the network.

## Two machines, one repo

If you run the same workspace on a laptop and an always-on machine, both push to the same `main`. Autosync handles that:

- **Pull before every push.** Each sync fetches, rebases your local commits on top of GitHub (`--autostash`), then pushes. A push that loses a race is retried 3 times. The two copies are never more than one throttle window (10 minutes) apart while both are active.
- **Append-only notes merge on their own.** The installer adds `merge=union` rules to `.gitattributes` for daily notes, MOCs, logbooks, session indexes and `MEMORY.md`. When both machines add lines to the same list, git keeps both instead of stopping. The cost: a line edited on both sides shows up twice.
- **One sync at a time.** A lock in `.claude/state/` stops two hooks from committing or pushing over each other.
- **A real conflict is loud.** If both machines changed the same lines of any other file, autosync aborts the rebase, keeps your local commits, and shows `OUT OF SYNC: ...` in the session on every turn until it is fixed. If `.claude/autosync-alert.sh` exists and is executable, it is called once with the repo name, the message and the log path, so you can route it to Telegram, email or anything else.

Every commit goes through a secret scan first. If the staged diff contains something shaped like an API key (Anthropic, OpenAI, GitHub, Google, Shopify, Meta, Supabase, Telegram, Trello, Perplexity, Apify, JWTs, private key blocks), or a `.env` / `.mcp.json` file, the commit is refused and the session gets a one-line warning.

## Sharing a workspace with other people

git-autosync keeps one GitHub repo current. If several people work in the same workspace (a partner, an assistant, a small team) and you want to know who is at the keyboard, decide which parts of the project each person can open, and keep a signed log of who changed what, add [shared-brain](https://github.com/aguevara92/shared-brain) on top. Its setup asks whether the folder should travel over GitHub, Google Drive or Dropbox, recommends GitHub, and installs this skill as part of that path. Everyone who clones the repo gets the hooks too, so each person's changes reach GitHub on their own.

## Who it is for

People who use Claude Code as a working environment rather than only for code: a folder of notes, client docs, scripts and skills that changes all day. In a folder like that, commits work as a backup, and this skill treats them as one.

If your repo is a codebase where commit history matters, you probably want your own commits. Autosync still works there, it just sweeps whatever you did not commit yourself.

## Install

```bash
cd your-workspace
git clone https://github.com/aguevara92/git-autosync .claude/skills/git-autosync
rm -rf .claude/skills/git-autosync/.git
```

Then open Claude Code in the workspace and say "install git-autosync". The skill walks Claude through it: check your `.gitignore`, run the secret scan over everything that would be committed, then run the installer. Or do it yourself:

```bash
bash .claude/skills/git-autosync/scripts/install.sh
```

The installer is safe to run twice. It:

- points `core.hooksPath` at the skill's `git-hooks/` folder (the secret scan), unless your repo already has its own hooks path
- adds `.claude/state/` to `.gitignore` (the log and the throttle timestamp live there)
- adds the four hooks to `.claude/settings.json`, leaving your existing hooks alone
- adds the `merge=union` rules for append-only notes to `.gitattributes`

Hooks load on the next session.

## Checking on it

```bash
bash .claude/skills/git-autosync/scripts/git-autosync.sh status
```

Shows commits ahead and behind, uncommitted files, the hooks path, the number of union rules, any open sync alert, and the last lines of `.claude/state/autosync.log`.

## What it does not do

- **It only touches `main`, and only the main checkout.** Other branches and git worktrees are skipped on purpose. If you work on a branch, autosync does nothing until you are back on `main`.
- **It does not resolve real conflicts.** Union merges cover lists that only grow. If the same lines of any other file changed on both sides, the sync stops, tells you, and you fix it by hand (`git pull --rebase`, resolve, `git push`).
- **It commits everything your `.gitignore` allows.** `git add -A` is the whole design. A bad `.gitignore` means large files or private documents go to GitHub. Read yours before installing, and keep the repo private if the workspace holds anything personal.
- **The secret scan is a pattern list, not a guarantee.** It catches the common key formats. A password in plain prose, or a key format it does not know, gets through.
- **If `.gitignore` disappears, it stops.** Sync clients like Google Drive and Dropbox have deleted it in real workspaces. Without it, `.env` would be committed, so the script refuses to commit until the file is back.
- **macOS first.** Tested on macOS. Timestamps fall back to `stat -c %Y`, so Linux should work too.
- **Several sessions in the same folder share one sweep.** A commit can include another session's half-finished files. For a backup that is fine. For a clean history it is not.

## Settings

| Variable | Default | Meaning |
|---|---|---|
| `AUTOSYNC_THROTTLE_MIN` | `10` | minimum minutes between end-of-turn commits |

## License

MIT
