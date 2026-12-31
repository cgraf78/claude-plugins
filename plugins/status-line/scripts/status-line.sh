#!/usr/bin/env bash
# Claude Code status line.
# Format: hostname | path (branch flags) | ⚡session | 🤖 model | 🧠 ctx% | 💰 $cost | 💬 N turns

set -o pipefail
# Time since the start, for the limits below; the caller's value could be inherited.
SECONDS=0

export LC_NUMERIC=C
input=$(cat)

status_cache_root="${XDG_CACHE_HOME:-$HOME/.cache}/claude-status-line"
status_cache_ttl="${CLAUDE_STATUS_LINE_CACHE_TTL_SECONDS:-2}"
case "$status_cache_ttl" in
  '' | *[!0-9]*) status_cache_ttl=2 ;;
esac

_status_cache_prepare() {
  local old_umask

  if [ ! -d "$status_cache_root" ]; then
    old_umask=$(umask)
    umask 077
    mkdir -p "$status_cache_root" 2>/dev/null || true
    umask "$old_umask"
  fi
  [ -d "$status_cache_root" ] && [ -w "$status_cache_root" ]
}

_status_cache_key() {
  local _rest

  read -r REPLY _rest < <(printf '%s' "$1" | cksum) || return 1
  [ -n "$REPLY" ]
}

# Remove what no session uses any more, and what runs left that were stopped in
# the middle. A file that is being written now is younger than a day.
_status_cache_clean() {
  find "$status_cache_root/" -maxdepth 1 -type f \( \
    \( \( -name '*.tmp.*' -o -name 'git-v1-*' \) -mmin +1440 \) -o \
    \( -name 'transcript-v*' -mmin +43200 \) \) -exec rm -f {} + 2>/dev/null || true
}

_status_cache_write() {
  local file="$1" tmp old_umask
  shift

  # Only a new folder or session makes the cache grow.
  [ -e "$file" ] || _status_cache_clean

  old_umask=$(umask)
  umask 077
  tmp=$(mktemp "${file}.tmp.XXXXXX" 2>/dev/null) || {
    umask "$old_umask"
    return 1
  }
  if ! printf '%s\n' "$@" >"$tmp" 2>/dev/null; then
    umask "$old_umask"
    rm -f "$tmp" 2>/dev/null || true
    return 1
  fi
  umask "$old_umask"
  mv -f "$tmp" "$file" 2>/dev/null || {
    rm -f "$tmp" 2>/dev/null || true
    return 1
  }
}

_status_range_signature() {
  local file="$1" offset="$2" count="$3" output checksum bytes _rest

  if [ "$count" -eq 0 ]; then
    REPLY="0:0"
    return 0
  fi
  output=$(dd if="$file" bs=1 skip="$offset" count="$count" 2>/dev/null | cksum) || return 1
  read -r checksum bytes _rest <<<"$output"
  case "$checksum:$bytes" in
    *[!0-9:]* | :* | *:) return 1 ;;
  esac
  [ "$bytes" -eq "$count" ] || return 1
  REPLY="$checksum:$bytes"
}

_status_transcript_signature() {
  local file="$1" offset="$2" sample=64 first_count boundary_start
  local first_signature boundary_signature

  first_count=$offset
  [ "$first_count" -le "$sample" ] || first_count=$sample
  _status_range_signature "$file" 0 "$first_count" || return 1
  first_signature=$REPLY

  boundary_start=$((offset - sample))
  [ "$boundary_start" -ge 0 ] || boundary_start=0
  _status_range_signature "$file" "$boundary_start" "$((offset - boundary_start))" || return 1
  boundary_signature=$REPLY
  REPLY="$first_signature:$boundary_signature"
}

# Set REPLY to "inode:size:mtime:ctime". Change time catches rewrites of the same
# size even when a writer restores mtime. The device number stays out: it can
# change with a reboot, and a big transcript would have to be read again.
_status_transcript_metadata() {
  REPLY=$(stat -L -c '%i:%s:%Y:%Z' "$1" 2>/dev/null) ||
    REPLY=$(stat -L -f '%i:%z:%m:%c' "$1" 2>/dev/null) || REPLY=""
  case "$REPLY" in
    '' | *[!0-9:]*) return 1 ;;
  esac
}

# Read transcript lines and print "turns<TAB>title", going on from $1 and $2. A
# line of an unknown shape counts for nothing.
#
# A turn is a message that a person typed. Claude Code marks these with the origin
# "human", also those that were typed while it worked, which stand in the
# transcript as attachments. Its own messages (task notifications, messages of other
# sessions) have another origin. Three kinds of records have none:
# - built-in slash commands (some as records of the type "system") and `!`
#   commands: typed, known by their tag;
# - summaries, hook texts and the like: marked with isMeta or isCompactSummary, or
#   known by their first words or by a tag with a hyphen (<local-command-stdout>);
# - everything that a person typed before Claude Code wrote the origin. So what is
#   left counts: an old session shows a sensible number and not none.
_status_transcript_reduce() {
  jq -Rrn --argjson turns "$1" --arg title "$2" '
    def typed_text:
      type == "string" and (
        startswith("<command-name>") or startswith("<command-message>") or
        startswith("<bash-input>") or
        ((startswith("Another Claude session sent a message") or
          startswith("This session is being continued from a previous conversation") or
          startswith("[Request interrupted by user") or
          (.[1:2] as $letter | startswith("<") and $letter >= "a" and $letter <= "z" and
            (.[0:64] | split(">")[0] | split(" ")[0] | contains("-")))) | not));
    # A list holds text and pictures, or the results of tools.
    def typed_content:
      if type == "array" then
        (map(objects) |
          (any(.[]; .type == "tool_result") | not) and
          any(.[]; .type == "image" or (.type == "text" and (.text | typed_text))))
      else typed_text end;
    # The input is the record or attachment that holds the marks.
    def typed($content):
      if .isMeta == true or .isCompactSummary == true then false
      else (.origin | if type == "object" then .kind else null end) as $origin |
        if $origin == null then ($content | typed_content) else $origin == "human" end
      end;
    def turn:
      if .isSidechain == true then false
      elif .type == "user" then
        typed(.message | if type == "object" then .content else null end)
      elif .type == "attachment" then
        (.attachment | type == "object" and .type == "queued_command" and
          .commandMode == "prompt" and typed(.prompt))
      elif .type == "system" then
        .subtype == "local_command" and
          (.content | type == "string" and startswith("<command-name>"))
      else false end;

    reduce (inputs | fromjson? | objects) as $entry (
      {turns: $turns, title: $title};
      if $entry | turn then
        .turns += 1
      elif $entry.type == "custom-title" and ($entry.customTitle | type) == "string" then
        .title = $entry.customTitle
      else
        .
      end
    )
    # No control characters: a title must not reach the terminal as a command.
    | (.title | explode | map(if . < 32 or (. >= 127 and . < 160) then 32 else . end)
        | implode) as $title
    | "\(.turns)\t\($title)"
  ' 2>/dev/null
}

# Print $3 bytes of a transcript from offset $2 on. `tail` ends early when `head`
# has enough, so callers check what they got and not the status.
_status_transcript_range() {
  tail -c "+$(($2 + 1))" "$1" 2>/dev/null | head -c "$3"
}

# What is known about a transcript: the turns and the title in the bytes before
# transcript_offset, which always stands right behind a line. The signature tells
# whether these bytes are still the same.
_status_transcript_reset() {
  transcript_offset=0
  transcript_turns=0
  transcript_title=""
  transcript_signature=0:0:0:0
}

# Load the state of transcript $1 from $2.
_status_transcript_load() {
  local transcript="$1" file="$2" meta="" cached_path="" inode

  _status_transcript_reset
  if [ -r "$file" ]; then
    {
      IFS= read -r meta
      IFS= read -r cached_path
      IFS= read -r transcript_offset
      IFS= read -r transcript_turns
      IFS= read -r transcript_title
      IFS= read -r transcript_signature
    } <"$file"
  fi
  inode=${meta%%:*}
  case "$transcript_offset:$transcript_turns" in
    *[!0-9:]* | :* | *:) inode="" ;;
  esac
  if [ -z "$inode" ] || [ "$cached_path" != "$transcript" ] ||
    [ "$inode" != "${transcript_meta%%:*}" ] ||
    [ "$transcript_offset" -gt "$transcript_size" ] ||
    # Nothing was added, but the file was written: it can be another text.
    { [ "$transcript_offset" -eq "$transcript_size" ] && [ "$meta" != "$transcript_meta" ]; } ||
    ! _status_transcript_signature "$transcript" "$transcript_offset" ||
    [ "$REPLY" != "$transcript_signature" ]; then
    _status_transcript_reset
  fi
}

# Read one step of at most $2 bytes, up to the end of its last line. Returns 0
# when the state went on, 1 when the step holds no whole line, 2 when the file was
# replaced meanwhile or could not be read.
_status_transcript_step() {
  local transcript="$1" count="$2" half end summary turns signature size step_end step_signature

  step_end=$((transcript_offset + count))
  _status_transcript_signature "$transcript" "$step_end" || return 2
  step_signature=$REPLY

  # The mark keeps the last line apart: without it a step that ends right behind
  # a line would look like one that ends in the middle of it.
  half=$({
    _status_transcript_range "$transcript" "$transcript_offset" "$count"
    printf x
  } | tail -n 1 | wc -c)
  half=$((half - 1))
  [ "$half" -lt "$count" ] || return 1
  count=$((count - half))
  end=$((transcript_offset + count))

  summary=$(_status_transcript_range "$transcript" "$transcript_offset" "$count" |
    _status_transcript_reduce "$transcript_turns" "$transcript_title")
  turns=${summary%%$'\t'*}
  case "$turns" in
    '' | *[!0-9]*) return 2 ;;
  esac
  _status_transcript_signature "$transcript" "$end" || return 2
  signature=$REPLY

  # Growth does no harm, but a file that was replaced or rewritten while it was
  # read must not give its signature to the count of the old text.
  _status_transcript_metadata "$transcript" || return 2
  size=${REPLY#*:}
  [ "${REPLY%%:*}" = "${transcript_meta%%:*}" ] && [ "${size%%:*}" -ge "$end" ] || return 2
  _status_transcript_signature "$transcript" "$transcript_offset" || return 2
  [ "$REPLY" = "$transcript_signature" ] || return 2
  _status_transcript_signature "$transcript" "$step_end" || return 2
  [ "$REPLY" = "$step_signature" ] || return 2

  transcript_offset=$end
  transcript_turns=$turns
  transcript_title=${summary#*$'\t'}
  transcript_signature=$signature
}

# Go on to the size that the transcript had at the start. Returns 1 when that is
# still ahead. Every step is saved at once: a caller can stop this script at any
# time, and one that only saved at the end would never finish a big transcript.
_status_transcript_advance() {
  local transcript="$1" file="$2" step=4194304 count rc last

  while [ "$transcript_offset" -lt "$transcript_size" ]; do
    count=$((transcript_size - transcript_offset))
    last=1
    if [ "$count" -gt "$step" ]; then
      count=$step
      last=0
    fi
    rc=0
    _status_transcript_step "$transcript" "$count" || rc=$?
    case "$rc" in
      0)
        [ -z "$file" ] || _status_cache_write "$file" "$transcript_meta" "$transcript" \
          "$transcript_offset" "$transcript_turns" "$transcript_title" "$transcript_signature" || true
        # What the last step leaves is a line that is still being written.
        [ "$last" -eq 0 ] || return 0
        [ "$SECONDS" -lt 1 ] || return 1
        [ "$step" -ge 16777216 ] || step=$((step * 2))
        ;;
      1)
        [ "$last" -eq 0 ] || return 0
        # A longer line than the step: whatever the clock says, or no run would pass it.
        step=$((step * 2))
        ;;
      *) return 1 ;;
    esac
  done
}

# ANSI colors
BOLD_CYAN=$'\033[1;36m'
GREEN=$'\033[0;32m'
BRIGHT_GREEN=$'\033[1;32m'
YELLOW=$'\033[0;33m'
ORANGE=$'\033[38;5;208m'
MAGENTA=$'\033[0;35m'
RED=$'\033[0;31m'
FAST_ORANGE=$'\033[38;2;255;120;20m'
RESET=$'\033[0m'
SEP=' | '

# Extract values (single jq call)
{
  read -r cwd
  read -r model_id
  read -r used
  read -r total_cost
  read -r transcript
  read -r fast_mode
} < <(printf '%s' "$input" | jq -r '
    .workspace.current_dir // .cwd // "",
    .model.id // "",
    .context_window.used_percentage // "",
    .cost.total_cost_usd // "",
    .transcript_path // "",
    (.fast_mode | if . == null then "" else tostring end)
')

# Short model name (strip claude- prefix and date suffix)
model=""
if [ -n "$model_id" ]; then
  model=$(echo "$model_id" | sed -E '
        s/^claude-//
        s/-[0-9]{8}(\[[^]]*\])?$/\1/
        s/^([0-9]+)-([0-9]+)-(.+)$/\3-\1.\2/
        s/^([0-9]+)-([^0-9].*)$/\2-\1/
        s/^([^0-9].*)-([0-9]+)-([0-9]+)(\[[^]]*\])?$/\1-\2.\3\4/
    ')
fi

# Older versions of Claude Code do not say whether the session is in fast mode. Then
# it follows Claude's settings precedence: machine-local settings may override
# synced global settings without making the plugin depend on dotfiles.
if [ -z "$fast_mode" ]; then
  for cfg in "$HOME/.claude/settings.local.json" "$HOME/.claude/settings.json"; do
    [ -f "$cfg" ] || continue
    fast_mode=$(jq -r 'if has("fastMode") then .fastMode else empty end' "$cfg" 2>/dev/null)
    [ -z "$fast_mode" ] || break
  done
fi

# Hostname (bash builtin, no fork)
host="${HOSTNAME%%.*}"

# Directory (replace $HOME with ~)
dir="?"
if [ -n "$cwd" ]; then
  case "$cwd" in
    "$HOME" | "$HOME"/*) dir="~${cwd#"$HOME"}" ;;
    *) dir="$cwd" ;;
  esac
  dir="${dir//[[:cntrl:]]/}"
fi

# Git branch + dirty flags
branch_part=""
if [ -n "$cwd" ] && command -v git >/dev/null 2>&1; then
  git_cache_hit=0
  git_cache_file=""
  if _status_cache_prepare && _status_cache_key "git:$cwd"; then
    git_cache_file="$status_cache_root/git-v1-$REPLY"
    if [ -r "$git_cache_file" ]; then
      {
        IFS= read -r git_cached_at || git_cached_at=""
        IFS= read -r git_cached_cwd || git_cached_cwd=""
        IFS= read -r git_cached_branch || git_cached_branch=""
      } <"$git_cache_file"
      git_now=$(date +%s)
      case "$git_cached_at:$git_now" in
        *[!0-9:]* | :* | *:) ;;
        *)
          if [ "$git_cached_cwd" = "$cwd" ] &&
            [ $((git_now - git_cached_at)) -ge 0 ] &&
            [ $((git_now - git_cached_at)) -le "$status_cache_ttl" ]; then
            branch_part="$git_cached_branch"
            git_cache_hit=1
          fi
          ;;
      esac
    fi
  fi

  if [ "$git_cache_hit" -eq 0 ]; then
    branch=$(git -C "$cwd" symbolic-ref --short HEAD 2>/dev/null ||
      git -C "$cwd" rev-parse --short HEAD 2>/dev/null)
    if [ -n "$branch" ]; then
      # Without a limit a slow repository would hold up the whole line.
      git_limit=()
      if command -v timeout >/dev/null 2>&1; then
        git_limit=(timeout 1)
      elif command -v gtimeout >/dev/null 2>&1; then
        git_limit=(gtimeout 1)
      fi
      flags=$("${git_limit[@]}" git -C "$cwd" --no-optional-locks status --porcelain 2>/dev/null | awk '
            /^(U.|.U|AA|DD)/ { unstaged=1; next }
            /^[MADRCT]/ { staged=1 }
            /^.[MDRCT]/ { unstaged=1 }
            /^\?\?/     { untracked=1 }
            END { if(staged) printf "+"; if(unstaged) printf "*"; if(untracked) printf "%%" }
        ')
      # The second status is the one of busybox.
      case $? in
        124 | 143) flags="?" ;;
      esac
      [ -n "$flags" ] && flags=" $flags"
      branch_part=" (${branch}${flags})"
    fi
    if [ -n "$git_cache_file" ]; then
      git_now=$(date +%s)
      _status_cache_write "$git_cache_file" "$git_now" "$cwd" "$branch_part" || true
    fi
  fi
fi

# Context percentage with color
ctx_color="$GREEN"
if [ -n "$used" ]; then
  ctx_int=$(printf "%.0f" "$used" 2>/dev/null || echo "0")
  if [ "$ctx_int" -ge 85 ]; then
    ctx_color="$RED"
  elif [ "$ctx_int" -ge 66 ]; then
    ctx_color="$ORANGE"
  elif [ "$ctx_int" -ge 33 ]; then
    ctx_color="$YELLOW"
  fi
fi

# Cost (prefer native total_cost_usd, fall back to token math)
cost_fmt=""
if [ -n "$total_cost" ] && [ "$total_cost" != "null" ] && [ "$total_cost" != "0" ]; then
  cost_fmt=$(printf "%.2f" "$total_cost" 2>/dev/null || echo "0.00")
else
  {
    read -r total_in
    read -r total_out
    read -r cache_write
    read -r cache_read
  } < <(printf '%s' "$input" | jq -r '
        .context_window.total_input_tokens // 0,
        .context_window.total_output_tokens // 0,
        .context_window.current_usage.cache_creation_input_tokens // 0,
        .context_window.current_usage.cache_read_input_tokens // 0
    ')
  if [ "$total_in" -gt 0 ] 2>/dev/null || [ "$total_out" -gt 0 ] 2>/dev/null; then
    cost_fmt=$(awk -v id="$model_id" \
      -v tin="$total_in" -v tout="$total_out" \
      -v cw="$cache_write" -v cr="$cache_read" '
        BEGIN {
            # Fallback per-model prices in USD per million tokens
            # (input / cache-write / cache-read / output), used only when the
            # runtime did not supply cost.total_cost_usd. Estimates that will
            # drift from published Anthropic pricing over time.
            if      (id ~ /opus/)   { pin=15;   pcw=18.75; pcr=1.50; pout=75  }
            else if (id ~ /haiku/)  { pin=0.80; pcw=1;     pcr=0.08; pout=4   }
            else                    { pin=3;    pcw=3.75;  pcr=0.30; pout=15  }
            cost = (tin * pin + cw * pcw + cr * pcr + tout * pout) / 1000000
            printf "%.2f", cost
        }')
  fi
fi

# Transcript: turn count + session name
turn_count=""
session_name=""
if [ -n "$transcript" ] && [ -f "$transcript" ] && _status_transcript_metadata "$transcript"; then
  transcript_meta=$REPLY
  transcript_size=${transcript_meta#*:}
  transcript_size=${transcript_size%%:*}
  transcript_file=""
  if _status_cache_prepare && _status_cache_key "transcript:$transcript"; then
    # A new number whenever something else is counted: an older count must not go
    # on with new rules. v1 and v2 counted messages that nobody typed.
    transcript_file="$status_cache_root/transcript-v3-$REPLY"
  fi
  _status_transcript_load "$transcript" "$transcript_file"
  if _status_transcript_advance "$transcript" "$transcript_file"; then
    turn_count=$transcript_turns
    session_name=$transcript_title
  else
    # The count is not complete, so it stays away. Claude Code repeats the title
    # all the time, so the newest one is near the end.
    session_name=$(tail -c 1048576 "$transcript" 2>/dev/null | _status_transcript_reduce 0 "")
    session_name=${session_name#*$'\t'}
  fi
fi

# Build status line
LINE="${BOLD_CYAN}${host}${RESET}"
LINE="${LINE}${SEP}${GREEN}${dir}${BRIGHT_GREEN}${branch_part}${RESET}"

if [ -n "$session_name" ]; then
  LINE="${LINE}${SEP}${BOLD_CYAN}⚡${session_name}${RESET}"
fi

if [ -n "$model" ]; then
  if [ "$fast_mode" = "true" ]; then
    LINE="${LINE}${SEP}${MAGENTA}🤖 ${model} ${FAST_ORANGE}↯fast${RESET}"
  else
    LINE="${LINE}${SEP}${MAGENTA}🤖 ${model}${RESET}"
  fi
fi

if [ -n "$used" ]; then
  LINE="${LINE}${SEP}${ctx_color}🧠 ${ctx_int}%${RESET}"
fi

if [ -n "$cost_fmt" ]; then
  LINE="${LINE}${SEP}${YELLOW}💰 \$${cost_fmt}${RESET}"
fi

if [ -n "$turn_count" ] && [ "$turn_count" != "0" ]; then
  LINE="${LINE}${SEP}${MAGENTA}💬 ${turn_count} turns${RESET}"
fi

printf '%s\n' "$LINE"
