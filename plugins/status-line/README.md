# status-line

A rich status line for Claude Code showing:

```text
hostname | ~/path/to/dir (branch +*%) | ⚡my-session | 🤖 sonnet-4.6 | 🧠 42% | 💰 $0.08 | 💬 12 turns
```

- **Host** — machine name
- **Directory** — current working dir with `~` abbreviation
- **Git** — branch name with dirty flags (`+` staged, `*` unstaged or in conflict, `%` untracked, `?` when `git status` takes longer than a second)
- **Session name** — shown when the session has a custom title, such as one set with `/rename` (⚡)
- **Model** — short model name, with fast mode indicator (↯fast)
- **Context** — usage percentage, color-coded green → yellow → orange → red
- **Cost** — cumulative session cost in USD
- **Turns** — number of messages that you typed, with slash commands and `!` commands. Task notifications, messages of other sessions, summaries, hook texts and tool results do not count. Text that another program types into the terminal looks the same as yours and counts. Where an old session does not say who wrote a message, it counts unless its form shows that Claude Code wrote it. The first time in a very large session the number is missing for some updates, until the script has read all of it.

## Requirements

- `bash`
- `jq`
- `git` (optional, for branch display)

## Setup

After installing, run `/status-line-setup` in any Claude Code session to configure your `~/.claude/settings.json`.

## Configuration

- `CLAUDE_STATUS_LINE_CACHE_TTL_SECONDS` — how many seconds a cached git branch and dirty-flag result is reused for the same directory (default `2`; empty or non-integer values fall back to `2`).
- Cache directory — `$XDG_CACHE_HOME/claude-status-line`, falling back to `~/.cache/claude-status-line`, created owner-only. It holds the git cache and a per-transcript turn-count/session-name cache that is revalidated against the transcript file rather than the TTL. Files that are no longer used are removed after a day (git) or 30 days (transcripts). It is safe to delete.
