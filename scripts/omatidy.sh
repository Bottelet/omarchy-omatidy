#!/bin/bash
# Omatidy engine — rule-based file tidying for Omarchy.
#
# Usage:
#   omatidy.sh sweep [--dry-run]              run every enabled rule once
#   omatidy.sh run-folder <folder> [--dry-run]
#   omatidy.sh run-rule <rule-id> [--dry-run] run/preview a single rule
#   omatidy.sh watch                          watch folders via inotify + sweep
#
# Rules live in ~/.config/omatidy/rules.json:
#   { "rules": [ { "id", "name", "enabled", "folder", "matchAll",
#                  "conditions": [{ "type", "value" }],
#                  "actions": [{ "type", "dest", "pattern" }] } ] }
# Condition types: nameContains nameGlob extension contentContains
#                  olderThanDays sizeOverMb sizeUnderMb
# Action types:    move copy rename extract trash delete
# First matching rule wins per file. Actions run in order; trash/delete
# end the chain. Tokens {name} {ext} {date} {year} {month} {day} {today}
# expand in rename patterns and destination folders.

set -o pipefail

RULES_FILE="${OMATIDY_RULES:-$HOME/.config/omatidy/rules.json}"
LOG_FILE="${OMATIDY_LOG:-${XDG_STATE_HOME:-$HOME/.local/state}/omatidy/omatidy.log}"
SETTLE_SECONDS=3
# The rules file is user-editable and is re-read on every sweep, run and watch
# tick, so its ceilings belong here in the engine and not only in the UI that
# happens to write it. A file that is swapped for something enormous, or for a
# fifo that never returns, must not be able to wedge or exhaust the watcher.
MAX_RULES_BYTES=2097152
MAX_RULES=500
MAX_RULE_FIELD=4096
MAX_RULE_ITEMS=100
SWEEP_SECONDS=900

# Suffixes of files still being written; always left alone, like hidden files.
INCOMPLETE_SUFFIXES=" part crdownload download partial tmp aria2 "

expand_home() {
  case "$1" in
    "~") printf '%s' "$HOME" ;;
    "~/"*) printf '%s%s' "$HOME" "${1#\~}" ;;
    *) printf '%s' "$1" ;;
  esac
}

log_line() { # log_line <text>  (watch mode also appends to the log file)
  printf '%s\n' "$1"
  [[ "${WATCH_MODE:-0}" == 1 ]] || return 0
  mkdir -p "$(dirname "$LOG_FILE")"
  if [[ -f "$LOG_FILE" && $(stat -c %s "$LOG_FILE" 2>/dev/null || echo 0) -gt 1048576 ]]; then
    mv -f "$LOG_FILE" "$LOG_FILE.old"
  fi
  printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$1" >> "$LOG_FILE"
}

# ---------- file helpers ----------

file_suffix() { # after the last dot, empty when there is none
  local name; name=$(basename "$1")
  [[ "$name" == *.* ]] && printf '%s' "${name##*.}"
}

complete_base() { # before the last dot ("archive.tar" for archive.tar.gz)
  local name; name=$(basename "$1")
  printf '%s' "${name%.*}"
}

should_ignore() { # 0 = ignore
  local path=$1 name suffix
  name=$(basename "$path")
  [[ -L "$path" || ! -f "$path" ]] && return 0
  [[ "$name" == .* ]] && return 0
  suffix=$(file_suffix "$path"); suffix=${suffix,,}
  [[ -n "$suffix" && "$INCOMPLETE_SUFFIXES" == *" $suffix "* ]] && return 0
  return 1
}

unique_path() { # first free variant of $1, inserting " 2", " 3", ... before the extension
  local path=$1
  [[ ! -e "$path" ]] && { printf '%s' "$path"; return; }
  local dir base suffix n candidate
  dir=$(dirname "$path")
  base=$(complete_base "$path")
  suffix=$(file_suffix "$path")
  [[ -n "$suffix" ]] && suffix=".$suffix"
  for ((n = 2; n < 10000; n++)); do
    candidate="$dir/$base $n$suffix"
    [[ ! -e "$candidate" ]] && { printf '%s' "$candidate"; return; }
  done
  printf '%s' "$path"
}

unique_dir_path() { # like unique_path, but dots are not extensions in folder names
  local path=$1 n candidate
  [[ ! -e "$path" ]] && { printf '%s' "$path"; return; }
  for ((n = 2; n < 10000; n++)); do
    candidate="$path $n"
    [[ ! -e "$candidate" ]] && { printf '%s' "$candidate"; return; }
  done
  printf '%s' "$path"
}

replace_tokens() { # replace_tokens <text> <file> <lower-ext: 0|1>
  local text=$1 path=$2 ext mtime
  ext=$(file_suffix "$path")
  [[ "$3" == 1 ]] && ext=${ext,,}
  mtime=$(stat -c %Y "$path" 2>/dev/null || date +%s)
  text=${text//\{name\}/$(complete_base "$path")}
  text=${text//\{ext\}/$ext}
  text=${text//\{date\}/$(date -d "@$mtime" '+%Y-%m-%d')}
  text=${text//\{year\}/$(date -d "@$mtime" '+%Y')}
  text=${text//\{month\}/$(date -d "@$mtime" '+%m')}
  text=${text//\{day\}/$(date -d "@$mtime" '+%d')}
  text=${text//\{today\}/$(date '+%Y-%m-%d')}
  printf '%s' "$text"
}

supplies_extension() { # does the pattern pick its own extension? ("{name}.md", "...{ext}")
  local pattern; pattern=$(printf '%s' "$1" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
  [[ "$pattern" == *"{ext}" ]] && return 0
  # A trailing ".2" from "{name} v1.2" is a version, not an extension: letters required.
  [[ "$pattern" =~ \.([A-Za-z0-9]{1,10})$ && "${BASH_REMATCH[1]}" =~ [A-Za-z] ]]
}

expand_pattern() { # expand_pattern <pattern> <file> — a rename target filename
  local pattern=$1 path=$2 result suffix
  result=$(replace_tokens "$pattern" "$path" 0 | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
  [[ -z "$result" ]] && { basename "$path"; return; }
  suffix=$(file_suffix "$path")
  if [[ -n "$suffix" ]] && ! supplies_extension "$pattern"; then
    local tail=${result: -$((${#suffix} + 1))}
    [[ "${tail,,}" != ".${suffix,,}" ]] && result="$result.$suffix"
  fi
  printf '%s' "$result"
}

# ---------- conditions ----------

condition_matches() { # condition_matches <type> <value> <file>
  local type=$1 value=$2 path=$3 name
  name=$(basename "$path")
  value=$(printf '%s' "$value" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')

  case "$type" in
    nameContains)
      [[ -n "$value" && "${name,,}" == *"${value,,}"* ]] ;;
    nameGlob)
      [[ -z "$value" ]] && return 1
      local lname=${name,,} lglob=${value,,}
      # shellcheck disable=SC2254  # the glob must stay unquoted to match
      [[ "$lname" == $lglob ]] ;;
    extension)
      local suffix wanted
      local -a wanted_list
      suffix=$(file_suffix "$path"); suffix=${suffix,,}
      # read -ra splits without pathname expansion, so a stray "*" in the
      # rule value can never glob the working directory.
      IFS=$', \t' read -ra wanted_list <<< "$value"
      for wanted in "${wanted_list[@]}"; do
        wanted=${wanted,,}
        [[ "$wanted" == "$suffix" || "$wanted" == ".$suffix" ]] && return 0
      done
      return 1 ;;
    contentContains)
      [[ -z "$value" ]] && return 1
      local suffix; suffix=$(file_suffix "$path"); suffix=${suffix,,}
      if [[ "$suffix" == pdf ]]; then
        command -v pdftotext >/dev/null || return 1
        timeout 10 pdftotext -q "$path" - 2>/dev/null | grep -iqF -- "$value"
      else
        head -c 4194304 -- "$path" 2>/dev/null | grep -iqaF -- "$value"
      fi ;;
    olderThanDays)
      local mtime cutoff
      mtime=$(stat -c %Y "$path" 2>/dev/null) || return 1
      cutoff=$(awk -v now="$(date +%s)" -v d="$value" \
        'BEGIN { if (d ~ /^[0-9]+(\.[0-9]+)?$/) printf "%d", now - d * 86400; else print "x" }')
      [[ "$cutoff" != x ]] && (( mtime < cutoff )) ;;
    sizeOverMb)
      local size; size=$(stat -c %s "$path" 2>/dev/null) || return 1
      awk -v s="$size" -v mb="$value" 'BEGIN { exit !(mb ~ /^[0-9]+(\.[0-9]+)?$/ && s > mb * 1048576) }' ;;
    sizeUnderMb)
      local size; size=$(stat -c %s "$path" 2>/dev/null) || return 1
      awk -v s="$size" -v mb="$value" 'BEGIN { exit !(mb ~ /^[0-9]+(\.[0-9]+)?$/ && s < mb * 1048576) }' ;;
    *) return 1 ;;
  esac
}

rule_matches() { # rule_matches <rule-json> <file>
  local rule=$1 path=$2 count matchAll i type value hit
  should_ignore "$path" && return 1
  count=$(jq -r '.conditions | length' <<< "$rule")
  (( count == 0 )) && return 0
  matchAll=$(jq -r '.matchAll != false' <<< "$rule")
  for ((i = 0; i < count; i++)); do
    type=$(jq -r ".conditions[$i].type // \"\"" <<< "$rule")
    value=$(jq -r ".conditions[$i].value // \"\"" <<< "$rule")
    if condition_matches "$type" "$value" "$path"; then hit=1; else hit=0; fi
    [[ "$matchAll" == true && $hit == 0 ]] && return 1
    [[ "$matchAll" == false && $hit == 1 ]] && return 0
  done
  [[ "$matchAll" == true ]]
}

# ---------- actions ----------

apply_rule() { # apply_rule <rule-json> <file> <dry-run: 0|1> — logs what happened
  local rule=$1 current=$2 dry=$3
  local rule_name short count i type dest pattern
  rule_name=$(jq -r '.name // "rule"' <<< "$rule")
  short=$(basename "$current")
  count=$(jq -r '.actions | length' <<< "$rule")

  for ((i = 0; i < count; i++)); do
    type=$(jq -r ".actions[$i].type // \"\"" <<< "$rule")
    dest=$(jq -r ".actions[$i].dest // \"\"" <<< "$rule")
    pattern=$(jq -r ".actions[$i].pattern // \"\"" <<< "$rule")

    case "$type" in
      move|copy)
        local verb dest_dir new_name target
        dest_dir=$(expand_home "$(replace_tokens "$(printf '%s' "$dest" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')" "$current" 1)")
        if [[ -z "$dest_dir" ]]; then
          log_line "error: [$rule_name] no destination folder set"; continue
        fi
        if [[ -n "$(printf '%s' "$pattern" | tr -d '[:space:]')" ]]; then
          new_name=$(expand_pattern "$pattern" "$current")
        else
          new_name=$(basename "$current")
        fi
        target="$dest_dir/$new_name"
        [[ "$target" -ef "$current" ]] && continue
        target=$(unique_path "$target")
        if [[ $dry == 1 ]]; then
          log_line "[$rule_name] $type $short → $target"
          [[ "$type" == move ]] && current=$target
          continue
        fi
        mkdir -p "$dest_dir" || { log_line "error: [$rule_name] could not create $dest_dir"; continue; }
        if [[ "$type" == move ]]; then verb=moved; mv -n -- "$current" "$target"; else verb=copied; cp -n -- "$current" "$target"; fi \
          || { log_line "error: [$rule_name] could not $type $short to $dest_dir"; continue; }
        log_line "[$rule_name] $verb $short → $target"
        [[ "$type" == move ]] && current=$target
        ;;

      rename)
        local new_name target
        new_name=$(expand_pattern "$pattern" "$current")
        [[ "$new_name" == "$(basename "$current")" ]] && continue
        target=$(unique_path "$(dirname "$current")/$new_name")
        if [[ $dry == 1 ]]; then
          log_line "[$rule_name] rename $(basename "$current") → $(basename "$target")"
          current=$target; continue
        fi
        mv -n -- "$current" "$target" \
          || { log_line "error: [$rule_name] could not rename $(basename "$current")"; continue; }
        log_line "[$rule_name] renamed $short → $(basename "$target")"
        current=$target
        ;;

      extract)
        command -v bsdtar >/dev/null \
          || { log_line "error: [$rule_name] bsdtar not found (install libarchive)"; continue; }
        local dest_dir listing top_count top_first base target
        dest_dir=$(expand_home "$(replace_tokens "$(printf '%s' "$dest" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')" "$current" 1)")
        [[ -z "$dest_dir" ]] && dest_dir=$(dirname "$current")
        # Refuse archives that could exhaust disk or memory before anything
        # is extracted: cap the entry count and the declared decompressed
        # total. awk drains the pipe so pipefail still reports bsdtar's own
        # failures.
        local guard entry_count total_size
        guard=$(timeout 30 bsdtar -tvf "$current" 2>/dev/null \
          | awk '{ n = NR; if ($5 ~ /^[0-9]+$/) s += $5 } END { printf "%d %.0f\n", n, s }') \
          || { log_line "error: [$rule_name] could not read $short (not an archive?)"; continue; }
        entry_count=${guard%% *}
        total_size=${guard##* }
        if (( entry_count == 0 )) || (( entry_count > 20000 )) || (( total_size > 8589934592 )); then
          log_line "error: [$rule_name] refusing $short: $entry_count entries, $total_size bytes decompressed is over the safety cap"
          continue
        fi
        # awk caps rows and bytes of listing held in memory while still
        # draining the pipe.
        listing=$(timeout 30 bsdtar -tf "$current" 2>/dev/null \
          | awk '{ if (NR <= 20000 && bytes < 2000000) { line = substr($0, 1, 4096); print line; bytes += length(line) + 1 } }') \
          || { log_line "error: [$rule_name] could not read $short (not an archive?)"; continue; }
        # Top-level entries decide the shape: one fresh entry extracts in
        # place, anything else goes into a folder named after the archive.
        mapfile -t tops < <(printf '%s\n' "$listing" | sed 's#/.*##' | sed '/^\.\?$/d' | sort -u)
        top_count=${#tops[@]}
        top_first=${tops[0]:-}
        base=$(complete_base "$current")
        [[ "${base,,}" == *.tar ]] && base=${base%.*}
        [[ -z "$base" ]] && base=$(basename "$current")
        if (( top_count == 1 )) && [[ ! -e "$dest_dir/$top_first" ]]; then
          target=$dest_dir
        else
          target=$(unique_dir_path "$dest_dir/$base")
        fi
        if [[ $dry == 1 ]]; then
          log_line "[$rule_name] extract $short → $target"; continue
        fi
        mkdir -p "$target" || { log_line "error: [$rule_name] could not create $target"; continue; }
        # -k never overwrites, so a re-run can't clobber extracted files.
        timeout 120 bsdtar -x -k -f "$current" -C "$target" 2>/dev/null \
          || { log_line "error: [$rule_name] could not extract $short"; continue; }
        log_line "[$rule_name] extracted $short → $target"
        # $current still points at the archive: a following trash/delete bins it.
        ;;

      trash)
        if [[ $dry == 1 ]]; then log_line "[$rule_name] trash $(basename "$current")"; return 0; fi
        gio trash -- "$current" \
          || { log_line "error: [$rule_name] could not trash $(basename "$current")"; continue; }
        log_line "[$rule_name] trashed $(basename "$current")"
        return 0
        ;;

      delete)
        if [[ $dry == 1 ]]; then log_line "[$rule_name] delete $(basename "$current")"; return 0; fi
        rm -f -- "$current" \
          || { log_line "error: [$rule_name] could not delete $(basename "$current")"; continue; }
        log_line "[$rule_name] deleted $(basename "$current")"
        return 0
        ;;
    esac
  done
}

# ---------- runners ----------

# Reads the rules file through a single descriptor and caps it before jq is
# ever handed the contents.
#
# Every property is checked on the open descriptor rather than re-checked by
# pathname, so replacing the file between the check and the read cannot change
# what was validated. A symlink is tolerated - keeping a config in a dotfiles
# repo is normal - but only when the link and its target both belong to the
# user running this, and the target must still be a regular file: a fifo or a
# device would otherwise hang the watcher on open.
read_rules_raw() {
  local fd info kind owner link_owner content bytes
  # A missing file is the normal first-run state, not something to complain
  # about. Diagnostics go to stderr because this function's stdout is data.
  [[ -e "$RULES_FILE" ]] || return 1

  link_owner=$(stat -c '%u' "$RULES_FILE" 2>/dev/null) || return 1
  if [[ $link_owner != "$UID" ]]; then
    log_line "rules file refused: not owned by this user" >&2
    return 1
  fi

  # Type is checked before the open, not only after it: opening a fifo blocks
  # until a writer shows up, which would hang the watcher before any check on
  # the descriptor could run. This test follows symlinks, so a config kept in a
  # dotfiles repo still resolves; the descriptor check below is what actually
  # decides, and it cannot be raced after the fact.
  if [[ ! -f "$RULES_FILE" ]]; then
    log_line "rules file refused: not a regular file" >&2
    return 1
  fi

  # The braces matter: `exec ... 2>/dev/null` on its own would point this
  # shell's stderr at /dev/null for good, silencing every later diagnostic.
  # Grouped, the redirection covers only the open, and the descriptor still
  # lands in this shell.
  if ! { exec {fd}<"$RULES_FILE"; } 2>/dev/null; then
    log_line "rules file refused: cannot open" >&2
    return 1
  fi

  info=$(stat -L -c '%F|%u' "/proc/self/fd/$fd" 2>/dev/null)
  kind=${info%%|*}
  owner=${info##*|}
  if [[ $kind != "regular file" || $owner != "$UID" ]]; then
    exec {fd}<&-
    log_line "rules file refused: not a regular file owned by this user" >&2
    return 1
  fi

  # One byte past the ceiling: if that byte arrives the file is over the limit,
  # and the read itself never pulls in more than the ceiling either way.
  content=$(head -c $((MAX_RULES_BYTES + 1)) <&"$fd")
  exec {fd}<&-

  bytes=$(printf '%s' "$content" | wc -c)
  if (( bytes > MAX_RULES_BYTES )); then
    log_line "rules file refused: larger than $MAX_RULES_BYTES bytes" >&2
    return 1
  fi

  printf '%s' "$content"
}

# Caps the parsed shape as well as the byte count: a file can sit under the
# ceiling and still carry a hundred thousand rules or one absurd field.
load_rules() {
  local raw
  raw=$(read_rules_raw) || { echo '[]'; return; }
  printf '%s' "$raw" | jq -c \
    --argjson max "$MAX_RULES" --argjson items "$MAX_RULE_ITEMS" --argjson flen "$MAX_RULE_FIELD" '
      (.rules // [])
      | if type == "array" then . else [] end
      | [ .[] | select(type == "object") ][:$max]
      | map(walk(
          if type == "string" then .[:$flen]
          elif type == "array" then .[:$items]
          else . end
        ))
    ' 2>/dev/null || echo '[]'
}

run_folder() { # run_folder <folder> <dry-run> [only-rule-id]
  local folder dry=$2 only=${3:-} rules entry rule rule_folder
  folder=$(expand_home "$1")
  [[ -d "$folder" ]] || return 0
  rules=$(load_rules)

  while IFS= read -r -d '' entry; do
    should_ignore "$entry" && continue
    while IFS= read -r rule; do
      [[ -z "$rule" ]] && continue
      [[ $(jq -r '.enabled != false' <<< "$rule") == true ]] || continue
      if [[ -n "$only" ]]; then
        [[ $(jq -r '.id // ""' <<< "$rule") == "$only" ]] || continue
      fi
      rule_folder=$(expand_home "$(jq -r '.folder // "" | gsub("^\\s+|\\s+$"; "")' <<< "$rule")")
      [[ "$rule_folder" == "$folder" ]] || continue
      rule_matches "$rule" "$entry" || continue
      apply_rule "$rule" "$entry" "$dry"
      break  # first matching rule wins for this file
    done < <(jq -c '.[]' <<< "$rules")
  done < <(find "$folder" -maxdepth 1 -type f -print0 2>/dev/null)
}

enabled_folders() {
  load_rules | jq -r '.[] | select(.enabled != false) | .folder // "" | gsub("^\\s+|\\s+$"; "")' \
    | while IFS= read -r folder; do
        [[ -n "$folder" ]] || continue
        folder=$(expand_home "$folder")
        [[ -d "$folder" ]] && printf '%s\n' "$folder"
      done | sort -u
}

folder_settled() { # any non-ignored file touched moments ago may be mid-download
  local folder=$1 cutoff entry mtime
  cutoff=$(( $(date +%s) - SETTLE_SECONDS ))
  while IFS= read -r -d '' entry; do
    should_ignore "$entry" && continue
    mtime=$(stat -c %Y "$entry" 2>/dev/null || echo 0)
    (( mtime > cutoff )) && return 1
  done < <(find "$folder" -maxdepth 1 -type f -print0 2>/dev/null)
  return 0
}

sweep() { # sweep <dry-run>
  local folder
  while IFS= read -r folder; do
    run_folder "$folder" "$1"
  done < <(enabled_folders)
}

watch() {
  WATCH_MODE=1
  # The bar instantiates the widget once per monitor, so several watchers can
  # spawn; only one holds the lock, the rest stand by and take over if it dies.
  local lock="${XDG_RUNTIME_DIR:-/tmp}/omatidy-watch.lock"
  exec 9>"$lock"
  until flock -n 9; do sleep 30; done
  mkdir -p "$(dirname "$RULES_FILE")"
  log_line "watcher started ($(load_rules | jq 'length') rules)"
  local -a targets
  while true; do
    mapfile -t targets < <(enabled_folders)
    sweep 0
    # One-shot wait: any event in a watched folder, a rules.json edit, or the
    # periodic sweep timeout wakes the loop; a settle pause follows events so
    # fresh downloads are complete before rules touch them.
    if command -v inotifywait >/dev/null && (( ${#targets[@]} > 0 )); then
      inotifywait -q -q -t "$SWEEP_SECONDS" -e create,moved_to,close_write,modify \
        "${targets[@]}" "$(dirname "$RULES_FILE")" >/dev/null 2>&1
      local status=$?
      (( status == 2 )) || sleep "$SETTLE_SECONDS"   # 2 = timeout, no settle needed
      local tries=0
      while (( tries < 40 )); do
        local all_settled=1 folder
        for folder in "${targets[@]}"; do
          folder_settled "$folder" || { all_settled=0; break; }
        done
        (( all_settled )) && break
        sleep "$SETTLE_SECONDS"; (( tries++ ))
      done
    else
      sleep 60  # no inotifywait: plain polling
    fi
  done
}

# ---------- CLI ----------

cmd=${1:-}
shift || true
dry=0
for arg in "$@"; do [[ "$arg" == --dry-run ]] && dry=1; done

case "$cmd" in
  sweep) sweep "$dry" ;;
  run-folder) run_folder "${1:?usage: omatidy.sh run-folder <folder> [--dry-run]}" "$dry" ;;
  run-rule)
    id=${1:?usage: omatidy.sh run-rule <rule-id> [--dry-run]}
    folder=$(load_rules | jq -r --arg id "$id" '.[] | select(.id == $id) | .folder // ""')
    [[ -n "$folder" ]] && run_folder "$folder" "$dry" "$id"
    ;;
  watch) watch ;;
  *)
    sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//'
    exit 64
    ;;
esac
