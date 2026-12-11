#!/usr/bin/env bash
# Claude Code Status Line
# [model] | [context] | [rate limits] | [cost]
#
# Context total colored by absolute token thresholds (retrieval quality):
#   green < 120K, yellow 120-250K, orange 250-400K, red >= 400K
#
# Requires: jq
# Requires: UserPromptSubmit hook running round-reset.sh

input=$(cat)
# Extract all fields in a single jq call (one per line)
_i=0 _f=()
while IFS= read -r _line; do _f[$((_i++))]=$_line; done < <(echo "$input" | jq -r '
	(.context_window.current_usage) as $u |
	(.session_id // "default"),
	(.model.display_name // ""),
	(.workspace.current_dir // .cwd // ""),
	(.workspace.project_dir // ""),
	(.agent.name // ""),
	(.worktree.name // ""),
	(.rate_limits.five_hour.used_percentage // "" | if type == "number" then floor else . end),
	(.rate_limits.five_hour.resets_at // ""),
	(.rate_limits.seven_day.used_percentage // "" | if type == "number" then floor else . end),
	(.rate_limits.seven_day.resets_at // ""),
	(.cost.total_cost_usd // 0),
	(($u.input_tokens // 0) + ($u.cache_creation_input_tokens // 0) + ($u.cache_read_input_tokens // 0)),
	(.context_window.context_window_size // 0),
	(.cost.total_api_duration_ms // 0),
	(.exceeds_200k_tokens // false),
	(.cost.total_duration_ms // 0 | floor)
')
session_id=${_f[0]}  model=${_f[1]}  cwd=${_f[2]}  project_dir=${_f[3]}
agent_name=${_f[4]}  worktree_name=${_f[5]}
limit_5h=${_f[6]}  limit_5h_reset=${_f[7]}  limit_7d=${_f[8]}  limit_7d_reset=${_f[9]}
cost=${_f[10]}  ctx_tokens=${_f[11]}  ctx_max=${_f[12]}  api_ms=${_f[13]}
exceeds_200k=${_f[14]}  session_ms=${_f[15]}
STATE_FILE="/tmp/claude-statusline-${session_id}"
NEWROUND_FILE="/tmp/claude-statusline-newround-${session_id}"

# Auto-compact threshold: the token count that triggers compaction.
# CLAUDE_AUTOCOMPACT_PCT_OVERRIDE is Claude Code's OWN variable (do NOT namespace it):
# reading the same var Claude Code uses keeps the bar in sync with the real override.
# If set (e.g. 85), use it as the threshold percentage. Otherwise approximate:
# contextWindow - STATUSLINE_COMPACT_OVERHEAD (default 33000).
if [ -n "${CLAUDE_AUTOCOMPACT_PCT_OVERRIDE:-}" ]; then
	compact_threshold=$((ctx_max * CLAUDE_AUTOCOMPACT_PCT_OVERRIDE / 100))
else
	compact_overhead=${STATUSLINE_COMPACT_OVERHEAD:-33000}
	compact_threshold=$((ctx_max - compact_overhead))
fi
[ "$compact_threshold" -le 0 ] && compact_threshold=1


# Colors
GREEN='\033[32m'
YELLOW='\033[33m'
ORANGE='\033[38;5;208m'
RED='\033[31m'
MAGENTA='\033[35m'
COLD='\033[38;5;33m'   # under-pace (cool blue, legible on light and dark)
NORMAL='\033[38;5;245m'
RESET='\033[0m'

# Bar widths, in cells. Two kinds of bar use them: the context usage bar and the
# pace meters (7d and monthly). Independent knobs (env-overridable) so either can be tuned
# alone; set them equal for a matched look.
STATUSLINE_CTX_BAR_WIDTH="${STATUSLINE_CTX_BAR_WIDTH:-8}"
STATUSLINE_PACE_BAR_WIDTH="${STATUSLINE_PACE_BAR_WIDTH:-8}"
# Pace meter tuning. STATUSLINE_PACE_TOL is the on-pace dead-band as a percent of urgency
# (0-100): urgency below it reads empty/on-pace. STATUSLINE_PACE_GAMMA shapes the response above
# the band — 1 = linear, 1.5 (default) / 2 / 3 keep the low end flatter,
# ramping up only as correcting gets urgent.
STATUSLINE_PACE_TOL="${STATUSLINE_PACE_TOL:-10}"
STATUSLINE_PACE_GAMMA="${STATUSLINE_PACE_GAMMA:-1.5}"

# Per-model weekly usage buckets (the rows /usage shows as "Current week (Fable)").
# The statusline payload carries no per-model window, but Claude Code caches the
# whole usage response in ~/.claude.json as cachedUsageUtilization, so the buckets
# are already on disk. It refreshes that block only when a usage fetch succeeds,
# which happens on /usage and on an SDK get_usage request. There is no background
# poll. See SPEC.md.
#
# The cutoff is Claude Code's own, read out of its binary rather than chosen here,
# because it is the writer and its reader defines what the block means. Past wen
# (3600000) its own reader returns null, so a block older than an hour is one
# Claude Code itself discards, and this field hides rather than showing it.
STATUSLINE_MODEL_USAGE_MAX_AGE="${STATUSLINE_MODEL_USAGE_MAX_AGE:-3600}"

# The monthly spend field keeps a cached reading for a day, not an hour. A monthly
# figure hours old still paces correctly, and the local estimate below covers what
# was spent since. Claude Code refreshes the block on its own at some session starts.
STATUSLINE_SPEND_MAX_AGE="${STATUSLINE_SPEND_MAX_AGE:-86400}"
# One ledger file per session: "<fetch epoch> <baseline cost> <latest cost>
# <updated epoch> <cached used $>". Each session writes only its own file.
SPEND_LEDGER_DIR="$HOME/.claude-statusline/spend"
# One line per cache refresh a session noticed: the real figure and the estimate
# just before it, so the estimate's accuracy and the refresh rate can be measured.
SPEND_FETCH_LOG="$HOME/.claude-statusline/usage-cache-fetches.jsonl"

# Build a bar string: `filled` solid cells (█) out of `width`, the rest empty (░).
bar_of() {
	local filled=$1 width=$2 out="" i=0
	while [ "$i" -lt "$width" ]; do
		if [ "$i" -lt "$filled" ]; then out="${out}█"; else out="${out}░"; fi
		i=$((i + 1))
	done
	printf '%s' "$out"
}

# Integer square root (Newton's method).
_isqrt() {
	local n=$1 x y
	[ "$n" -lt 2 ] && { printf '%s' "$n"; return; }
	x=$n; y=$(( (x + 1) / 2 ))
	while [ "$y" -lt "$x" ]; do x=$y; y=$(( (x + n / x) / 2 )); done
	printf '%s' "$x"
}

# Apply STATUSLINE_PACE_GAMMA to a permille value (0-1000). Presets: 1 linear, 1.5 (default,
# flatter low end via x^1.5 = x*sqrt(x)), 2 (x^2), 3 (x^3). Unknown -> linear.
pace_shape() {
	local x=$1 s
	case "$STATUSLINE_PACE_GAMMA" in
		1|1.0) printf '%s' "$x" ;;
		1.5)   s=$(_isqrt $(( x * 1000 ))); printf '%s' "$(( x * s / 1000 ))" ;;
		2|2.0) printf '%s' "$(( x * x / 1000 ))" ;;
		3|3.0) printf '%s' "$(( x * x / 1000 * x / 1000 ))" ;;
		*)     printf '%s' "$x" ;;
	esac
}

# Human-friendly token formatting (1234 -> 1.2k, 200000 -> 200k, 1000000 -> 1M)
fmt_tokens() {
	local n=$1
	if [ "$n" -ge 1000000 ]; then
		local major=$((n / 1000000)) minor=$(( (n % 1000000) / 100000 ))
		if [ "$minor" -eq 0 ]; then printf '%sM' "$major"
		else printf '%s.%sM' "$major" "$minor"; fi
	elif [ "$n" -ge 1000 ]; then
		local major=$((n / 1000)) minor=$(( (n % 1000) / 100 ))
		if [ "$minor" -eq 0 ] || [ "$major" -ge 100 ]; then printf '%sk' "$major"
		else printf '%s.%sk' "$major" "$minor"; fi
	else
		printf '%s' "$n"
	fi
}

# State format v6: version|round_start_cost. Only the per-round cost baseline is
# persisted now. round_start_cost is field 2 of every prior format, so all legacy
# state files (v2-v5) still yield it on read; their extra fields are ignored.
round_start_cost=$cost
if [ -f "$STATE_FILE" ]; then
	IFS='|' read -r _ver _rsc _rest < "$STATE_FILE"
	case "$_ver" in
		6|5|4|3|2) round_start_cost=$_rsc ;;
	esac
fi
now=$(date +%s)

# New round = a fresh human turn (UserPromptSubmit hook): reset the round cost baseline.
if [ -f "$NEWROUND_FILE" ]; then
	round_start_cost=$cost
	rm -f "$NEWROUND_FILE"
fi

# Save state
echo "6|${round_start_cost}" > "$STATE_FILE"

# Usage snapshot for programmatic reads (agent self-throttling). Authoritative rate-limit
# fields come straight from Claude Code's statusline input; persisted here each render so a
# Bash poll can read live 5h/7d usage % + reset times. Written to a stable, session-scoped path.
# Also APPENDED (tagged with session_id) to a persistent history so account-wide cost can be
# reconstructed across concurrent sessions = Sum of each session's latest cost -> a
# contamination-free budget fit (see fit-budget.py). cost_usd is PER-SESSION; the % are account-wide.
usage_json=$(printf '{"five_hour_pct":%s,"five_hour_reset":"%s","seven_day_pct":%s,"seven_day_reset":"%s","cost_usd":%s,"ctx_tokens":%s,"ts":%s,"session_id":"%s"}' \
	"${limit_5h:-null}" "${limit_5h_reset}" "${limit_7d:-null}" "${limit_7d_reset}" "${cost:-0}" "${ctx_tokens:-0}" "${now}" "${session_id}")
# Both writes are best-effort: a snapshot is not worth a broken status line. The
# 2>/dev/null goes on a BRACE GROUP, not on printf — a redirection that fails
# (missing directory, unwritable path) is reported by the shell, not by printf, so
# suppressing printf's stderr left the shell's error on the terminal. The history
# directory belongs to this statusline and nothing else creates it, so create it
# here: without the mkdir, every append on a fresh machine failed and fit-budget.py
# had nothing to read.
USAGE_HISTORY_DIR="$HOME/.claude-statusline"
{ mkdir -p "$USAGE_HISTORY_DIR"; } 2>/dev/null || true
{ printf '%s\n' "$usage_json" > "/tmp/claude-usage-${session_id}.json"; } 2>/dev/null || true
{ printf '%s\n' "$usage_json" >> "$USAGE_HISTORY_DIR/usage-history.jsonl"; } 2>/dev/null || true

# Color for total context: absolute token thresholds (retrieval quality), plus the
# long-context pricing cliff. Orange normally marks retrieval degradation (>=250K),
# but Claude Code's exceeds_200k_tokens flag (premium long-context pricing kicks in
# above 200K on 1M-context models) starts orange earlier, at the cliff, and it runs
# through to the red retrieval catastrophe (>=400K). The flag can't be true on a
# 200K-window session (context can't exceed the window), so those are unaffected.
usable_cap=$((compact_threshold < 400000 ? compact_threshold : 400000))
compact_pct=$((ctx_tokens * 100 / usable_cap))
if [ "$ctx_tokens" -ge 400000 ]; then
	ctx_color="$RED"
elif [ "$exceeds_200k" = "true" ] || [ "$ctx_tokens" -ge 250000 ]; then
	ctx_color="$ORANGE"
elif [ "$ctx_tokens" -ge 120000 ]; then
	ctx_color="$YELLOW"
else
	ctx_color="$GREEN"
fi

# Context usage bar: fill = ctx_tokens / usable_cap, so a full bar is the
# min(compact_threshold, 400000) ceiling. Fill inherits ctx_color (absolute token
# thresholds). Overflow marker: a ▶ arrowhead fused to the bar (adds one cell,
# reading as the bar continuing off-scale), shown only in the red retrieval zone
# (>= 400K) and strictly past the ceiling. On a small window the ceiling is the
# compact threshold (< 400K, unreachable-red), so the bar just pegs full with no
# marker — auto-compact self-heals, so it needs no alarm glyph.
ctx_filled=$(( (compact_pct * STATUSLINE_CTX_BAR_WIDTH + 50) / 100 ))
[ "$ctx_filled" -gt "$STATUSLINE_CTX_BAR_WIDTH" ] && ctx_filled=$STATUSLINE_CTX_BAR_WIDTH
ctx_bar=$(bar_of "$ctx_filled" "$STATUSLINE_CTX_BAR_WIDTH")
if [ "$ctx_tokens" -ge 400000 ] && [ "$ctx_tokens" -gt "$usable_cap" ]; then
	ctx_bar="${ctx_bar}▶"
fi

# Format duration from seconds (e.g. 3661 -> "1h1m", 90 -> "1m", 86400 -> "1d")
fmt_duration() {
	local secs=$1
	if [ "$secs" -le 0 ]; then
		printf '<1m'
		return
	fi
	local days=$((secs / 86400))
	local hours=$(( (secs % 86400) / 3600 ))
	local mins=$(( (secs % 3600) / 60 ))
	if [ "$days" -gt 0 ]; then
		printf '%dd%dh' "$days" "$hours"
	elif [ "$hours" -gt 0 ]; then
		printf '%dh%dm' "$hours" "$mins"
	else
		printf '%dm' "$mins"
	fi
}

# Format rate limits with color coding and time remaining
fmt_limit() {
	local pct=$1
	local reset_ts=$2
	local marker=${3:-}
	if [ -z "$pct" ]; then
		return
	fi
	local color="$NORMAL"
	if [ "$pct" -ge 80 ]; then
		color="$RED"
	elif [ "$pct" -ge 50 ]; then
		color="$YELLOW"
	fi
	local label=""
	if [ -n "$reset_ts" ]; then
		local now
		now=$(date +%s)
		local remaining=$((reset_ts - now))
		label=$(fmt_duration "$remaining")
	else
		label="?"
	fi
	printf '%b%s %s%s%%%b' "$color" "$label" "$marker" "$pct" "$NORMAL"
}

# ~/.claude.json is read ONCE per render, because two fields live in it and the
# file is ~200KB of JSON: the OAuth account's organization type (the auth letter)
# and Claude Code's cached usage response (the per-model weekly buckets and the
# monthly spend percentage). One jq pass emits them, tagged by line, rather than
# parsing the file twice.
#
# STATUSLINE_JSON_PATH overrides the location (tests point it at fixtures).
#
# The cached usage block records which account it describes. After an account
# switch it describes someone else's usage, so a uuid mismatch drops it rather
# than rendering another account's numbers.
#
# THE MODEL NAME IS SERVER-SUPPLIED DATA ON A LINE-TAGGED CHANNEL. Three different
# facts ride this one newline-delimited stream, so a newline inside a name would
# start a line the loop below reads as another tag: a name of
# "Fable\norg:claude_enterprise" rewrote the auth letter, and one carrying
# "\nfetched:<recent>" forged the cache timestamp and defeated the staleness
# cutoff. jq therefore reduces the name to a single uppercase alphanumeric
# initial before it ever reaches the channel. That is all the renderer uses, and
# no newline, tab, colon or escape byte can survive it, which removes the class
# rather than patching the instance.
#
# The percentage is emitted as a non-numeric sentinel when it is not a number, so
# the loop's existing numeric guard drops the bucket. Defaulting it to 0 instead
# would print "F 0%", inventing the most reassuring possible value for a number
# you throttle against.
claude_json="${STATUSLINE_JSON_PATH:-$HOME/.claude.json}"
cj_org="" cj_fetched=0 cj_buckets="" cj_spend="" cj_spend_used="" cj_spend_limit=""
if [ -f "$claude_json" ]; then
	while IFS= read -r _line; do
		case "$_line" in
			org:*)     cj_org=${_line#org:} ;;
			fetched:*) cj_fetched=${_line#fetched:} ;;
			bucket:*)  cj_buckets="${cj_buckets}${_line#bucket:}"$'\n' ;;
			spend:*)   cj_spend=${_line#spend:} ;;
			spendamt:*) read -r cj_spend_used cj_spend_limit <<< "${_line#spendamt:}" ;;
		esac
	done < <(jq -r '
		(.cachedUsageUtilization // {}) as $u |
		(($u.accountUuid // "") == (.oauthAccount.accountUuid // "\u0000")) as $mine |
		(if .oauthAccount then "org:" + (.oauthAccount.organizationType // "unknown") else "org:" end),
		("fetched:" + (if $mine then (($u.fetchedAtMs // 0) / 1000 | floor) else 0 end | tostring)),
		(if $mine and ($u.utilization.spend.enabled == true) then
			"spend:" + ($u.utilization.spend.percent | if type == "number" then floor | tostring else "x" end)
		 else empty end),
		(if $mine and ($u.utilization.spend.enabled == true) then
			$u.utilization.spend as $s
			| select(([$s.used.amount_minor, $s.limit.amount_minor, $s.used.exponent, $s.limit.exponent]
				| map(type) | unique) == ["number"] and $s.limit.amount_minor > 0)
			| "spendamt:" + ($s.used.amount_minor / pow(10; $s.used.exponent) | tostring)
				+ " " + ($s.limit.amount_minor / pow(10; $s.limit.exponent) | tostring)
		 else empty end),
		(if $mine then
			$u.utilization.limits[]?
			| select(.kind == "weekly_scoped")
			| select((.scope.model.display_name | type) == "string")
			| "bucket:"
				+ ((.scope.model.display_name | gsub("[^A-Za-z0-9]"; "") | ascii_upcase)[0:1])
				+ "\t"
				+ (if (.percent | type) == "number" then (.percent | floor | tostring) else "x" end)
		 else empty end)
	' "$claude_json" 2>/dev/null)
fi

# Auth/plan mode letter, shown after the model. K = ANTHROPIC_API_KEY in env
# (pay-per-token API billing). Otherwise the letter reflects the OAuth account's
# organizationType: M = Max, P = Pro, T = Team, E = Enterprise. A = any other
# non-empty org type (unknown/fallback). Hidden when logged out with no key.
# The env var wins because Claude Code prefers an approved ANTHROPIC_API_KEY
# over the stored OAuth login.
auth_letter=""
if [ -n "${ANTHROPIC_API_KEY:-}" ]; then
	auth_letter="K"
else
	case "$cj_org" in
		claude_max) auth_letter="M" ;;
		claude_pro) auth_letter="P" ;;
		claude_team) auth_letter="T" ;;
		claude_enterprise) auth_letter="E" ;;
		"") auth_letter="" ;;
		*) auth_letter="A" ;;
	esac
fi

# Day name (mon/tue/.../sun, case/prefix-insensitive) -> 1..7 (Mon=1), 0 if invalid.
_pace_dow() {
	case "$(printf '%s' "$1" | tr 'A-Z' 'a-z')" in
		mon*) echo 1 ;; tue*) echo 2 ;; wed*) echo 3 ;; thu*) echo 4 ;;
		fri*) echo 5 ;; sat*) echo 6 ;; sun*) echo 7 ;; *) echo 0 ;;
	esac
}

# Effective pace horizon: the latest work-active instant at or before the reset, per
# STATUSLINE_PACE_WORK ("<days> <start>-<end>" local 24h, e.g. "Mon-Fri 09-18"; days a range
# like Mon-Fri or a comma list like Mon,Wed,Fri; hours HH or HH:MM). Echoes that
# epoch; echoes nothing and returns 1 if STATUSLINE_PACE_WORK is unset or malformed. $1 = now
# epoch, $2 = reset epoch. Wall-clock components are derived from the epoch plus the
# current `date +%z` offset — pure arithmetic, portable, DST-approximate (offset
# sampled once). If the reset falls inside work hours the horizon IS the reset (you
# work right up to it); if it falls in off-hours the horizon is the preceding
# work-end, so the meter later hides once that work-end is behind you.
pace_horizon() {
	local now=$1 reset=$2 spec days_spec hours_spec start_spec end_spec
	spec="${STATUSLINE_PACE_WORK:-}"
	[ -z "$spec" ] && return 1
	days_spec="${spec%% *}"
	hours_spec="${spec#* }"; hours_spec="${hours_spec// /}"
	[ "$hours_spec" = "$spec" ] && return 1        # no space between days and hours
	case "$hours_spec" in *-*) : ;; *) return 1 ;; esac
	start_spec="${hours_spec%%-*}"; end_spec="${hours_spec##*-}"
	local sh sm eh em start_secs end_secs
	case "$start_spec" in *:*) sh="${start_spec%%:*}"; sm="${start_spec##*:}" ;; *) sh="$start_spec"; sm=0 ;; esac
	case "$end_spec"   in *:*) eh="${end_spec%%:*}";   em="${end_spec##*:}"   ;; *) eh="$end_spec";   em=0 ;; esac
	case "${sh}${sm}${eh}${em}" in ''|*[!0-9]*) return 1 ;; esac
	start_secs=$(( 10#$sh * 3600 + 10#$sm * 60 ))
	end_secs=$(( 10#$eh * 3600 + 10#$em * 60 ))
	{ [ "$start_secs" -ge "$end_secs" ] || [ "$end_secs" -gt 86400 ]; } && return 1

	# Build a work-day membership string " d d ... " from a range or comma list.
	local work_dows=" " a b n part IFS
	case "$days_spec" in
		*-*)
			a=$(_pace_dow "${days_spec%%-*}"); b=$(_pace_dow "${days_spec##*-}")
			{ [ "$a" = 0 ] || [ "$b" = 0 ]; } && return 1
			n=$a
			while : ; do work_dows="${work_dows}${n} "; [ "$n" = "$b" ] && break; n=$(( n % 7 + 1 )); done ;;
		*,*)
			IFS=,
			for part in $days_spec; do
				n=$(_pace_dow "$part"); [ "$n" = 0 ] && return 1
				work_dows="${work_dows}${n} "
			done ;;
		*)
			a=$(_pace_dow "$days_spec"); [ "$a" = 0 ] && return 1
			work_dows="${work_dows}${a} " ;;
	esac

	# tz offset (seconds) from date +%z (+HHMM / -HHMM), applied to reach local time.
	local z sign zh zm off
	z=$(date +%z); sign="${z%"${z#?}"}"; zh="${z:1:2}"; zm="${z:3:2}"
	off=$(( 10#$zh * 3600 + 10#$zm * 60 )); [ "$sign" = "-" ] && off=$(( -off ))

	# Local components of the reset.
	local rl rdow rsecs rmid
	rl=$(( reset + off ))
	rdow=$(( (rl / 86400 + 3) % 7 + 1 ))
	rsecs=$(( rl - (rl / 86400) * 86400 ))
	rmid=$(( reset - rsecs ))                        # epoch of the reset's local midnight

	# Reset itself inside work hours -> you work up to it -> horizon = reset.
	case "$work_dows" in *" $rdow "*)
		if [ "$rsecs" -ge "$start_secs" ] && [ "$rsecs" -lt "$end_secs" ]; then
			printf '%s' "$reset"; return 0
		fi ;;
	esac

	# Otherwise the latest work-end at or before the reset.
	local k dm dow cand
	k=0
	while [ "$k" -le 7 ]; do
		dm=$(( rmid - k * 86400 ))
		dow=$(( ((dm + off) / 86400 + 3) % 7 + 1 ))
		cand=$(( dm + end_secs ))
		case "$work_dows" in *" $dow "*)
			[ "$cand" -le "$reset" ] && { printf '%s' "$cand"; return 0; } ;;
		esac
		k=$(( k + 1 ))
	done
	return 1
}

# Pace meter, appended to the 7d limit and to the monthly spend limit. $3 is the
# window length in seconds (default 7 days). A bidirectional gas-pedal gauge around
# the cruise rate that would land you at exactly 100% used at the horizon. It shows
# how far your foot is from cruise, WEIGHTED BY HOW LITTLE TIME IS LEFT to move it:
#   wall = seconds until you'd hit 100% at your current average rate
#   r    = time-to-horizon / wall        (r=1 on pace; >1 too hot; <1 too cold)
# HOT (r > 1, pressing harder than cruise -> you'd wall before the horizon) fills from
# the LEFT and escalates yellow -> orange -> red. COLD (r < 1, pressing softer -> you'd
# reach the horizon with budget unused, lost at reset) fills from the RIGHT in blue and
# never escalates (a milder, cliff-free cost). The fill is URGENCY = how little slack
# is left, so it stays near-empty early (plenty of time to correct) and rises as the horizon
# nears — a steady off-pace burn is near-empty most of the week, filling only when
# scaling back (hot) or flooring it (cold) is actually urgent. STATUSLINE_PACE_TOL is the on-pace
# dead-band; STATUSLINE_PACE_GAMMA shapes how flat the low end stays. No overflow marker (a full
# hot bar already means back off hard). Hidden the first ~8h.
#
# The horizon is the reset by default. Set STATUSLINE_PACE_WORK ("<days> <start>-<end>" local,
# e.g. "Mon-Fri 09-18") to judge pace against your work schedule instead: the burn
# rate is still measured over the real elapsed window, but "do I run dry in time?" is
# asked against the last work-active instant at or before the reset (see pace_horizon).
# Unlike a fixed weekday deadline this stays correct when the reset drifts mid-week —
# a reset during work hours simply yields the reset itself. Once that work moment is
# behind you (coasting to the reset), the meter hides. STATUSLINE_PACE_HORIZON_TS is an
# absolute-epoch override of the computed horizon (advanced / tests).
fmt_pace() {
	local pct=$1
	local reset_ts=$2
	local window=${3:-604800}
	[ -z "$pct" ] && return
	[ -z "$reset_ts" ] && return
	[ "$pct" -le 0 ] && return
	local now remaining_reset elapsed horizon h remaining wall hot u tolp e cells w color
	now=$(date +%s)
	remaining_reset=$((reset_ts - now))
	[ "$remaining_reset" -le 0 ] && return
	[ "$remaining_reset" -gt "$window" ] && remaining_reset=$window
	elapsed=$((window - remaining_reset))
	[ "$elapsed" -lt $((window / 20)) ] && return   # <~8.4h in: not enough to extrapolate

	# Effective horizon: the work-schedule horizon if set, else the reset; capped at
	# the reset. A horizon at or before now means the last work moment is behind you
	# (coasting to the reset) -> hide.
	horizon=$reset_ts
	if [ -n "${STATUSLINE_PACE_HORIZON_TS:-}" ]; then
		horizon=$STATUSLINE_PACE_HORIZON_TS
	elif [ -n "${STATUSLINE_PACE_WORK:-}" ]; then
		h=$(pace_horizon "$now" "$reset_ts") && [ -n "$h" ] && horizon=$h
	fi
	[ "$horizon" -gt "$reset_ts" ] && horizon=$reset_ts
	remaining=$((horizon - now))
	[ "$remaining" -le 0 ] && return

	# Gas-pedal urgency (permille). wall = time to hit 100% at the current rate; the
	# side is hot when you'd hit it before the horizon, cold when after. Urgency is the
	# fraction of the near-horizon slack you've used up, so it climbs toward the horizon.
	w=$STATUSLINE_PACE_BAR_WIDTH
	wall=$(( (100 - pct) * elapsed / pct ))
	if [ "$remaining" -gt "$wall" ]; then
		hot=1; u=$(( (remaining - wall) * 1000 / remaining ))
	else
		hot=0; u=$(( (wall - remaining) * 1000 / wall ))
	fi

	# Dead-band, then gamma-shape the remainder into bar cells.
	tolp=$(( STATUSLINE_PACE_TOL * 10 ))
	if [ "$u" -le "$tolp" ]; then
		cells=0
	else
		e=$(( (u - tolp) * 1000 / (1000 - tolp) ))
		e=$(pace_shape "$e")
		cells=$(( (e * w + 500) / 1000 )); [ "$cells" -gt "$w" ] && cells=$w
	fi

	if [ "$cells" -eq 0 ]; then
		# On pace (within tolerance). Hidden by default so the meter only appears
		# when it's saying something; set STATUSLINE_PACE_SHOW_ON_PACE=true to show the
		# empty neutral bar instead.
		[ "${STATUSLINE_PACE_SHOW_ON_PACE:-false}" = "true" ] && printf ' %b%b' "${NORMAL}$(bar_of 0 "$w")" "$NORMAL"
	elif [ "$hot" -eq 1 ]; then
		# Too hot: fills from the left, yellow -> orange -> red by magnitude.
		color="$YELLOW"; [ "$cells" -ge 3 ] && color="$ORANGE"; [ "$cells" -ge 6 ] && color="$RED"
		printf ' %b%b' "${color}$(bar_of "$cells" "$cells")${NORMAL}$(bar_of 0 $(( w - cells )))" "$NORMAL"
	else
		# Too cold (under-pace, leaving budget unused): OFF by default — not everyone
		# wants to be nagged about under-use. STATUSLINE_PACE_SHOW_COLD=true opts in;
		# then it fills from the right in blue (never escalates).
		[ "${STATUSLINE_PACE_SHOW_COLD:-false}" = "true" ] && printf ' %b%b' "${NORMAL}$(bar_of 0 $(( w - cells )))${COLD}$(bar_of "$cells" "$cells")" "$NORMAL"
	fi
}

# Per-model weekly usage: one field per model-scoped bucket, carrying the model's
# initial and its weekly percentage. No bar and no reset time. The bucket shares the
# 7d window's reset, which the field to its left already shows, and it renders
# between that number and the 7d pace meter so the meter keeps the section's right
# edge.
#
# Staleness needs handling here, because the cache can be an hour behind and this
# number is one you throttle against.
#
# Past STATUSLINE_MODEL_USAGE_MAX_AGE the field is hidden. That threshold is Claude
# Code's own wen: its reader discards the block there, so showing it would mean
# displaying a number the writer itself rejects.
#
# Inside that cutoff the field is the number alone. An age stamp rode along for a
# while, as "F 21% 12m", and was dropped: the cache is refreshed by the same /usage
# run the reader just made, so the age was within a few minutes of current almost
# every time it appeared, and it spent a cell saying so. The cutoff is what keeps a
# genuinely stale number off the line, and it does that whether or not an age is
# printed beside it.
# $1 = the cutoff in seconds (default the per-model one).
cached_usage_is_fresh() {
	local max_age=${1:-$STATUSLINE_MODEL_USAGE_MAX_AGE}
	case "$cj_fetched" in ''|*[!0-9]*) return 1 ;; esac
	[ "$cj_fetched" -le 0 ] && return 1
	local age=$((now - cj_fetched))
	# A stamp in the future is not trustworthy. Without this, clock skew makes the
	# cutoff comparison below false and buys the reads-as-current outcome that
	# cutoff exists to prevent.
	[ "$age" -lt 0 ] && return 1
	[ "$age" -le "$max_age" ]
}

fmt_model_usage() {
	# An early-out, not the guard: with no buckets the loop below reads one empty line
	# and skips it on the empty-name check, so removing this line changes nothing.
	[ -n "$cj_buckets" ] || return
	cached_usage_is_fresh || return
	local initial pct color
	# The first field is already a single uppercase alphanumeric character, produced
	# by jq above; the second is a floored integer or the "x" sentinel. Both guards
	# below are what turn a malformed value into an absent field rather than a
	# confident wrong one.
	while IFS=$'\t' read -r initial pct; do
		[ -z "$initial" ] && continue
		case "$pct" in ''|*[!0-9]*) continue ;; esac
		color="$NORMAL"
		[ "$pct" -ge 50 ] && color="$YELLOW"
		[ "$pct" -ge 80 ] && color="$RED"
		printf ' · %b%s %s%%%b' "$color" "$initial" "$pct" "$NORMAL"
	done <<< "$cj_buckets"
}

# Days since 1970-01-01 for a proleptic Gregorian date. Pure arithmetic, so it runs
# the same under BSD and GNU date. Howard Hinnant's days_from_civil, for years >= 0.
# Example: days_from_civil 2026 12 1 -> 20788.
days_from_civil() {
	local y=$1 m=$2 d=$3 era yoe doy doe
	[ "$m" -le 2 ] && y=$((y - 1))
	era=$((y / 400)); yoe=$((y - era * 400))
	if [ "$m" -gt 2 ]; then doy=$(( (153 * (m - 3) + 2) / 5 + d - 1 ))
	else doy=$(( (153 * (m + 9) + 2) / 5 + d - 1 )); fi
	doe=$((yoe * 365 + yoe / 4 - yoe / 100 + doy))
	echo $((era * 146097 + doe - 719468))
}

# The spend cap's window as "<start> <end>" epochs: the current calendar month in
# UTC. Caps reset on the 1st; the cached usage block carries no reset time, so the
# window is derived from the calendar. STATUSLINE_MONTH_BOUNDS overrides it (tests).
month_bounds() {
	if [ -n "${STATUSLINE_MONTH_BOUNDS:-}" ]; then
		printf '%s' "$STATUSLINE_MONTH_BOUNDS"
		return
	fi
	local ym y m ny nm
	ym=$(date -u +'%Y %m'); y=${ym% *}; m=$((10#${ym#* }))
	ny=$y; nm=$((m + 1)); [ "$nm" -gt 12 ] && { nm=1; ny=$((y + 1)); }
	printf '%s %s' $(( $(days_from_civil "$y" "$m" 1) * 86400 )) $(( $(days_from_civil "$ny" "$nm" 1) * 86400 ))
}

# Monthly spend limit: time to reset and percentage, colored like the other limits,
# then the pace meter judged over the month. The reading is Claude Code's cached
# usage block, so it takes the same staleness cutoff and account guard as the
# per-model buckets. A non-numeric percent arrives as the "x" sentinel and hides
# the field rather than rendering 0%.
fmt_month_limit() {
	case "$cj_spend" in ''|*[!0-9]*) return ;; esac
	cached_usage_is_fresh "$STATUSLINE_SPEND_MAX_AGE" || return
	local bounds start end pct=$cj_spend marker="" est
	bounds=$(month_bounds); start=${bounds% *}; end=${bounds#* }
	# A reading fetched before this month began is last month's spend.
	[ "$cj_fetched" -lt "$start" ] && return
	if [ -n "$cj_spend_used" ] && [ -n "$cj_spend_limit" ]; then
		spend_ledger_update
		est=$(spend_estimate "$cj_fetched" "$cj_spend_used")
		pct=${est% *}; [ "${est#* }" = "1" ] && marker="~"
	fi
	printf '%s%s' "$(fmt_limit "$pct" "$end" "$marker")" "$(fmt_pace "$pct" "$end" $((end - start)))"
}

# $1 = fetch epoch. Prints the dollars every session has spent since that fetch,
# from the ledger files measured against it. A file from another fetch is skipped:
# its spend is already inside a newer reading, or belongs to an older one.
spend_ledger_sum() {
	local files=("$SPEND_LEDGER_DIR"/*)
	[ -e "${files[0]}" ] || { printf '0'; return; }
	awk -v a="$1" '$1 == a && $3 > $2 { s += $3 - $2 } END { printf "%.4f", s + 0 }' "${files[@]}" 2>/dev/null
}

# $1 = fetch epoch, $2 = cached used dollars at that fetch. Prints "<pct> <1|0>":
# the estimated percentage of the cap, floored, and whether local spend was added.
spend_estimate() {
	awk -v u="$2" -v d="$(spend_ledger_sum "$1")" -v l="$cj_spend_limit" \
		'BEGIN { printf "%d %d", int((u + d) * 100 / l), (d >= 0.005) }'
}

# Writes this session's ledger file. A session with no file counts from $0 when it
# started after the fetch (a new session's cost starts at zero), and from its
# current cost when it started before (that spend is inside the cached reading). A file measured from an older fetch rebaselines
# to the current cost, because the new reading already holds what was spent, and
# logs the refresh. A cost below its baseline (a reset) counts from zero again.
spend_ledger_update() {
	local own="$SPEND_LEDGER_DIR/$session_id" old_anchor="" base="" latest="" upd="" old_used="" baseline=0
	case "$session_id" in ''|*/*) return ;; esac
	{ mkdir -p "$SPEND_LEDGER_DIR"; } 2>/dev/null || return
	[ -r "$own" ] && read -r old_anchor base latest upd old_used < "$own"
	if [ "$old_anchor" = "$cj_fetched" ]; then
		baseline=$base
		awk -v c="$cost" -v b="$base" 'BEGIN { exit !(c < b) }' && baseline=0
	elif [ -n "$old_anchor" ]; then
		spend_log_refresh "$old_anchor" "$old_used"
		baseline=$cost
	elif [ $(( now - ${session_ms:-0} / 1000 )) -lt "$cj_fetched" ]; then
		baseline=$cost
	fi
	# The temporary is dot-prefixed so the ledger glob never lists it: a sum that
	# listed it and then lost it to the rename made awk abort and drop the estimate.
	local tmp="$SPEND_LEDGER_DIR/.tmp.$session_id.$$"
	{ printf '%s %s %s %s %s\n' "$cj_fetched" "$baseline" "$cost" "$now" "$cj_spend_used" > "$tmp" \
		&& mv -f "$tmp" "$own"; } 2>/dev/null
}

# $1 = the fetch this session was measured from, $2 = the used dollars then.
# Appends one line for the refresh, unless another session already moved to it
# (that session logged it). Prunes ledger files untouched for a week.
spend_log_refresh() {
	local files=("$SPEND_LEDGER_DIR"/*) before
	[ -n "$2" ] || return
	awk -v a="$cj_fetched" '$1 == a { found = 1 } END { exit !found }' "${files[@]}" 2>/dev/null && return
	before=$(spend_estimate "$1" "$2"); before=${before% *}
	{ printf '{"fetched":%s,"seen":%s,"session":"%s","previous_fetched":%s,"used_usd":%s,"limit_usd":%s,"estimate_before_pct":%s}\n' \
		"$cj_fetched" "$now" "$session_id" "$1" "$cj_spend_used" "$cj_spend_limit" "$before" >> "$SPEND_FETCH_LOG"; } 2>/dev/null
	find "$SPEND_LEDGER_DIR" -type f -mtime +7 -delete 2>/dev/null
}

# Shorten model name, append context size (e.g. "Opus 4.6 (1M context)" -> "O4.6·1M")
short_model="${model%% (*}"
short_model="${short_model/Opus /O}"
short_model="${short_model/Sonnet /S}"
short_model="${short_model/Haiku /H}"
short_model="${short_model} $(fmt_tokens "$ctx_max")"

# Show dir/agent/worktree only when context differs from project root
location=""
[ -n "$agent_name" ] && location="${agent_name}"
[ -n "$worktree_name" ] && location="${location:+${location} }${worktree_name}"
[ "$cwd" != "$project_dir" ] && [ -z "$worktree_name" ] && location="${cwd##*/}"

# Subagent mode status: a bare "sa", green when the mode is on, gray when off
# (no label text, per the style rules). No-op if the mode script is not installed.
# Reads the same state surfaces as subagent-mode.sh's resolve_state, in the same
# order: the per-session state file, then the global kill switch, then the
# project-scope .subagents-disabled in the project root, else on.
# SUBAGENT_MODE_STATE_DIR exists so tests can isolate the state file; production
# leaves it unset (default /tmp).
sa_status=""
if [ -f "$HOME/src/claude-config/hooks/subagent-mode.sh" ]; then
	sa_state_file="${SUBAGENT_MODE_STATE_DIR:-/tmp}/claude-subagent-state-${session_id}"
	if [ -f "$sa_state_file" ]; then
		if grep -q "^disabled$" "$sa_state_file" 2>/dev/null; then
			sa_status="${NORMAL}sa"
		else
			sa_status="${GREEN}sa"
		fi
	elif [ -f "$HOME/src/claude-config/subagents-disabled" ]; then
		sa_status="${NORMAL}sa"
	elif [ -n "$project_dir" ] && [ -f "$project_dir/.subagents-disabled" ]; then
		sa_status="${NORMAL}sa"
	else
		sa_status="${GREEN}sa"
	fi
fi

# Session signals: self-reported slips and punctuation-glue corrections, read
# from the per-session counts file the claude-config hooks write
# (hooks/session_signals.py, written by punctuation-glue.py on Stop and
# session-freshness.py on UserPromptSubmit). Slips render as !N in red;
# deviations a rule-enforcing hook refused as ×N in magenta;
# corrections as ~N, yellow for one and orange from two, which is the
# freshness hook's drift threshold. Each hides at zero, and with no counts
# file nothing renders. Parsed with bash regex rather than a jq fork: the
# file is one flat JSON object the hooks write with json.dumps.
# SESSION_COUNTS_DIR is the writers' override too, so one variable isolates
# both sides in tests; production leaves it unset (default /tmp).
sig_status=""
sig_file="${SESSION_COUNTS_DIR:-/tmp}/claude-session-counts-${session_id}.json"
# -r rather than -f: an unreadable file would make $(<file) print a permission
# error to stderr on every render, and the redirect cannot reach that read.
if [ -r "$sig_file" ]; then
	sig_json=$(<"$sig_file")
	sig_slips=0 sig_corr=0 sig_caught=0
	[[ $sig_json =~ \"slips\":[[:space:]]*([0-9]+) ]] && sig_slips=${BASH_REMATCH[1]}
	[[ $sig_json =~ \"caught\":[[:space:]]*([0-9]+) ]] && sig_caught=${BASH_REMATCH[1]}
	[[ $sig_json =~ \"corrections\":[[:space:]]*([0-9]+) ]] && sig_corr=${BASH_REMATCH[1]}
	[ "$sig_slips" -gt 0 ] && sig_status="${RED}!${sig_slips}"
	[ "$sig_caught" -gt 0 ] &&
		sig_status="${sig_status:+${sig_status} }${MAGENTA}×${sig_caught}"
	if [ "$sig_corr" -gt 0 ]; then
		sig_color=$YELLOW
		[ "$sig_corr" -ge 2 ] && sig_color=$ORANGE
		sig_status="${sig_status:+${sig_status} }${sig_color}~${sig_corr}"
	fi
fi

parts="${NORMAL}${short_model}"
[ -n "$auth_letter" ] && parts="${parts} ${auth_letter}"
[ -n "$location" ] && parts="${parts} ${location}"
[ -n "$sa_status" ] && parts="${parts} ${sa_status}${NORMAL}"
parts="${parts} |"
parts="${parts} ${ctx_color}$(fmt_tokens "$ctx_tokens") ${ctx_bar}${NORMAL}"
# Session signals sit after the bar: both describe how the session is holding up.
[ -n "$sig_status" ] && parts="${parts} ${sig_status}${NORMAL}"
api_secs=$((api_ms / 1000))
round_cost=$(awk "BEGIN {printf \"%.2f\", $cost - $round_start_cost}")
cost_fmt=$(printf '%s +$%s $%.2f' "$(fmt_duration "$api_secs")" "$round_cost" "$cost")
limit_parts=""
if [ -n "$limit_5h" ]; then
	limit_parts="$(fmt_limit "$limit_5h" "$limit_5h_reset")"
	[ -n "$limit_7d" ] && limit_parts="${limit_parts} · $(fmt_limit "$limit_7d" "$limit_7d_reset")"
	# Between the 7d number and its meter: the percentages then read as one run, and
	# the meter stays at the right edge of the section. Outside the 7d branch so the
	# buckets still render on a payload that carries no 7d window, since they come
	# from a different source than the payload.
	model_parts=$(fmt_model_usage)
	limit_parts="${limit_parts}${model_parts}"
	if [ -n "$limit_7d" ]; then
		pace_parts=$(fmt_pace "$limit_7d" "$limit_7d_reset")
		# A dot separates the bucket from the meter, matching every other field
		# boundary in this section. Without a bucket the meter stays against the 7d
		# percentage it describes, so the dot appears only when something sits between.
		[ -n "$model_parts" ] && [ -n "$pace_parts" ] && limit_parts="${limit_parts} ·"
		limit_parts="${limit_parts}${pace_parts}"
	fi
fi
# The monthly spend cap stands on its own: a usage-based plan has no 5h or 7d window.
month_parts=$(fmt_month_limit)
[ -n "$month_parts" ] && limit_parts="${limit_parts:+${limit_parts} · }${month_parts}"
[ -n "$limit_parts" ] && parts="${parts} | ${limit_parts}"
parts="${parts} | ${cost_fmt}${RESET}"
printf '%b' "$parts"
