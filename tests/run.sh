#!/bin/bash
# Engine test suite. Run: tests/run.sh — prints PASS/FAIL per case, exits
# non-zero on any failure. Mirrors the omatidy Qt app's engine tests.

set -u
here=$(cd "$(dirname "$0")" && pwd)
engine="$here/../scripts/omatidy.sh"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

pass=0; fail=0
check() { # check <name> <condition...>
  local name=$1; shift
  if "$@"; then echo "PASS $name"; ((pass++)); else echo "FAIL $name"; ((fail++)); fi
}
not() { ! "$@"; }
run_engine() { OMATIDY_RULES="$RULES" OMATIDY_LOG="$work/log" bash "$engine" "$@"; }

# source the engine's functions directly for unit-level checks
# shellcheck disable=SC1090
OMATIDY_RULES=/dev/null source <(sed '/^# ---------- CLI/,$d' "$engine")

mkfile() { mkdir -p "$(dirname "$1")"; printf '%s' "${2:-hello}" > "$1"; }

# ---- expandPatternTokens
mkfile "$work/invoice-acme.pdf"
date=$(date -d "@$(stat -c %Y "$work/invoice-acme.pdf")" '+%Y-%m-%d')
check "expand pattern tokens" \
  [ "$(expand_pattern '{date} {name}' "$work/invoice-acme.pdf")" = "$date invoice-acme.pdf" ]
check "empty pattern keeps filename" \
  [ "$(expand_pattern '' "$work/invoice-acme.pdf")" = "invoice-acme.pdf" ]

# ---- expandPatternKeepsExtension
mkfile "$work/report.pdf"
check "explicit {ext} kept" [ "$(expand_pattern '{name}.{ext}' "$work/report.pdf")" = "report.pdf" ]
check "dropped extension restored" [ "$(expand_pattern 'renamed' "$work/report.pdf")" = "renamed.pdf" ]

# ---- patternChangesExtension
mkfile "$work/notes.txt"
check "pattern changes extension" [ "$(expand_pattern '{name}.md' "$work/notes.txt")" = "notes.md" ]
mkfile "$work/plan.pdf"
check "trailing version is not an extension" \
  [ "$(expand_pattern '{name} v1.2' "$work/plan.pdf")" = "plan v1.2.pdf" ]

# ---- uniquePathCounts
mkfile "$work/taken.txt"
check "unique path counts" [ "$(unique_path "$work/taken.txt")" = "$work/taken 2.txt" ]
check "free path untouched" [ "$(unique_path "$work/free.txt")" = "$work/free.txt" ]

# ---- conditions
mkfile "$work/a.PDF"
check "extension matches case-insensitively" condition_matches extension "pdf, docx" "$work/a.PDF"
mkfile "$work/a.txt"
check "extension rejects others" not condition_matches extension "pdf, docx" "$work/a.txt"
mkfile "$work/arch.iso"
check "glob matches" condition_matches nameGlob "*.iso" "$work/arch.iso"
mkfile "$work/arch.iso.txt"
check "glob anchors" not condition_matches nameGlob "*.iso" "$work/arch.iso.txt"
mkfile "$work/old.zip"
touch -d "10 days ago" "$work/old.zip"
check "older-than hits" condition_matches olderThanDays 7 "$work/old.zip"
check "older-than respects window" not condition_matches olderThanDays 30 "$work/old.zip"
mkfile "$work/body.txt" "the invoice total"
check "content contains" condition_matches contentContains invoice "$work/body.txt"
check "content miss" not condition_matches contentContains receipt "$work/body.txt"

# ---- anyVersusAll
mkfile "$work/invoice.txt"
all_rule='{"matchAll":true,"conditions":[{"type":"nameContains","value":"invoice"},{"type":"extension","value":"pdf"}]}'
any_rule='{"matchAll":false,"conditions":[{"type":"nameContains","value":"invoice"},{"type":"extension","value":"pdf"}]}'
check "all requires every condition" not rule_matches "$all_rule" "$work/invoice.txt"
check "any needs just one" rule_matches "$any_rule" "$work/invoice.txt"

# ---- ignoresPartialDownloads
mkfile "$work/movie.mkv.part"
mkfile "$work/.hidden"
mkfile "$work/fine.pdf"
check "ignores .part" should_ignore "$work/movie.mkv.part"
check "ignores hidden" should_ignore "$work/.hidden"
check "keeps normal files" not should_ignore "$work/fine.pdf"

# ---- moveRenamesWithPattern (full run through rules.json)
src="$work/src1"; dst="$work/dst1"
mkfile "$src/acme invoice.pdf" "invoice body"
date=$(date -d "@$(stat -c %Y "$src/acme invoice.pdf")" '+%Y-%m-%d')
RULES="$work/rules1.json"
jq -n --arg f "$src" --arg d "$dst" '{rules:[{id:"r1",name:"Invoices",enabled:true,folder:$f,matchAll:true,
  conditions:[{type:"nameContains",value:"invoice"}],
  actions:[{type:"move",dest:$d,pattern:"{date} {name}"}]}]}' > "$RULES"
run_engine run-folder "$src" >/dev/null
check "move renames with pattern" [ -f "$dst/$date acme invoice.pdf" ]
check "source is gone" [ ! -e "$src/acme invoice.pdf" ]

# ---- destinationExpandsTokens
src="$work/src2"; dst="$work/dst2"
mkfile "$src/slides.PDF"
RULES="$work/rules2.json"
jq -n --arg f "$src" --arg d "$dst/{ext}" '{rules:[{id:"r1",name:"Sort",enabled:true,folder:$f,matchAll:true,
  conditions:[],actions:[{type:"move",dest:$d,pattern:""}]}]}' > "$RULES"
run_engine run-folder "$src" >/dev/null
check "destination expands {ext} lowercased" [ -f "$dst/pdf/slides.PDF" ]

# ---- firstMatchingRuleWins
src="$work/src3"; a="$work/dstA"; b="$work/dstB"
mkfile "$src/doc.pdf" x
RULES="$work/rules3.json"
jq -n --arg f "$src" --arg a "$a" --arg b "$b" '{rules:[
  {id:"rA",name:"A",enabled:true,folder:$f,matchAll:true,conditions:[{type:"extension",value:"pdf"}],actions:[{type:"move",dest:$a,pattern:""}]},
  {id:"rB",name:"B",enabled:true,folder:$f,matchAll:true,conditions:[{type:"extension",value:"pdf"}],actions:[{type:"move",dest:$b,pattern:""}]}]}' > "$RULES"
run_engine run-folder "$src" >/dev/null
check "first matching rule wins" [ -f "$a/doc.pdf" ]
check "second rule skipped" [ ! -e "$b/doc.pdf" ]

# ---- extractIntoSubfolder (+ archive left for a chained action)
src="$work/src4"
mkfile "$src/a.txt" payload; mkfile "$src/b.txt" payload
(cd "$src" && bsdtar -cf bundle.tar a.txt b.txt && rm a.txt b.txt)
RULES="$work/rules4.json"
jq -n --arg f "$src" '{rules:[{id:"r1",name:"Unpack",enabled:true,folder:$f,matchAll:true,
  conditions:[{type:"extension",value:"tar"}],actions:[{type:"extract",dest:"",pattern:""}]}]}' > "$RULES"
run_engine run-folder "$src" >/dev/null
check "loose entries land in archive-named folder" [ -f "$src/bundle/a.txt" ]
check "second entry too" [ -f "$src/bundle/b.txt" ]
check "archive kept for chained trash" [ -f "$src/bundle.tar" ]

# ---- extractSingleEntryInPlace
src="$work/src5"
mkfile "$src/only.txt" payload
(cd "$src" && bsdtar -cf single.tar only.txt && rm only.txt)
RULES="$work/rules5.json"
jq -n --arg f "$src" '{rules:[{id:"r1",name:"Unpack",enabled:true,folder:$f,matchAll:true,
  conditions:[{type:"extension",value:"tar"}],actions:[{type:"extract",dest:"",pattern:""}]}]}' > "$RULES"
run_engine run-folder "$src" >/dev/null
check "single fresh entry extracts in place" [ -f "$src/only.txt" ]
check "no stray subfolder" [ ! -e "$src/single/only.txt" ]

# ---- extract collision keeps versioned folder names intact
src="$work/src10"
mkfile "$src/x.txt" p; mkfile "$src/y.txt" p
(cd "$src" && bsdtar -cf "tool-1.0.6.tar" x.txt y.txt && rm x.txt y.txt)
mkdir -p "$src/tool-1.0.6"   # target name already taken
RULES="$work/rules10.json"
jq -n --arg f "$src" '{rules:[{id:"r1",name:"Unpack",enabled:true,folder:$f,matchAll:true,
  conditions:[{type:"extension",value:"tar"}],actions:[{type:"extract",dest:"",pattern:""}]}]}' > "$RULES"
run_engine run-folder "$src" >/dev/null
check "dir collision appends counter after full name" [ -f "$src/tool-1.0.6 2/x.txt" ]

# ---- extract + delete chain (the classic "unzip and bin the zip")
src="$work/src6"
mkfile "$src/c.txt" payload; mkfile "$src/d.txt" payload
(cd "$src" && bsdtar --format zip -cf pack.zip c.txt d.txt && rm c.txt d.txt)
RULES="$work/rules6.json"
jq -n --arg f "$src" '{rules:[{id:"r1",name:"Unzip",enabled:true,folder:$f,matchAll:true,
  conditions:[{type:"extension",value:"zip"}],actions:[{type:"extract",dest:"",pattern:""},{type:"delete",dest:"",pattern:""}]}]}' > "$RULES"
run_engine run-folder "$src" >/dev/null
check "zip extracted" [ -f "$src/pack/c.txt" ]
check "zip deleted after extract" [ ! -e "$src/pack.zip" ]

# ---- dry run touches nothing
src="$work/src7"
mkfile "$src/keep.pdf"
RULES="$work/rules7.json"
jq -n --arg f "$src" '{rules:[{id:"r1",name:"Dry",enabled:true,folder:$f,matchAll:true,
  conditions:[],actions:[{type:"delete",dest:"",pattern:""}]}]}' > "$RULES"
out=$(run_engine run-folder "$src" --dry-run)
check "dry run reports" grep -q "delete keep.pdf" <<< "$out"
check "dry run touches nothing" [ -f "$src/keep.pdf" ]

# ---- run-rule targets one rule only
src="$work/src8"; dst="$work/dst8"
mkfile "$src/one.txt"
RULES="$work/rules8.json"
jq -n --arg f "$src" --arg d "$dst" '{rules:[
  {id:"other",name:"Other",enabled:true,folder:$f,matchAll:true,conditions:[],actions:[{type:"delete",dest:"",pattern:""}]},
  {id:"mine",name:"Mine",enabled:true,folder:$f,matchAll:true,conditions:[],actions:[{type:"move",dest:$d,pattern:""}]}]}' > "$RULES"
run_engine run-rule mine >/dev/null
check "run-rule runs only that rule" [ -f "$dst/one.txt" ]

# ---- hostile filenames are data, never code
src="$work/srcH"; dst="$work/dstH"
evil='$(touch injected) `touch ticked` ; rm -rf x.pdf'
mkfile "$src/$evil"
RULES="$work/rulesH.json"
jq -n --arg f "$src" --arg d "$dst" '{rules:[{id:"r1",name:"Hostile",enabled:true,folder:$f,matchAll:true,
  conditions:[{type:"extension",value:"pdf"}],actions:[{type:"move",dest:$d,pattern:"{date} {name}"}]}]}' > "$RULES"
run_engine run-folder "$src" >/dev/null
check "hostile filename moved intact" bash -c "ls \"$dst\" | grep -qF 'rm -rf x.pdf'"
check "no command injection via filename" \
  bash -c "[ ! -e '$src/injected' ] && [ ! -e injected ] && [ ! -e '$work/injected' ]"
check "no backtick execution via filename" \
  bash -c "[ ! -e '$src/ticked' ] && [ ! -e ticked ] && [ ! -e '$work/ticked' ]"

# ---- glob metacharacters in rule values do not expand
src="$work/srcG"; mkfile "$src/a.txt"
check "stray glob in extension rule stays literal" not condition_matches extension "*" "$src/a.txt"

# ---- traversal archives are refused by extraction
if command -v python3 >/dev/null; then
  src="$work/srcT"; mkdir -p "$src"
  python3 - "$src/evil.tar" <<'EOF'
import io, sys, tarfile
t = tarfile.open(sys.argv[1], "w")
info = tarfile.TarInfo("../escaped.txt"); data = b"escaped"
info.size = len(data); t.addfile(info, io.BytesIO(data))
t.close()
EOF
  RULES="$work/rulesT.json"
  jq -n --arg f "$src" '{rules:[{id:"r1",name:"Trap",enabled:true,folder:$f,matchAll:true,
    conditions:[{type:"extension",value:"tar"}],actions:[{type:"extract",dest:"",pattern:""}]}]}' > "$RULES"
  out=$(run_engine run-folder "$src" 2>&1)
  check "traversal archive reported as error" grep -q "error:" <<< "$out"
  check "traversal payload did not escape" \
    bash -c "[ ! -e '$src/escaped.txt' ] && [ ! -e '$work/escaped.txt' ]"
else
  echo "SKIP traversal archive tests (python3 not available)"
fi

# ---- disabled rules are skipped
src="$work/src9"
mkfile "$src/stay.txt"
RULES="$work/rules9.json"
jq -n --arg f "$src" '{rules:[{id:"r1",name:"Off",enabled:false,folder:$f,matchAll:true,
  conditions:[],actions:[{type:"delete",dest:"",pattern:""}]}]}' > "$RULES"
run_engine run-folder "$src" >/dev/null
check "disabled rules are skipped" [ -f "$src/stay.txt" ]

# ---- rules file is read under a descriptor with hard ceilings
# The engine re-reads this file on every sweep, run and watch tick, so a file
# swapped for something enormous or unreadable must not wedge or exhaust it.
LOG_FILE="$work/guard-log"

RULES_FILE="$work/huge.json"
{ printf '{"rules":[{"id":"r1","name":"'; head -c 3000000 /dev/zero | tr '\0' 'x'; printf '"}]}'; } > "$RULES_FILE"
check "an oversized rules file is refused" [ "$(load_rules 2>"$work/err")" = "[]" ]
check "and the refusal says why" grep -q "larger than" "$work/err"
check "the refusal never reaches stdout" [ "$(load_rules 2>/dev/null)" = "[]" ]

# Opening a fifo blocks until a writer appears, so this must be refused without
# ever opening it - a hang here would wedge the watcher, not just this read.
RULES_FILE="$work/fifo.json"
mkfifo "$RULES_FILE"
check "a fifo in place of the rules file is refused promptly" \
  [ "$(timeout 5 bash -c "$(declare -f log_line read_rules_raw load_rules); RULES_FILE='$RULES_FILE' load_rules" 2>/dev/null)" = "[]" ]
rm -f "$RULES_FILE"

RULES_FILE="$work"
check "a directory in place of the rules file is refused" [ "$(load_rules 2>/dev/null)" = "[]" ]

RULES_FILE="$work/many.json"
jq -n '{rules: [range(900) | {id: ("r" + (. | tostring)), name: "x"}]}' > "$RULES_FILE"
check "the rule count is capped in the engine" [ "$(load_rules | jq 'length')" = "500" ]

RULES_FILE="$work/longfield.json"
jq -n '{rules: [{id: "r1", name: ("x" * 9000)}]}' > "$RULES_FILE"
check "an absurd field is truncated in the engine" \
  [ "$(load_rules | jq -r '.[0].name | length')" = "4096" ]

RULES_FILE="$work/longarray.json"
jq -n '{rules: [{id: "r1", conditions: [range(400) | {type: "extension", value: "pdf"}]}]}' > "$RULES_FILE"
check "an absurd nested array is truncated in the engine" \
  [ "$(load_rules | jq -r '.[0].conditions | length')" = "100" ]

RULES_FILE="$work/notarray.json"
printf '%s' '{"rules": {"nope": true}}' > "$RULES_FILE"
check "a non-array rules value yields nothing" [ "$(load_rules)" = "[]" ]

RULES_FILE="$work/garbage.json"
printf '%s' 'not json at all' > "$RULES_FILE"
check "unparseable rules yield nothing" [ "$(load_rules)" = "[]" ]

# O_NOFOLLOW: a symlink at the final component is refused rather than resolved,
# so a swap to a link pointing at some other same-owner file cannot be smuggled
# past the checks.
jq -n '{rules:[{id:"r1",name:"Real"}]}' > "$work/real-rules.json"
RULES_FILE="$work/linked.json"
ln -sf "$work/real-rules.json" "$RULES_FILE"
check "a symlinked rules file is refused, not followed" [ "$(load_rules 2>/dev/null)" = "[]" ]

# Only the final component is governed, so keeping the whole config directory
# in a dotfiles repo still works.
mkdir -p "$work/dotfiles/omatidy"
jq -n '{rules:[{id:"r1",name:"ViaDir"}]}' > "$work/dotfiles/omatidy/rules.json"
ln -sfn "$work/dotfiles/omatidy" "$work/linkeddir"
RULES_FILE="$work/linkeddir/rules.json"
check "a symlinked config directory still loads" [ "$(load_rules | jq -r '.[0].name')" = "ViaDir" ]

# The open cannot be made to hang, whether the fifo is swapped in directly or
# hidden behind a link.
RULES_FILE="$work/swap.json"
mkfifo "$RULES_FILE"
start=$(date +%s)
timeout 8 bash -c "$(declare -f log_line read_rules_raw load_rules); BOUNDED_READ_PY='$BOUNDED_READ_PY' MAX_RULES_BYTES=$MAX_RULES_BYTES MAX_RULES=$MAX_RULES MAX_RULE_ITEMS=$MAX_RULE_ITEMS MAX_RULE_FIELD=$MAX_RULE_FIELD RULES_FILE='$RULES_FILE' load_rules" >/dev/null 2>&1
rc=$?
elapsed=$(( $(date +%s) - start ))
check "a fifo swapped in cannot block the open" [ "$rc" != 124 ] && [ "$elapsed" -lt 5 ]
rm -f "$RULES_FILE"

RULES_FILE="$work/missing.json"
check "a missing rules file yields nothing" [ "$(load_rules)" = "[]" ]

echo
echo "Totals: $pass passed, $fail failed"
exit $((fail > 0))
