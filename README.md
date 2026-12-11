# claude-statusline

A compact status bar for [Claude Code](https://claude.ai/code) that shows model, context health, rate-limit usage, and session cost on one line.

Five states, rendered by the script itself. Color is stripped here. The thresholds that
drive it are in [Color coding](#color-coding) below.

<!-- demo:start -->
```
# typical session on a 200K window: healthy context, on pace so no meter
O4.6 200k M | 34k ██░░░░░░ | 4h1m 8% · 5d12h 21% · F 4% | 19m +$0.05 $0.67

# loaded 1M session, past the premium-pricing cliff, burning too fast
O5 1M M | 260k █████░░░ | 1h30m 46% · 4d20h 63% · F 63% · █████░░░ | 40m +$0.29 $8.40

# past the 400K retrieval line, with the bucket and the pace meter both up
O5 1M M | 412k ████████▶ | 53m 71% · 5d18h 40% · F 21% · ████░░░░ | 1h5m +$0.25 $14.20

# usage-based plan: a monthly spend cap in place of the 5h and 7d windows
O5.5 1M E | 120k ██░░░░░░ | 21d1h 53% ███░░░░░ | 5m +$0.38 $6.28

# no plan rate limits (API key, Bedrock, Vertex): the whole section is absent
S5 200k M | 18k █░░░░░░░ | 0m +$0.02 $0.04
```
<!-- demo:end -->

Sections are separated by `|`. Fields hide themselves when they aren't actionable, so the line stays short.

## What it shows

Left to right:

- **Model + window** — abbreviated model name and context-window size (`Opus 4.6 (1M context)` → `O4.6 1M`; Opus→O, Sonnet→S, Haiku→H).
- **Auth / plan letter** — `K` (ANTHROPIC_API_KEY), `M` Max, `P` Pro, `T` Team, `E` Enterprise, `A` other. Hidden when logged out with no key.
- **Location** *(conditional)* — agent name, worktree, or directory basename; shown only when it differs from the project root.
- **Context** — total tokens plus a **usage bar**. The bar fills to the first ceiling that binds — the 400K retrieval quality line or the auto-compact threshold, whichever is smaller. Past 400K it pegs full and adds a `▶` arrowhead. Colored by absolute token count (see below).
- **Session signals** *(conditional)* — `!N` in red counts self-reported slips (`[slip]` markers), `×N` in magenta counts deviations a rule-enforcing hook refused, `~N` counts final messages the punctuation-glue Stop hook flagged (yellow for one, orange from two). Each hides at zero. Both are read from a per-session counts file that the claude-config hooks write, so the segment is empty when those hooks are not installed.
- **Rate limits** *(when available)* — 5-hour and 7-day usage as `<time-to-reset> <percent>%`, separated by `·`. The 7-day limit is followed by a **bidirectional gas-pedal pace meter** (hidden when you're on pace, so it only appears when it matters): it fills **left in red** when you're burning too fast (you'll hit the cap before the window resets), and — if you opt in with `STATUSLINE_PACE_SHOW_COLD=true` — **right in blue** when you're burning too slow (you'll leave weekly budget unused, which is lost at reset). It's time-aware: a steady off-pace burn stays near-empty early (still time to correct) and only fills as it gets urgent near the reset. The cold/under-use side is off by default. Per-model weekly buckets sit after the last plan percentage present and before that meter, dot-separated from it, one field each as `<initial> <percent>%` with no bar of their own: `F 4%` is the `Current week (Fable)` row from `/usage`. Those buckets are not in the statusline payload, so they are read from Claude Code's own cached usage response in `~/.claude.json`. No network call is made. Claude Code refreshes that cache only on a successful usage fetch, and there is no background poll, so for interactive use that means running `/usage`. The field therefore carries the reading from your last `/usage` run. It hides itself an hour on, which is where Claude Code's own reader discards the block. Running `/usage` brings it back.
- **Monthly spend limit** *(usage-based plans)* — a plan billed by usage has no 5-hour or 7-day window, so Claude Code sends no rate limits at all. Its limit is a monthly spend cap, shown as `<time-to-reset> <percent>%` and followed by the same pace meter, judged over the month. The percentage starts from the same cached usage response in `~/.claude.json`. Between refreshes of that cache, the field adds what your local Claude Code sessions have spent since, and a `~` before the percentage marks that estimate (`21d1h ~54%`). Local session costs are priced at list rates, so the estimate runs slightly high, and spend outside Claude Code on this machine is not counted. Each cache refresh replaces the estimate with the real figure. The field hides once the cached reading is a day old. Each refresh a session notices is logged to `~/.claude-statusline/usage-cache-fetches.jsonl` with the estimate just before it, which measures the estimate's accuracy. The cache carries no reset time, so the window is the calendar month in UTC, which is when spend caps reset. When a 7-day window is also present, the monthly field follows it after a `·`.
- **Cost + timing** — total API request time, this round's spend (`+$`), and cumulative session cost.

## Color coding

Context is colored by **absolute token count** (retrieval quality degrades at fixed token thresholds regardless of window size), not by percentage:

| Section | Green | Yellow | Orange | Red |
|---------|-------|--------|--------|-----|
| Context tokens | < 120K | 120–250K | 250–400K¹ | ≥ 400K |

¹ On 1M-context models, orange also starts at ~200K — the long-context **premium pricing** cliff (`exceeds_200k_tokens`) — and runs through to red, so orange means "premium pricing and/or retrieval degrading." 200K-window sessions never trigger it.
| Rate limits | < 50% | 50–79% | — | ≥ 80% |

## Requirements

- [jq](https://jqlang.github.io/jq/) (`brew install jq`)
- Claude Code with statusline support

## Install

```bash
git clone https://github.com/myfitnesspal/claude-statusline.git ~/.claude-statusline
cd ~/.claude-statusline
./install.sh
```

`install.sh` symlinks `statusline.sh` to `~/.claude/statusline.sh` and prints the `statusLine` snippet to add to `~/.claude/settings.json`:

```json
{
  "statusLine": {
    "type": "command",
    "command": "bash ~/.claude/statusline.sh"
  }
}
```

### Per-round cost tracking (optional)

The `+$` field shows spend since your last prompt. To reset it on each prompt, add the `UserPromptSubmit` hook to `~/.claude/settings.json`:

```json
{
  "hooks": {
    "UserPromptSubmit": [
      {
        "hooks": [
          { "type": "command", "command": "~/.claude-statusline/round-reset.sh" }
        ]
      }
    ]
  }
}
```

Without this hook, `+$` accumulates across the whole session.

## Customization

Configure via environment variables. The cleanest place is the `env` block in `settings.json` (Claude Code injects it into the statusline subprocess — no shell-profile edits needed), scoped to whichever settings file fits (`~/.claude/settings.json` for all sessions, or a project's `.claude/settings.local.json`):

```json
{
  "env": { "STATUSLINE_PACE_WORK": "Mon-Fri 09-18" }
}
```

| Variable | Default | Effect |
|----------|---------|--------|
| `STATUSLINE_CTX_BAR_WIDTH` | 8 | Cells in the context usage bar. |
| `STATUSLINE_PACE_BAR_WIDTH` | 8 | Cells in the pace meters (7-day and monthly). |
| `STATUSLINE_PACE_TOL` | 10 | Pace-meter dead-band (percent of urgency); inside it the meter reads empty/on-pace. |
| `STATUSLINE_PACE_GAMMA` | 1.5 | Pace-meter response curve: `1` linear, higher keeps it flatter until urgent. |
| `STATUSLINE_PACE_SHOW_ON_PACE` | false | By default the pace meter is hidden when you're on pace (shows only when it has something to say). Set `true` to always render it. |
| `STATUSLINE_PACE_SHOW_COLD` | false | The cold/under-pace side ("you'll leave budget unused") is off by default, so you're only warned about burning too fast. Set `true` to also be warned about under-use. |
| `STATUSLINE_PACE_WORK` | — | Your work schedule `"<days> <start>-<end>"` local (e.g. `"Mon-Fri 09-18"`; days a range or comma list, hours 24h). The pace meter then judges "will I run dry in time?" against the last work moment before the reset instead of the reset itself — useful for a work account you only run on a schedule. It still warns if you'd run dry during work, but stops penalizing you for off-hours you won't use; and it stays correct even when the reset drifts mid-week (a reset during work hours just judges to the reset). |
| `STATUSLINE_MODEL_USAGE_MAX_AGE` | 3600 | Seconds of age on Claude Code's cached usage reading past which the per-model field hides itself. Matches Claude Code's own read cutoff. |
| `STATUSLINE_SPEND_MAX_AGE` | 86400 | Seconds of age on the cached monthly spend reading past which the monthly field hides itself. |
| `STATUSLINE_COMPACT_OVERHEAD` | 33000 | Tokens subtracted from the window to approximate the auto-compact threshold. |
| `CLAUDE_AUTOCOMPACT_PCT_OVERRIDE` | — | Claude Code's own variable (not namespaced, on purpose): if set (e.g. `75`), treats auto-compact as that percent of the window; wins over `STATUSLINE_COMPACT_OVERHEAD`. The statusline reads the same var Claude Code does. |

Colors and thresholds live at the top of `statusline.sh`:

```bash
GREEN='\033[32m'
YELLOW='\033[33m'
ORANGE='\033[38;5;208m'
RED='\033[31m'
NORMAL='\033[38;5;245m'
```

## How it works

Claude Code pipes a JSON object with session data to the script on stdin each time the statusline refreshes. The script extracts fields with a single `jq` call and prints one formatted line. Per-round cost tracking uses a `UserPromptSubmit` hook (`round-reset.sh`) that drops a marker file; the statusline resets its round baseline when it sees it.

See `SPEC.md` for the full layout, color rationale, and threshold derivations, and the [statusline docs](https://code.claude.com/docs/en/statusline) for all available JSON fields.

## License

MIT
