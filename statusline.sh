#!/bin/bash
# Claude Code statusline. Pluggable segments — see CONFIG below.
#
# Each entry in LINE1_SEGMENTS / LINE2_SEGMENTS maps to a `seg_<name>` function
# defined in the SEGMENTS section. A segment that prints nothing is silently
# skipped by the renderer (no leading separator, no orphan whitespace), so
# enabling/disabling/reordering segments is a one-line edit at the top.
#
# Set WAZA_STATUSLINE_DEBUG=1 to surface stderr (jq parse errors, missing tools).
[ "${WAZA_STATUSLINE_DEBUG:-}" = "1" ] || exec 2>/dev/null

# ─── CONFIG ──────────────────────────────────────────────────────────────────
# Segment registry. Edit these to plug/unplug/reorder. Available names:
#   skip_perms  ⚡ when --dangerously-skip-permissions is on
#   dir         basename of cwd, plus (branch*) when inside a git repo
#   model       .model.display_name from stdin
#   effort      .effortLevel from ~/.claude/settings.json
#   session     elapsed time since .session.start_time
#   context     context-window utilization %
#   rate_5h     5-hour rate-limit %, with cache + highwater protection
#   rate_7d     7-day rate-limit %, with cache + highwater protection
LINE1_SEGMENTS=(dir model effort session context rate_5h rate_7d)
LINE2_SEGMENTS=()
SEPARATOR=" \033[2m|\033[0m "

# ─── Constants ───────────────────────────────────────────────────────────────
CACHE_DIR="$HOME/.cache/waza-statusline"
CACHE_FILE="$CACHE_DIR/last.json"
HIGHWATER_FILE="$CACHE_DIR/highwater.json"
HIGHWATER_LOCK_DIR="$CACHE_DIR/highwater.lock"
CACHE_MAX_AGE=21600              # 6h: one full rate_limit window
HIGHWATER_LOCK_MAX_AGE=10
HIGHWATER_RESET_SKEW_MAX=7200    # tolerate session jitter, reject crossed windows
SETTINGS_PATH="$HOME/.claude/settings.json"

# ─── Colors ──────────────────────────────────────────────────────────────────
RESET="\033[0m"
DIM="\033[2m"
GREEN="\033[32m"
YELLOW="\033[33m"
RED="\033[31m"
BLUE="\033[94m"
MAGENTA="\033[95m"
CYAN="\033[96m"
WHITE="\033[97m"

# ─── Utilities ───────────────────────────────────────────────────────────────
cache_file_mtime() {
  local path="$1" ts=""
  ts=$(stat -c %Y "$path" 2>/dev/null || true)
  [ -z "$ts" ] && ts=$(stat -f %m "$path" 2>/dev/null || true)
  printf '%s\n' "${ts:-0}"
}

is_uint() {
  case "$1" in
  '' | null) return 1 ;;
  *[!0-9]*) return 1 ;;
  *) return 0 ;;
  esac
}

iso_to_epoch() {
  local iso_str="$1" epoch stripped
  epoch=$(date -d "$iso_str" +%s 2>/dev/null)
  if [ -n "$epoch" ]; then echo "$epoch"; return 0; fi

  stripped="${iso_str%%.*}"
  stripped="${stripped%%Z}"
  stripped="${stripped%%+*}"
  stripped="${stripped%%-[0-9][0-9]:[0-9][0-9]}"

  if [[ "$iso_str" == *"Z"* ]] || [[ "$iso_str" == *"+00:00"* ]] || [[ "$iso_str" == *"-00:00"* ]]; then
    epoch=$(env TZ=UTC date -j -f "%Y-%m-%dT%H:%M:%S" "$stripped" +%s 2>/dev/null)
    [ -z "$epoch" ] && epoch=$(env TZ=UTC date -d "${stripped/T/ }" +%s 2>/dev/null)
  else
    epoch=$(date -j -f "%Y-%m-%dT%H:%M:%S" "$stripped" +%s 2>/dev/null)
    [ -z "$epoch" ] && epoch=$(date -d "${stripped/T/ }" +%s 2>/dev/null)
  fi
  [ -n "$epoch" ] && echo "$epoch"
}

format_reset() {
  local ts="$1"
  [ -z "$ts" ] && return
  local epoch now diff
  epoch=$(printf '%s' "$ts" | tr -dc '0-9')
  [ -z "$epoch" ] && return
  now=$(date +%s)
  diff=$((epoch - now))
  [ "$diff" -le 0 ] && return
  local mins=$((diff / 60)) hours days
  hours=$((mins / 60))
  days=$((hours / 24))
  if [ "$days" -ge 1 ]; then
    printf "%dd%dh" "$days" $((hours % 24))
  elif [ "$hours" -ge 1 ]; then
    printf "%dh%dm" "$hours" $((mins % 60))
  else
    printf "%dm" "$mins"
  fi
}

usage_color() {
  local pct="$1"
  if [ "$pct" -ge 90 ] 2>/dev/null; then printf "%s" "$RED"
  elif [ "$pct" -ge 70 ] 2>/dev/null; then printf "%s" "$MAGENTA"
  else printf "%s" "$BLUE"
  fi
}

# ─── Rate-limit cache + highwater (from statusline_2.sh, behavior unchanged) ─
acquire_highwater_lock() {
  mkdir -p "$CACHE_DIR" 2>/dev/null || return 1
  local attempts=0 lock_mtime now
  while [ "$attempts" -lt 5 ]; do
    attempts=$((attempts + 1))
    if mkdir "$HIGHWATER_LOCK_DIR" 2>/dev/null; then
      return 0
    fi
    lock_mtime=$(cache_file_mtime "$HIGHWATER_LOCK_DIR")
    now=$(date +%s)
    if [ $((now - lock_mtime)) -gt "$HIGHWATER_LOCK_MAX_AGE" ]; then
      rmdir "$HIGHWATER_LOCK_DIR" 2>/dev/null || true
      continue
    fi
    sleep 0.05
  done
  return 1
}

release_highwater_lock() {
  rmdir "$HIGHWATER_LOCK_DIR" 2>/dev/null || true
}

read_highwater() {
  hw_5h_pct=""
  hw_5h_reset=""
  hw_7d_pct=""
  hw_7d_reset=""
  [ -f "$HIGHWATER_FILE" ] || return
  hw_5h_pct=$(jq -r 'if .five_hour.used_percentage == null then "" else (.five_hour.used_percentage | round | tostring) end' "$HIGHWATER_FILE" 2>/dev/null)
  hw_5h_reset=$(jq -r 'if .five_hour.resets_at == null then "" else (.five_hour.resets_at | tostring) end' "$HIGHWATER_FILE" 2>/dev/null)
  hw_7d_pct=$(jq -r 'if .seven_day.used_percentage == null then "" else (.seven_day.used_percentage | round | tostring) end' "$HIGHWATER_FILE" 2>/dev/null)
  hw_7d_reset=$(jq -r 'if .seven_day.resets_at == null then "" else (.seven_day.resets_at | tostring) end' "$HIGHWATER_FILE" 2>/dev/null)
}

apply_hw() {
  local live_pct="$1" live_reset="$2" hw_pct="$3" hw_reset="$4"
  local now reset_diff live_ok=0 hw_ok=0
  now=$(date +%s)

  if is_uint "$hw_reset" && [ "$hw_reset" -le "$now" ]; then
    hw_pct=""; hw_reset=""
  fi
  if is_uint "$live_reset" && [ "$live_reset" -le "$now" ]; then
    live_pct=""; live_reset=""
  fi
  if is_uint "$live_reset" && is_uint "$hw_reset"; then
    reset_diff=$((live_reset - hw_reset))
    [ "$reset_diff" -lt 0 ] && reset_diff=$((-reset_diff))
    if [ "$reset_diff" -gt "$HIGHWATER_RESET_SKEW_MAX" ]; then
      hw_pct=""; hw_reset=""
    fi
  fi

  is_uint "$live_pct" && live_ok=1
  is_uint "$hw_pct" && hw_ok=1

  applied_pct=""
  applied_reset=""
  applied_hw_pct=""
  applied_hw_reset=""
  if [ "$live_ok" = "0" ] && [ "$hw_ok" = "0" ]; then
    return
  fi
  if [ "$live_ok" = "0" ]; then
    applied_pct="$hw_pct"; applied_reset="$hw_reset"
    applied_hw_pct="$hw_pct"; applied_hw_reset="$hw_reset"
    return
  fi
  if [ "$hw_ok" = "0" ] || [ "$live_pct" -gt "$hw_pct" ] 2>/dev/null; then
    applied_pct="$live_pct"; applied_reset="$live_reset"
    applied_hw_pct="$live_pct"; applied_hw_reset="$live_reset"
    return
  fi

  applied_pct="$hw_pct"
  applied_reset="${live_reset:-$hw_reset}"
  applied_hw_pct="$hw_pct"
  applied_hw_reset="$hw_reset"
}

write_highwater() {
  is_uint "$new_hw_5h_pct" || is_uint "$new_hw_7d_pct" || return
  mkdir -p "$CACHE_DIR" 2>/dev/null || return
  local r5="${new_hw_5h_reset:-0}" r7="${new_hw_7d_reset:-0}"
  is_uint "$r5" || r5=0
  is_uint "$r7" || r7=0
  if ! {
    {
      printf '{\n'
      if is_uint "$new_hw_5h_pct"; then
        printf '  "five_hour": {"used_percentage": %s, "resets_at": %s}' "$new_hw_5h_pct" "$r5"
        is_uint "$new_hw_7d_pct" && printf ','
        printf '\n'
      fi
      if is_uint "$new_hw_7d_pct"; then
        printf '  "seven_day": {"used_percentage": %s, "resets_at": %s}\n' "$new_hw_7d_pct" "$r7"
      fi
      printf '}\n'
    } >"${HIGHWATER_FILE}.tmp" 2>/dev/null &&
      mv "${HIGHWATER_FILE}.tmp" "$HIGHWATER_FILE" 2>/dev/null
  }; then
    :
  fi
}

apply_highwater_all() {
  read_highwater

  apply_hw "$five_pct" "$five_reset" "$hw_5h_pct" "$hw_5h_reset"
  five_pct="$applied_pct"
  five_reset="$applied_reset"
  new_hw_5h_pct="$applied_hw_pct"
  new_hw_5h_reset="$applied_hw_reset"

  apply_hw "$seven_pct" "$seven_reset" "$hw_7d_pct" "$hw_7d_reset"
  seven_pct="$applied_pct"
  seven_reset="$applied_reset"
  new_hw_7d_pct="$applied_hw_pct"
  new_hw_7d_reset="$applied_hw_reset"
}

prepare_rates() {
  if [ "$five_pct" = "null" ] || [ -z "$five_pct" ]; then
    if [ -f "$CACHE_FILE" ]; then
      local cache_mtime cache_age cached
      cache_mtime=$(cache_file_mtime "$CACHE_FILE")
      cache_age=$(($(date +%s) - cache_mtime))
      if [ "$cache_age" -lt "$CACHE_MAX_AGE" ]; then
        cached=$(jq -r "$jq_rl" "$CACHE_FILE" 2>/dev/null)
        IFS="$tab" read -r five_pct five_reset seven_pct seven_reset <<EOF
$cached
EOF
      fi
    fi
  fi

  if [ "${live_five_pct:-}" != "null" ] && [ -n "${live_five_pct:-}" ] && [ -n "$input" ]; then
    mkdir -p "$CACHE_DIR"
    if ! {
      printf '%s' "$input" | jq '{rate_limits: .rate_limits}' \
        >"${CACHE_FILE}.tmp" 2>/dev/null &&
        mv "${CACHE_FILE}.tmp" "$CACHE_FILE" 2>/dev/null
    }; then
      :
    fi
  fi

  new_hw_5h_pct=""
  new_hw_5h_reset=""
  new_hw_7d_pct=""
  new_hw_7d_reset=""
  if acquire_highwater_lock; then
    apply_highwater_all
    write_highwater
    release_highwater_lock
  else
    apply_highwater_all
  fi
}

# ─── Segments ────────────────────────────────────────────────────────────────
# Each prints content to stdout, or nothing to be skipped. Reads parsed-input
# globals (set by MAIN below): model_name, cwd, session_start, used_tokens,
# window_size, five_pct/five_reset, seven_pct/seven_reset.

seg_skip_perms() {
  local parent_cmd
  parent_cmd=$(ps -o args= -p "$PPID" 2>/dev/null)
  case "$parent_cmd" in
  *--dangerously-skip-permissions*) printf "%b⚡%b" "$YELLOW" "$RESET" ;;
  esac
}

seg_dir() {
  local cwd_local dir branch="" dirty=""
  cwd_local="${cwd:-}"
  { [ -z "$cwd_local" ] || [ "$cwd_local" = "null" ]; } && cwd_local=$(pwd)
  dir=$(basename "$cwd_local")
  if git -C "$cwd_local" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    branch=$(git -C "$cwd_local" symbolic-ref --short HEAD 2>/dev/null)
    if [ -n "$(git -C "$cwd_local" --no-optional-locks status --porcelain 2>/dev/null)" ]; then
      dirty="*"
    fi
  fi
  if [ -n "$branch" ]; then
    printf "%b%s%b %b(%s%b%s%b)%b" "$CYAN" "$dir" "$RESET" "$GREEN" "$branch" "$RED" "$dirty" "$GREEN" "$RESET"
  else
    printf "%b%s%b" "$CYAN" "$dir" "$RESET"
  fi
}

seg_model() {
  [ -z "$model_name" ] || [ "$model_name" = "null" ] && return
  printf "%b%s%b" "$BLUE" "$model_name" "$RESET"
}

seg_effort() {
  local effort=""
  [ -f "$SETTINGS_PATH" ] && effort=$(jq -r '.effortLevel // empty' "$SETTINGS_PATH" 2>/dev/null)
  [ -z "$effort" ] && return
  local color
  case "$effort" in
    low)    color="$DIM" ;;
    medium) color="$GREEN" ;;
    high)   color="$YELLOW" ;;
    xhigh)  color="$MAGENTA" ;;
    max)    color="$RED" ;;
    *)      color="$DIM" ;;
  esac
  printf "%beff%b %b%s%b" "$DIM" "$RESET" "$color" "$effort" "$RESET"
}

seg_session() {
  { [ -z "$session_start" ] || [ "$session_start" = "null" ]; } && return
  local start_epoch now elapsed dur
  start_epoch=$(iso_to_epoch "$session_start")
  [ -z "$start_epoch" ] && return
  now=$(date +%s)
  elapsed=$((now - start_epoch))
  if [ "$elapsed" -ge 3600 ]; then
    dur="$((elapsed / 3600))h$(((elapsed % 3600) / 60))m"
  elif [ "$elapsed" -ge 60 ]; then
    dur="$((elapsed / 60))m"
  else
    dur="${elapsed}s"
  fi
  printf "%bup%b %b%s%b" "$DIM" "$RESET" "$WHITE" "$dur" "$RESET"
}

seg_context() {
  local pct=0 color
  if [ "$window_size" -gt 0 ] 2>/dev/null; then
    pct=$(awk -v u="${used_tokens:-0}" -v t="$window_size" 'BEGIN { printf "%d", (u/t)*100 }')
  fi
  if [ "$pct" -ge 85 ] 2>/dev/null; then color="$RED"
  elif [ "$pct" -ge 70 ] 2>/dev/null; then color="$YELLOW"
  else color="$GREEN"
  fi
  printf "%bctx%b %b%d%%%b" "$DIM" "$RESET" "$color" "$pct" "$RESET"
}

seg_rate_5h() {
  if [ "$five_pct" = "null" ] || [ -z "$five_pct" ]; then
    printf "%b5h --%b" "$DIM" "$RESET"
    return
  fi
  local color reset_str
  color=$(usage_color "$five_pct")
  reset_str=$(format_reset "$five_reset")
  if [ -n "$reset_str" ]; then
    printf "%b5h%b %b%s%%%b %b(%s)%b" "$DIM" "$RESET" "$color" "$five_pct" "$RESET" "$DIM" "$reset_str" "$RESET"
  else
    printf "%b5h%b %b%s%%%b" "$DIM" "$RESET" "$color" "$five_pct" "$RESET"
  fi
}

seg_rate_7d() {
  if [ "$seven_pct" = "null" ] || [ -z "$seven_pct" ]; then
    printf "%b7d --%b" "$DIM" "$RESET"
    return
  fi
  local color reset_str
  color=$(usage_color "$seven_pct")
  reset_str=$(format_reset "$seven_reset")
  if [ -n "$reset_str" ]; then
    printf "%b7d%b %b%s%%%b %b(%s)%b" "$DIM" "$RESET" "$color" "$seven_pct" "$RESET" "$DIM" "$reset_str" "$RESET"
  else
    printf "%b7d%b %b%s%%%b" "$DIM" "$RESET" "$color" "$seven_pct" "$RESET"
  fi
}

# ─── Renderer ────────────────────────────────────────────────────────────────
any_segment_enabled() {
  local target seg
  for target in "$@"; do
    for seg in "${LINE1_SEGMENTS[@]}" "${LINE2_SEGMENTS[@]}"; do
      [ "$seg" = "$target" ] && return 0
    done
  done
  return 1
}

render_line() {
  local first=1 seg out
  for seg in "$@"; do
    out=$("seg_$seg" 2>/dev/null)
    [ -z "$out" ] && continue
    if [ "$first" = "1" ]; then
      printf "%b" "$out"
      first=0
    else
      printf "%b%b" "$SEPARATOR" "$out"
    fi
  done
  [ "$first" = "0" ] && printf "\n"
  return 0
}

# ─── MAIN ────────────────────────────────────────────────────────────────────
input=$(cat)
tab=$(printf '\t')

jq_full='[
  ((.context_window.current_usage.input_tokens // 0)
   + (.context_window.current_usage.cache_creation_input_tokens // 0)
   + (.context_window.current_usage.cache_read_input_tokens // 0) | tostring),
  (.context_window.context_window_size // 0 | tostring),
  (.rate_limits.five_hour.used_percentage // null | if . then (. | round | tostring) else "null" end),
  (.rate_limits.five_hour.resets_at // "" | tostring),
  (.rate_limits.seven_day.used_percentage // null | if . then (. | round | tostring) else "null" end),
  (.rate_limits.seven_day.resets_at // "" | tostring),
  (.model.display_name // "Claude"),
  (.cwd // ""),
  (.session.start_time // "")
] | @tsv'

jq_rl='[
  (.rate_limits.five_hour.used_percentage // null | if . then (. | round | tostring) else "null" end),
  (.rate_limits.five_hour.resets_at // "" | tostring),
  (.rate_limits.seven_day.used_percentage // null | if . then (. | round | tostring) else "null" end),
  (.rate_limits.seven_day.resets_at // "" | tostring)
] | @tsv'

parsed=""
[ -n "$input" ] && parsed=$(printf '%s' "$input" | jq -r "$jq_full" 2>/dev/null)

IFS="$tab" read -r used_tokens window_size live_five_pct live_five_reset live_seven_pct live_seven_reset model_name cwd session_start <<EOF
$parsed
EOF

five_pct="${live_five_pct:-}"
five_reset="${live_five_reset:-}"
seven_pct="${live_seven_pct:-}"
seven_reset="${live_seven_reset:-}"

# Heavy rate-limit machinery only fires when at least one rate segment is active.
if any_segment_enabled rate_5h rate_7d; then
  prepare_rates
fi

render_line "${LINE1_SEGMENTS[@]}"
render_line "${LINE2_SEGMENTS[@]}"
