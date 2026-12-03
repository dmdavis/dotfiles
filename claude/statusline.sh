#!/usr/bin/env bash
# Claude Code status line — session-state awareness at a glance.
# Receives a JSON blob on stdin (see: docs statusLine schema). Requires jq.

input=$(cat)

# --- ANSI helpers -----------------------------------------------------------
DIM=$'\033[2m'; RST=$'\033[0m'
GRN=$'\033[32m'; YEL=$'\033[33m'; RED=$'\033[31m'; CYN=$'\033[36m'; MAG=$'\033[35m'; BLU=$'\033[34m'
SEP="${DIM} │ ${RST}"

# --- Fields from the harness JSON ------------------------------------------
model=$(jq -r '.model.display_name // .model.id // "?"' <<<"$input")
cwd=$(jq -r '.workspace.current_dir // .cwd // ""' <<<"$input")
cost=$(jq -r '.cost.total_cost_usd // 0' <<<"$input")
dur_ms=$(jq -r '.cost.total_duration_ms // 0' <<<"$input")
added=$(jq -r '.cost.total_lines_added // 0' <<<"$input")
removed=$(jq -r '.cost.total_lines_removed // 0' <<<"$input")
session=$(jq -r '.session_id // ""' <<<"$input")
effort=$(jq -r '.effort.level // ""' <<<"$input")
thinking_on=$(jq -r '.thinking.enabled // false' <<<"$input")

# --- Git branch -------------------------------------------------------------
branch=""
if [ -n "$cwd" ]; then
  branch=$(git -C "$cwd" symbolic-ref --quiet --short HEAD 2>/dev/null \
           || git -C "$cwd" rev-parse --short HEAD 2>/dev/null)
fi

# --- Auto-compact window ----------------------------------------------------
# The harness JSON reports only the model's full context window, so resolve the
# compaction window the way Claude Code does. A --autocompact launch flag is
# invisible from here.

# "500k", "1M", "200000", or bare 100-1000 (thousands) -> tokens; else nothing.
to_tokens() {
  awk -v v="$1" 'BEGIN {
    m = 1
    if      (v ~ /[kK]$/) { m = 1000;    sub(/.$/, "", v) }
    else if (v ~ /[mM]$/) { m = 1000000; sub(/.$/, "", v) }
    if (v !~ /^[0-9]+(\.[0-9]+)?$/) exit
    if (m == 1 && v >= 100 && v <= 1000) m = 1000
    printf "%d", v * m
  }'
}

# The window set by the highest-precedence settings file that names one. Within
# a file, a per-model entry (what /autocompact writes) beats the top-level key.
settings_window() {
  local id=$1 proj=$2 f v
  local user=${CLAUDE_CONFIG_DIR:-$HOME/.claude}
  for f in "/Library/Application Support/ClaudeCode/managed-settings.json" \
           "/etc/claude-code/managed-settings.json" \
           "$proj/.claude/settings.local.json" \
           "$proj/.claude/settings.json" \
           "$user/settings.json"; do
    [ -f "$f" ] || continue
    # Keys are canonical model names; they also match dated, [1m], Bedrock and
    # Vertex spellings of the id. The longest matching key wins.
    v=$(jq -r --arg id "$id" '
          ([ .modelSettings // {} | to_entries[]
             | .key as $k
             | select(.value.autoCompactWindow != null)
             | select($id | test("(^|[./])" + $k + "($|\\[|@|:|-[0-9]{8}|-v[0-9])"))
           ] | max_by(.key | length) | .value.autoCompactWindow)
          // .autoCompactWindow // empty' "$f" 2>/dev/null)
    [ -n "$v" ] && { printf '%s' "$v"; return; }
  done
}

# --- Live context-window usage (harness-reported, tracks the active model) --
ctx_str=""
ctx_limit=$(jq -r '.context_window.context_window_size // 0' <<<"$input")
if [ "$ctx_limit" -gt 0 ] 2>/dev/null; then
  tokens=$(jq -r '.context_window.total_input_tokens // 0' <<<"$input")
  pct=$(jq -r '.context_window.used_percentage // 0 | floor' <<<"$input")

  window=$(to_tokens "${CLAUDE_CODE_AUTO_COMPACT_WINDOW:-}")
  if [ -z "$window" ]; then
    model_id=$(jq -r '.model.id // ""' <<<"$input")
    proj=$(jq -r '.workspace.project_dir // .cwd // ""' <<<"$input")
    window=$(settings_window "$model_id" "$proj")
    window=$(to_tokens "$window")
  fi
  # Unset or "auto": 400k on 1M-context models, otherwise the full window.
  if [ -z "$window" ] && [ "$ctx_limit" -ge 1000000 ]; then window=400000; fi
  if [ -n "$window" ] && [ "$window" -lt "$ctx_limit" ]; then
    ctx_limit=$window
    pct=$(( tokens * 100 / ctx_limit ))
  fi

  warn=""
  if   [ "$pct" -ge 80 ]; then col=$RED; warn=" ⚠"
  elif [ "$pct" -ge 50 ]; then col=$YEL
  else col=$GRN; fi
  # compact k-format, e.g. 84k
  k=$(( tokens / 1000 ))
  limit_k=$(( ctx_limit / 1000 ))
  ctx_str="${col}◕ ${pct}% ${DIM}(${k}k/${limit_k}k)${col}${warn}${RST}"
fi

# --- Compaction count -------------------------------------------------------
# The harness JSON has no compaction counter, but each compaction (auto or
# /compact) appends a "compact_boundary" entry to the session transcript. Quotes
# inside message text are JSON-escaped, so mentions of the marker don't match.
compact_str=""
transcript=$(jq -r '.transcript_path // ""' <<<"$input")
if [ -f "$transcript" ]; then
  compactions=$(LC_ALL=C grep -cF '"subtype":"compact_boundary"' "$transcript" 2>/dev/null)
  if [ "${compactions:-0}" -gt 0 ] 2>/dev/null; then
    compact_str="${YEL}⇊ ${compactions}${RST}"
  fi
fi

# --- Subagent dispatches (Task/Agent tool; e.g. Superpowers stage 4) --------
# The harness JSON carries no subagent data, so read it off disk instead. Each
# dispatch writes agent-<id>.meta.json (agentType, description, model) beside
# its transcript. Glob by session_id rather than re-deriving the encoded
# project-dir name from cwd — the id is unique and the encoding is lossy.
agents_str=""
if [ -n "$session" ]; then
  subdir=""
  for d in "$HOME"/.claude/projects/*/"$session"/subagents; do
    [ -d "$d" ] && { subdir="$d"; break; }
  done
  if [ -n "$subdir" ]; then
    # Cumulative dispatches this session, grouped by model: "h4 o1 s10"
    breakdown=$(jq -rs 'map(.model // "?")
                        | group_by(.)
                        | map("\(.[0] | .[0:1])\(length)")
                        | join(" ")' "$subdir"/*.meta.json 2>/dev/null)
    # Transcripts written to within the last minute ≈ still running.
    # BSD find: use -mmin, NOT -newermt with a relative string (misparses).
    live=$(find "$subdir" -name '*.jsonl' -mmin -1 2>/dev/null | wc -l | tr -d ' ')
    if [ -n "$breakdown" ]; then
      agents_str="${MAG}⚙ ${breakdown}${RST}"
      if [ "${live:-0}" -gt 0 ] 2>/dev/null; then
        agents_str="${agents_str}${GRN} ⚡${live}${RST}"
      fi
    fi
  fi
fi

# --- Thinking level ----------------------------------------------------------
think_str=""
if [ "$thinking_on" = "true" ] && [ -n "$effort" ]; then
  case "$effort" in
    low)    think_col=$GRN ;;
    medium) think_col=$YEL ;;
    high|max) think_col=$RED ;;
    *)      think_col=$RST ;;
  esac
  think_str="${think_col}${effort}${RST}"
else
  think_str="${DIM}off${RST}"
fi

# --- Cost + duration --------------------------------------------------------
cost_str=$(printf '$%.2f' "$cost")
mins=$(( dur_ms / 60000 ))
if [ "$mins" -ge 60 ]; then
  dur_str=$(printf '%dh%02dm' $(( mins / 60 )) $(( mins % 60 )))
else
  dur_str="${mins}m"
fi

# --- Assemble ---------------------------------------------------------------
out="${MAG}⧉ ${model}${RST}"
out="${out}${SEP}${think_str}"
[ -n "$cwd" ]     && out="${out}${SEP}${BLU} ${cwd##*/}${RST}"
[ -n "$branch" ]  && out="${out}${SEP}${CYN} ${branch}${RST}"
[ -n "$ctx_str" ] && out="${out}${SEP}${ctx_str}"
[ -n "$compact_str" ] && out="${out}${SEP}${compact_str}"
[ -n "$agents_str" ] && out="${out}${SEP}${agents_str}"
if [ "$added" -gt 0 ] || [ "$removed" -gt 0 ]; then
  out="${out}${SEP}${GRN}+${added}${RST}/${RED}-${removed}${RST}"
fi
out="${out}${SEP}${DIM}${cost_str}${RST}"
out="${out}${SEP}${DIM}${dur_str}${RST}"
[ -n "$session" ] && out="${out}${SEP}${DIM}⏻ ${session:0:8}${RST}"

printf '%s' "$out"
