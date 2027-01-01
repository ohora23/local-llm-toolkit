#!/usr/bin/env bash
# oc-run.sh — Claude Code -> opencode(로컬 hrvl Qwen3.6) 코드 노동 위임.
#   oc-run.sh [-C <dir>] [-c] [--check "<cmd>" [--rounds N]] [--review] "<task>"
#       -C 작업 디렉터리(기본 .), -c 직전 세션 이어가기
#       --check: 끝난 뒤 래퍼가 통과 기준 명령을 직접 실행, 실패하면 출력 끝 60줄을 같은 세션에 돌려주며 최대 N번(기본 3) 수정
#       --mutate N: 체크 통과 후 모델이 그럴듯한 버그 N개를 하나씩 심고 래퍼가 체크를 돌려 살아남는지 본다(체크 강도 시험, 파일은 매번 복구)
#       --review: 체크 통과 후 읽기 전용 'plan' 세션이 diff를 task와 대조(PASS/FAIL), FAIL이면 지적 사항으로 1회 수정
#       --context FILE: planning-session background (see MASTER_ORCA/ctx-eval/ctx-bundle.py)
#       ~/.config/opencode/facts/<repo>.md 가 있으면 "검증된 사실"로 task 앞에 붙인다(OC_FACTS로 경로 지정)
#   env: OC_TIMEOUT(전체 초, 기본 1800) OC_IDLE(진행 없음 허용 초, 기본 600) OC_TAIL(출력 꼬리 줄수, 기본 15) OC_MODEL
#   exit: 0 완료 · 5 하네스(--check) 없음 → 거부(OC_ALLOW_NOCHECK=1은 실험 전용) · 2 디렉터리 없음 · 3 hrvl 분리/불통/명세 경로 문제 → Claude가 직접 수행 · 4 정지(OC_IDLE 동안 진행 없음) · 124 시간 초과
#   every exit (2 and 3 included) appends one JSON line to ~/.local/state/llm/oc-runs.jsonl; logs live in
#   ~/.local/state/llm/oc-run-logs/ (older than 30 days are deleted at the next run)
#   oc-run.sh [-C <dir>] --verdict <ok|rework|fail> "reason" [<log path>|last]
#       record the review of a run (rc=0 is not success: a run can end 0 with the goal missed) as a
#       {"kind":"verdict"} line in the same jsonl; default target = the latest run started in dir. No hrvl, no task.
#   oc-run.sh --stats [days]    runs of the last N days (default 14): rc, verdict (ok/rework/fail/none), mean secs
# --pure: 플러그인 없이 실행(플러그인 포함 시작 무응답 2/9 관찰). opencode는 hrvl 로컬 모델만 쓴다(Claude 연결 없음).
# 명세는 인라인 또는 저장소 안 파일로. Claude 임시 디렉터리(/tmp/claude-*) 경로는 opencode가 못 읽어 30분 정지로 이어졌다(2026-09-27).
set -uo pipefail
dir=.; cont=(); continued=false; check=""; rounds=3; review=false; mutate=0; ctxfile=""
while [ $# -gt 1 ]; do
  case "$1" in -C) dir="$2"; shift 2;; -c|--continue) cont=(--continue); continued=true; shift;;
    --check) check="$2"; shift 2;; --rounds) rounds="$2"; shift 2;; --review) review=true; shift;; --mutate) mutate="$2"; shift 2;; --context) ctxfile="$2"; shift 2;; *) break;; esac
done
STATE="${XDG_STATE_HOME:-$HOME/.local/state}/llm"; LOGS="$STATE/oc-run-logs"; mkdir -p "$LOGS"
case "${1:-}" in
--verdict|--stats)
  # bookkeeping only: no hrvl check, no opencode. --verdict needs a dir to pick the latest run from.
  [ "$1" = --verdict ] && { cd "$dir" || { echo "no such dir: $dir" >&2; exit 2; }; }
  MODE="$1" V="${2:-}" REASON="${3:-}" TARGET="${4:-last}" DIR="$(pwd)" python3 - "$STATE/oc-runs.jsonl" <<'PY'
import os, sys, json, datetime
e = os.environ; path = sys.argv[1]
now = datetime.datetime.now().astimezone()
rows = []
if os.path.exists(path):
    for line in open(path):
        try: rows.append(json.loads(line))
        except ValueError: pass
if e["MODE"] == "--verdict":
    v = e["V"]
    if v not in ("ok", "rework", "fail"):
        sys.exit("verdict must be ok, rework or fail (got %r)" % v)
    if not e["REASON"]:
        sys.exit('a reason is required: --verdict %s "why"' % v)
    runs = [r for r in rows if "kind" not in r and r.get("log")]
    if e["TARGET"] != "last": runs = [r for r in runs if r["log"] == e["TARGET"]]
    else: runs = [r for r in runs if r.get("dir") == e["DIR"]]
    if not runs: sys.exit("no run found (dir %s, target %s)" % (e["DIR"], e["TARGET"]))
    run = runs[-1]
    rec = {"ts": now.isoformat(timespec="seconds"), "kind": "verdict", "log": run["log"],
           "dir": run["dir"], "verdict": v, "reason": e["REASON"]}
    open(path, "a").write(json.dumps(rec, ensure_ascii=False) + "\n")
    print("verdict %s recorded for run %s (%s)" % (v, run["ts"], run["log"]))
else:
    days = int(e["V"] or 14)
    since = now - datetime.timedelta(days=days)
    def ts(r): return datetime.datetime.fromisoformat(r["ts"])
    runs = [r for r in rows if "kind" not in r and ts(r) >= since]
    asks = [r for r in rows if r.get("kind") == "ask" and ts(r) >= since]
    verdict = {}  # log -> latest verdict
    for r in rows:
        if r.get("kind") == "verdict": verdict[r["log"]] = r["verdict"]
    print("oc-run stats, last %d days: %d runs, %d asks" % (days, len(runs), len(asks)))
    if runs:
        rc = {}
        for r in runs: rc[r["rc"]] = rc.get(r["rc"], 0) + 1
        print("  rc:      " + "  ".join("%s=%d" % kv for kv in sorted(rc.items())))
        vd = {"ok": 0, "rework": 0, "fail": 0, "none": 0}
        for r in runs: vd[verdict.get(r.get("log"), "none")] += 1
        print("  verdict: " + "  ".join("%s=%d" % kv for kv in vd.items()))
        print("  secs:    mean %.0f  (max %d)" % (sum(r["secs"] for r in runs) / len(runs), max(r["secs"] for r in runs)))
    if asks:
        print("  ask:     mean %.0f s, %.0f chars" % (sum(r["secs"] for r in asks) / len(asks), sum(r["prompt_chars"] for r in asks) / len(asks)))
PY
  exit $? ;;
esac
task="${1:?usage: oc-run.sh [-C dir] [-c] \"task\"}"
# harness is mandatory for code delegation (user rule 2026-11-12): no --check -> refuse with 5, nothing runs.
# -c continuations and OC_ALLOW_NOCHECK=1 (experiments only) are exempt.
if [ -z "$check" ] && ! $continued && [ -z "${OC_ALLOW_NOCHECK:-}" ]; then
  echo "== refused: hrvl code delegation requires a harness — oc-run.sh -C <repo> --check \"<acceptance cmd>\" --review \"<task>\""
  echo "   (split the task so one check can verify it; see the local-delegate skill, spec template 1-1/1-2)"
  exit 5
fi
find "$LOGS" -type f -mtime +30 -delete 2>/dev/null
# PID suffix: two runs started in the same second used to share (and clobber) one log
start=$(date +%s); ts=$(date +%Y%m%d-%H%M%S)-$$; log="$LOGS/oc-run.$ts.log"; elog="$LOGS/oc-run.$ts.err"
absdir=""
finish() {  # finish <rc>: one JSON line per run, on every exit path, then exit
  local rc=$1 changed=0
  [ -n "$absdir" ] && git rev-parse --is-inside-work-tree >/dev/null 2>&1 &&
    changed=$(( $(git diff --name-only | wc -l) + $(git status --short | grep '^??' | grep -vc -e __pycache__ -e '\.log$') ))
  RC=$rc SECS=$(( $(date +%s) - start )) DIR="${absdir:-$dir}" TASK="$task" CHANGED=$changed \
  LOG="$([ -e "$log" ] && echo "$log")" CONT=$continued CHECK="${check_state:-none}" ROUNDS="${fix_rounds:-0}" \
  REVIEW="${review_state:-none}" GAPS="${review_gaps:-0}" MUT="${mutants_tried:-0}/${mutants_survived:-0}" python3 -c '
import os, json, datetime
e = os.environ
print(json.dumps({"ts": datetime.datetime.now().astimezone().isoformat(timespec="seconds"), "dir": e["DIR"],
  "task": e["TASK"][:200], "rc": int(e["RC"]), "secs": int(e["SECS"]), "files_changed": int(e["CHANGED"]),
  "log": e["LOG"] or None, "continued": e["CONT"] == "true", "check": e["CHECK"], "fix_rounds": int(e["ROUNDS"]),
  "review": e["REVIEW"], "review_gaps": int(e["GAPS"]), "mutants": e["MUT"]}, ensure_ascii=False))' >>"$STATE/oc-runs.jsonl"
  exit "$rc"
}
HRVL="${HRVL_HOST:-hrvl-server.local}:${HRVL_PORT:-8080}"
[ -f "$STATE/hrvl-detached" ] && { echo "== hrvl is detached from this PC (llm hrvl connect) — do the task directly"; finish 3; }
curl -s -m 3 "http://$HRVL/v1/models" >/dev/null 2>&1 || { echo "== hrvl unreachable ($HRVL) — do the task directly"; finish 3; }
case "$task" in *"/tmp/claude-"*|*"/scratchpad/"*)
  echo "== task references a Claude scratchpad path; opencode cannot read it — inline the spec or put it in the repo"; finish 3;; esac
cd "$dir" || { echo "no such dir: $dir" >&2; finish 2; }
absdir=$(pwd)
# match opencode's context limit to the live slot size (hrvl main = 128K/slot, local = 64K/slot);
# the static opencode.json keeps 60000 as the safe fallback for the interactive TUI
slot_ctx=$(curl -s -m 3 "http://$HRVL/slots" | python3 -c 'import sys,json
try: d=json.load(sys.stdin); print(d[0].get("n_ctx",0))
except Exception: print(0)' 2>/dev/null)
# OC_MAX_OUT: per-step output cap; long-thinking models (Ornith) need more than 8192 or they stop at finish=length
out=${OC_MAX_OUT:-16384}; limit=0  # 16K: an 8K cap cut a 430-line review mid-thinking (finish=length)
if [ "${slot_ctx:-0}" -ge 32768 ]; then
  limit=$(( slot_ctx - out - 1024 )); echo "== hrvl slot ${slot_ctx} tokens -> opencode context limit $limit"
fi
# delegation-only skills: the ~110 Claude/gstack skills cost ~10K prompt tokens and are written for Claude, so turn
# off the external scans and allow only the curated dlg-* set (MASTER_ORCA skill-audit.sh reviews it weekly).
# image input: hrvl serves Qwen3.6 with --mmproj (2026-11-11), so a PNG the agent reads reaches the model.
DLG_SKILLS="${OC_SKILLS_DIR:-$HOME/.config/opencode/delegate-skills}"
export OPENCODE_DISABLE_EXTERNAL_SKILLS=1 OPENCODE_DISABLE_CLAUDE_CODE_SKILLS=1
export OPENCODE_CONFIG_CONTENT=$(LIMIT=$limit OUT=$out SK="$DLG_SKILLS" python3 -c '
import json, os
m = {"modalities": {"input": ["text", "image"], "output": ["text"]}}
if int(os.environ["LIMIT"]) > 0: m["limit"] = {"context": int(os.environ["LIMIT"]), "output": int(os.environ["OUT"])}
print(json.dumps({"provider": {"hrvl": {"models": {"Qwen3.6-35B-A3B-UD-Q4_K_M.gguf": m}}},
  "skills": {"paths": [os.environ["SK"]]}, "permission": {"skill": {"*": "deny", "dlg-*": "allow"}}}))')
model=(); [ -n "${OC_MODEL:-}" ] && model=(-m "$OC_MODEL")
# standing rules appended to every task (MASTER_ORCA hrvl review: most reworks were out-of-spec edits or
# "fixing" tests that contradicted the spec); OC_NO_RULES=1 sends the task bare
rules="

Rules: change only the files the task names; do not touch other files, tests or fixtures. If an existing test contradicts the task, do not edit the test or work around it — stop and report the contradiction."
[ -n "${OC_NO_RULES:-}" ] && rules=""
# verified repo facts as a stable prefix (same bytes every run -> hrvl prompt cache hit):
# ~/.config/opencode/facts/<repo>.md, kept outside the repo so worktrees stay clean; OC_FACTS overrides the path
repo=$(basename "$(git rev-parse --path-format=absolute --git-common-dir 2>/dev/null | sed 's#/\.git$##')" 2>/dev/null)
facts="${OC_FACTS:-$HOME/.config/opencode/facts/${repo:-none}.md}"
prefix=""; [ -f "$facts" ] && { prefix="Verified facts about this repository (trust these over guesses):
$(cat "$facts")

---

"; echo "== facts prefix: $facts"; }
# nightly auto-generated repo map (MASTER_ORCA repo-map.py, 04:30): helps find files; labelled as unverified
map="${facts%.md}.map.md"; [ -z "${OC_FACTS:-}" ] && [ -f "$map" ] && { prefix="$prefix$(cat "$map")

---

"; echo "== repo map: $map"; }
# --context FILE (2026-12-09): background from the planning Claude session (goals, decisions, what already failed),
# e.g. MASTER_ORCA/ctx-eval/ctx-bundle.py output. After the stable prefix so the facts/map cache still hits.
if [ -n "$ctxfile" ]; then
  [ -f "$ctxfile" ] || { echo "oc-run: --context file not found: $ctxfile" >&2; exit 2; }
  prefix="${prefix}Background from the planning session (the user's goals, decisions and measurements so far; if it
disagrees with the task or spec below, the task/spec wins):
$(head -c 16384 "$ctxfile")

---

"; echo "== context: $ctxfile ($(wc -c < "$ctxfile") bytes, first 16384 used)"
fi
oc() {  # oc <prompt> [opencode args...]: one opencode turn, appended to the log; sets rc (0, 4 stall, 124 timeout)
  local p=$1; shift; local t0; t0=$(date +%s)
  # --print-logs: every agent step lands in $elog, so "no new bytes for OC_IDLE seconds" means a real stall
  "$HOME/.opencode/bin/opencode" run --pure --print-logs --log-level INFO "${model[@]}" "$@" "$p" >>"$log" 2>>"$elog" &
  local pid=$! last; last=$(date +%s); rc=0
  while kill -0 "$pid" 2>/dev/null; do
    sleep 5; now=$(date +%s)
    for f in "$log" "$elog"; do m=$(stat -c %Y "$f" 2>/dev/null || echo 0); [ "$m" -gt "$last" ] && last=$m; done
    if (( now - t0 > ${OC_TIMEOUT:-1800} )); then kill "$pid" 2>/dev/null; rc=124; break; fi
    if (( now - last > ${OC_IDLE:-600} )); then kill "$pid" 2>/dev/null; rc=4; break; fi
  done
  if [ "$rc" = 0 ]; then wait "$pid"; rc=$?; fi
}
run_check() {  # sets check_out and returns the check's exit code
  check_out=$(timeout "${OC_CHECK_TIMEOUT:-900}" bash -c "$check" 2>&1); local r=$?
  check_out=$(tail -n 60 <<<"$check_out"); return $r
}
build_sid() {  # newest opencode session started in this dir (the build session)
  python3 - "$absdir" <<'PY' 2>/dev/null
import sqlite3, os, sys
c = sqlite3.connect("file:" + os.path.expanduser("~/.local/share/opencode/opencode.db") + "?mode=ro", uri=True)
r = c.execute("select id from session where directory=? and parent_id is null order by time_created desc limit 1", (sys.argv[1],)).fetchone()
print(r[0] if r else "")
PY
}
oc "$prefix$task$rules" "${cont[@]}"
# self-check loop: the wrapper (not the model) runs the acceptance command and feeds failures back
fix_rounds=0
if [ "$rc" = 0 ] && [ -n "$check" ]; then
  sid=$(build_sid); check_state=fail
  while :; do
    if run_check; then check_state=pass; echo "== check passed after $fix_rounds fix round(s)"; break; fi
    (( fix_rounds >= rounds )) && { echo "== check still failing after $rounds fix round(s)"; break; }
    fix_rounds=$((fix_rounds + 1)); echo "== check failed -> fix round $fix_rounds"
    oc "The acceptance check failed. Fix the code so it passes; do not edit the check, tests or fixtures.
Command: $check
Output (last 60 lines):
$check_out" ${sid:+--session "$sid"}
    [ "$rc" = 0 ] || break
  done
fi
# --mutate N (2026-11-18): is the check strong enough? After it passes, the model plants N plausible bugs, one at a
# time, in the files the task changed (tests/specs/out excluded); the wrapper runs the check on each and restores
# the files. A mutant the check still passes = the check misses that behaviour (the two genesis reworks were such
# gaps). Recorded as "mutants": "tried/survived"; surviving diffs go to the log.
mutants_tried=0; mutants_survived=0
if [ "$rc" = 0 ] && [ "$mutate" -gt 0 ] && [ "${check_state:-}" = pass ]; then
  mapfile -t mfiles < <({ git diff --name-only; git ls-files --others --exclude-standard; } 2>/dev/null |
    grep -vE '(^|/)(tests?|out|specs?|fixtures?)/|(^|/)test_[^/]*$|_test\.[a-z]+$|\.md$' | sort -u)
  if [ ${#mfiles[@]} -eq 0 ]; then echo "== mutate: no source files changed — skipped"
  else
    # back up EVERY changed/untracked file (tests too) so a mutant that strays outside mfiles is detected and undone
    mapfile -t allf < <({ git diff --name-only; git ls-files --others --exclude-standard; } 2>/dev/null | sort -u)
    mb=$(mktemp -d); tar -cf "$mb/orig.tar" -- "${allf[@]}"; mkdir "$mb/cmp"; tar -xf "$mb/orig.tar" -C "$mb/cmp"
    git ls-files --others --exclude-standard | sort > "$mb/untracked0"
    restore() { tar -xf "$mb/orig.tar"; comm -13 "$mb/untracked0" <(git ls-files --others --exclude-standard | sort) | xargs -r rm -f --; }
    trap 'restore; rm -rf "$mb"' EXIT
    tried_desc=""; keep=$log
    for i in $(seq 1 "$mutate"); do
      mlog=$(mktemp); log=$mlog
      oc "You are hunting for gaps in an acceptance check. The check command is:
$check
First read every test/check file that command runs and list (to yourself) which behaviours of the task they really
exercise. Then, in these files only: ${mfiles[*]}
introduce exactly ONE small, plausible bug in a behaviour the task requires but the check does NOT exercise — the kind
a careless implementer could make: handling only one of several input states (missing vs stale vs partial), an
off-by-one, comparing an absolute index with a length, a wrong boundary (< vs <=), a skipped branch or warning.
Do NOT simply undo the whole change (the check surely catches that). Keep it compiling and subtle. Do not touch any
other file, do not edit tests, do not run anything, do not mention the bug in comments.
Reply with one line: MUTANT: <what you changed>
${tried_desc:+Already tried, pick a different kind:$tried_desc}

TASK:
$task"
      log=$keep; desc=$(grep -m1 -oE 'MUTANT:.*' "$mlog" | cut -c1-200); cat "$mlog" >>"$log"; rm -f "$mlog"
      changed=(); stray=()
      for f in "${allf[@]}"; do cmp -s "$mb/cmp/$f" "$absdir/$f" || { [[ " ${mfiles[*]} " == *" $f "* ]] && changed+=("$f") || stray+=("$f"); }; done
      newf=$(comm -13 "$mb/untracked0" <(git ls-files --others --exclude-standard | sort))
      # a mutant that also edited tests/other files: put those back from the backup, keep the source mutation
      if [ ${#stray[@]} -gt 0 ] || [ -n "$newf" ]; then
        echo "== mutate $i: also touched ${stray[*]} $newf — reverted those, kept the source mutation"
        [ ${#stray[@]} -gt 0 ] && tar -xf "$mb/orig.tar" -- "${stray[@]}"
        [ -n "$newf" ] && printf '%s\n' "$newf" | xargs -r rm -f --
      fi
      if [ ${#changed[@]} -eq 0 ]; then echo "== mutate $i: no change made — skipped"; restore; continue; fi
      mutants_tried=$((mutants_tried + 1)); tried_desc="$tried_desc ${desc#MUTANT: };"
      mdiff=$(for f in "${changed[@]}"; do diff -u "$mb/cmp/$f" "$absdir/$f" | sed "s#$mb/cmp/##"; done | head -60)
      if run_check; then
        mutants_survived=$((mutants_survived + 1))
        echo "== mutate $i: SURVIVED — the check passes with this bug: ${desc:-?}"; printf '%s\n' "$mdiff" | head -25
        printf '\n== surviving mutant %s\n%s\n' "$i" "$mdiff" >>"$log"
      else echo "== mutate $i: killed (${desc:-?})"; fi
      restore
    done
    trap - EXIT; restore
    for f in "${allf[@]}"; do cmp -s "$mb/cmp/$f" "$absdir/$f" || echo "== WARNING: $f differs from before mutation — inspect it"; done
    rm -rf "$mb"
    echo "== mutate: $mutants_survived/$mutants_tried mutant(s) survived$([ "$mutants_survived" -gt 0 ] && echo ' — strengthen the --check before trusting this run')"
  fi
fi
# review pass: a fresh read-only session (opencode 'plan' agent) compares the diff with the task
if [ "$rc" = 0 ] && $review && [ "${check_state:-pass}" = pass ]; then
  sid=${sid:-$(build_sid)}; rlog=$(mktemp); keep=$log; log=$rlog
  # requirement-by-requirement review (2026-11-14): two genesis reworks passed check+review because a spec case
  # (stale vs missing input, pruned index) was neither tested nor noticed; the reviewer now lists each condition
  # and whether any test exercises it, and the wrapper reports UNTESTED lines to Claude.
  oc "You are a code reviewer. Do NOT edit any file. Read \`git diff\`, new untracked files and the tests, then check them against the task below.
First list every condition the task states (each behaviour, branch, warning, error, edge case such as missing vs stale vs partial input,
empty input, first/last element, index after truncation), one per line:
  REQ <n>: <condition> | handled: yes/no (file:line) | tested: yes/no (test name)
Mark tested: yes ONLY if you can cite a test whose setup creates exactly that condition and whose assert checks it
(cite test file:line; do NOT quote code). Keep every REQ line under 120 characters. A test of a neighbouring condition does not count (e.g. "never fed" does not test "fed but stale").
Then on its own line write exactly PASS if every REQ is handled and the change does nothing the task does not ask;
otherwise FAIL followed by one bullet per concrete deviation (file:line - what differs from the task).
Finally, for every REQ with tested: no, add a line: UNTESTED: <condition>
The very LAST line of your reply must be exactly "VERDICT: PASS" or "VERDICT: FAIL" (no other text on that line).

TASK:
$task" --agent plan
  # no verdict (cut at finish=length, or a mangled VERDICT line) -> ask the same review session for the verdict only
  if ! grep -qiE 'verdict:?[[:space:]*"`:]*(pass|fail)' "$rlog"; then
    rsid=$(build_sid)
    [ -n "$rsid" ] && oc "Your review above has no verdict line. Reply now with ONLY: the line \"VERDICT: PASS\" or \"VERDICT: FAIL\", and if FAIL, one bullet per deviation (file:line - what differs). Nothing else." --session "$rsid" --agent plan
  fi
  log=$keep; cat "$rlog" >>"$log"
  # tolerant parsing (2026-11-21): reviewers write "- UNTESTED:", "**FAIL**", "Verdict: PASS" or only a
  # "Deviations" heading; the strict patterns turned two real FAIL reviews into "inconclusive" and 3 gaps into 0
  # review_classify: explicit FAIL > explicit PASS > a "Deviations" section that lists file:line items > inconclusive
  eval "$(python3 - "$rlog" <<'PYC'
import re, sys, shlex
t = open(sys.argv[1], errors="ignore").read().splitlines()
lead = r"^\s*(?:[-*>#]+\s*)*\**\s*(?:verdict:?[\s*\"'`:]*)?"
gaps = [l.strip() for l in t if re.match(r"^\s*(?:[-*>#]+\s*)*\**UNTESTED:", l)]
fail = [i for i, l in enumerate(t) if re.match(lead + r"FAIL\b", l, re.I)]
ok = any(re.match(lead + r"PASS\b", l, re.I) for l in t)
dev = [i for i, l in enumerate(t) if re.match(r"^\s*(?:[-*>#]+\s*)*\**\s*deviations?\b", l, re.I)]
dev_items = [i for i in dev if any(re.search(r"[\w./-]+\.\w+:\d+", x) for x in t[i + 1:i + 15])]
rows = [(i, l) for i, l in enumerate(t) if re.match(r"^\s*\|\s*\d+[a-z]?\s*\|", l)]  # per-REQ table rows
row_fail = [i for i, l in rows if re.search(r"\|\s*\**(FAIL|NO|MISSING)\**\s*\|", l, re.I)]
row_pass = rows and all(re.search(r"\|\s*\**(PASS|YES|OK)\**\s*\|", l, re.I) for _, l in rows)
if fail: state, start = "fail", fail[0]
elif ok: state, start = "pass", None
elif dev_items: state, start = "fail", dev_items[0]
elif row_fail: state, start = "fail", row_fail[0]
elif row_pass: state, start = "pass", None
else: state, start = "inconclusive", None
findings = "\n".join(t[start:start + 40]) if start is not None else ""
print("review_state=%s review_gaps=%d" % (state, len(gaps)))
print("gap_lines=%s findings=%s" % (shlex.quote("\n".join(gaps[:10])), shlex.quote(findings)))
PYC
)"
  [ "$review_gaps" -gt 0 ] && { echo "== review: $review_gaps condition(s) not exercised by any test — extend the --check before trusting it:"; printf '%b\n' "$gap_lines"; }
  if [ "$review_state" = pass ]; then echo "== review: PASS"
  elif [ "$review_state" = inconclusive ]; then echo "== review: no verdict (reviewer output cut or empty) — not acted on"
  else
        echo "== review: FAIL"; echo "$findings"
    if [ -n "$sid" ]; then
      oc "A reviewer compared your change with the task and found these deviations. Fix them (task rules still apply):
$findings" --session "$sid"
      [ -n "$check" ] && { run_check && check_state=pass || check_state=fail; }
      review_state=fixed
    fi
  fi
  rm -f "$rlog"
fi
echo "== opencode exit=$rc  dir=$(pwd)  log=$log  ($(( $(date +%s) - start ))s)"
[ "$rc" = 4 ] && echo "== stalled: no progress for ${OC_IDLE:-600}s (hrvl slots busy? unreadable spec?) — retry with inline spec or do it directly"
# 2026-12-26: the 12-18/19 DexBench stalls all froze client-side right after "project copy refresh started" (hrvl had
# already answered the first request in 9 s); the same step takes 0.4 s now. Name that case so it is not blamed on hrvl.
[ "$rc" = 4 ] && tail -n 3 "$elog" 2>/dev/null | grep -q 'project copy refresh started' && \
  echo "== stall point: opencode hung in its own 'project copy refresh' step (client side, not hrvl). Retry once; if it repeats, run in a clean git worktree of the repo (fewer untracked files)."
[ "$rc" = 124 ] && echo "== timeout after ${OC_TIMEOUT:-1800}s per turn — split the task into pieces that one --check can verify (OC_TIMEOUT=2700 only as an exception)"
tail -n "${OC_TAIL:-15}" "$log"
echo "== git diff --stat"; git diff --stat 2>/dev/null
git status --short 2>/dev/null | grep '^??' | grep -v -e __pycache__ -e '\.log$' | head
finish "$rc"
