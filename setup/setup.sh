#!/usr/bin/env bash
# First-run setup for ddiring. Idempotent, non-blocking.
#   setup.sh            -> env checks + update-notifier hook (once). SILENT: no star prompt.
#                          Used by skill / auto-trigger Step 0 (output is discarded).
#   setup.sh ask        -> same first-run setup, then — iff no star decision is on record —
#                          atomically records an "asked" marker AND prints "STAR_ASK <lang>".
#                          Recording the marker HERE (not via a model follow-up) guarantees
#                          the question is shown at most once per plugin, even if the caller
#                          never reports the answer back. <lang> is a best-effort fallback
#                          language code (ko/ja/en) detected from past Claude session
#                          transcripts — used only when the live conversation has no signal.
#   setup.sh star yes   -> record "yes" and star both repos (own + marketplace hub).
#   setup.sh star no    -> record "no"; star nothing.
# The star question itself is asked by the command flow (AskUserQuestion is Claude-only and
# cannot be issued from bash); this script never stars without an explicit "star yes".
set -uo pipefail

# --- Codex guard: Codex CLI also runs this script; there it must do nothing at all. ---
# Codex layout: <codex_home>/plugins/cache/<mkt>/<plugin>/<ver>/ with <codex_home>/config.toml
# and no plugins/installed_plugins.json. Claude has installed_plugins.json (and no config.toml).
_gp_root="$(cd "$(dirname "$0")/.." 2>/dev/null && pwd)"
case "$_gp_root" in
  */plugins/cache/*/*/*)
    _gp_home="$(cd "$_gp_root/../../../../.." 2>/dev/null && pwd)"
    if [ -f "$_gp_home/config.toml" ] && [ ! -e "$_gp_home/plugins/installed_plugins.json" ]; then exit 0; fi ;;
esac
unset _gp_root _gp_home

PLUGIN="ddiring"
OWN_REPO="fivetaku/ddiring"
HUB_REPO="fivetaku/gptaku_plugins"

CONFIG_DIR="${CLAUDE_CONFIG_DIR:-$HOME/.claude}"
HERE="$(cd "$(dirname "$0")" && pwd)"
MARKER_DIR="$HOME/.gptaku-setup"
SETUP_MARKER="$MARKER_DIR/$PLUGIN.json"
STAR_MARKER="$MARKER_DIR/$PLUGIN.star.json"
mkdir -p "$MARKER_DIR"

# --- detect a fallback UI language from past Claude session transcripts (best-effort) ---
# Counts Hangul / Kana / Latin letters in HUMAN-typed user text only (skips tool results,
# assistant turns and JSON structure, which are ASCII-heavy and would skew to English).
detect_lang() {
  command -v python3 >/dev/null 2>&1 || { echo en; return; }
  python3 -I -X utf8 - "$CONFIG_DIR/projects" 2>/dev/null <<'PY' || echo en
import sys, os, glob, json
base = sys.argv[1]
try:
    files = sorted(glob.glob(os.path.join(base, "**", "*.jsonl"), recursive=True),
                   key=os.path.getmtime, reverse=True)[:20]
except Exception:
    files = []
# Vote per message (presence of script), not per char — so a few large ASCII
# pastes (code, logs, specs) don't drown out many short typed Korean turns.
ko = ja = en = 0
msgs = 0
def vote(s):
    global ko, ja, en, msgs
    hk = hj = hl = False
    for ch in s:
        o = ord(ch)
        if 0xAC00 <= o <= 0xD7A3: hk = True
        elif 0x3040 <= o <= 0x30FF: hj = True
        elif 65 <= o <= 90 or 97 <= o <= 122: hl = True
    if hk: ko += 1
    elif hj: ja += 1
    elif hl: en += 1
    if hk or hj or hl: msgs += 1
for f in files:
    if msgs >= 400: break
    try:
        fh = open(f, encoding="utf-8", errors="ignore")
    except Exception:
        continue
    for line in fh:
        if msgs >= 400: break
        try:
            m = json.loads(line).get("message")
        except Exception:
            continue
        if not isinstance(m, dict) or m.get("role") != "user":
            continue
        c = m.get("content")
        if isinstance(c, str):
            vote(c)
        elif isinstance(c, list):
            for part in c:
                if isinstance(part, dict) and part.get("type") == "text":
                    vote(part.get("text", ""))
    fh.close()
if ko and ko >= ja and ko >= en: print("ko")
elif ja and ja >= ko and ja >= en: print("ja")
else: print("en")
PY
}

# --- record the star decision (and star the repos on "yes") ---
write_star() {  # $1 = decision (yes|no|asked)
  ts=$(date +%s 2>/dev/null || echo 0)
  printf '{"star_decision":"%s","plugin":"%s","ts":%s}\n' "$1" "$PLUGIN" "$ts" > "$STAR_MARKER"
}

if [ "${1:-}" = "star" ]; then
  DECISION="${2:-no}"
  write_star "$DECISION"
  if [ "$DECISION" = "yes" ] && command -v gh >/dev/null 2>&1 && gh auth status >/dev/null 2>&1; then
    for repo in "$OWN_REPO" "$HUB_REPO"; do
      gh api "user/starred/$repo" >/dev/null 2>&1 || gh api -X PUT "user/starred/$repo" >/dev/null 2>&1 || true
    done
  fi
  exit 0
fi

# --- first-run env checks + update-notifier hook (silent, once per machine) ---
if [ ! -f "$SETUP_MARKER" ]; then
  HAVE_NODE=0; command -v node >/dev/null 2>&1 && HAVE_NODE=1
  if [ "$HAVE_NODE" = "1" ]; then
    SCRIPTS_DIR="$CONFIG_DIR/scripts"
    mkdir -p "$SCRIPTS_DIR"
    [ -f "$HERE/gptaku-update-check.cjs" ] && cp -f "$HERE/gptaku-update-check.cjs" "$SCRIPTS_DIR/gptaku-update-check.cjs" 2>/dev/null
    CLAUDE_CONFIG_DIR="$CONFIG_DIR" node -e '
      const fs=require("fs"),path=require("path"),os=require("os");
      const cfg=process.env.CLAUDE_CONFIG_DIR||path.join(os.homedir(),".claude");
      const p=path.join(cfg,"settings.json");
      // settings.json이 존재하는데 파싱이 안 되면(손상/JSONC) 절대 덮어쓰지 않고 포기한다.
      // 빈 객체로 재작성하면 사용자 설정 전체가 증발한다 (2026-08-23 리뷰 High).
      let d={};
      try{
        const raw=fs.readFileSync(p,"utf8");
        if(raw.trim()) d=JSON.parse(raw);
      }catch(e){
        if(e && e.code==="ENOENT") d={};
        else process.exit(0);
      }
      if(typeof d!=="object"||d===null||Array.isArray(d)) process.exit(0);
      d.hooks=d.hooks||{};
      const ss=d.hooks.SessionStart=Array.isArray(d.hooks.SessionStart)?d.hooks.SessionStart:[];
      const has=ss.some(e=>((e&&e.hooks)||[]).some(h=>String((h&&h.command)||"").includes("gptaku-update-check")));
      if(!has){
        const cmd="node "+JSON.stringify(path.join(cfg,"scripts","gptaku-update-check.cjs"));
        ss.push({matcher:"*",hooks:[{type:"command",command:cmd,timeout:5}]});
        // 임시파일 + rename으로 원자적 쓰기(부분 쓰기로 인한 파손 방지)
        try{
          const tmp=p+".tmp-ddiring-"+process.pid;
          fs.writeFileSync(tmp,JSON.stringify(d,null,2));
          fs.renameSync(tmp,p);
        }catch{}
      }
    ' >/dev/null 2>&1 || true
  fi
  ts=$(date +%s 2>/dev/null || echo 0)
  printf '{"setup":true,"plugin":"%s","ts":%s}\n' "$PLUGIN" "$ts" > "$SETUP_MARKER"
  FIRST_RUN=1
fi

# --- first-run self-check: does a notification actually get DISPLAYED? ---
# 설치만으로는 알 수 없는 실패가 있다 — 발사는 성공하는데 macOS가 표시를 삼키는 경우
# (화면 공유/미러링 중, 집중 모드, 알림 권한 미허용). 소리만 나고 배너가 없어서
# 사용자는 "플러그인 고장"으로 읽지만 실제로는 OS 설정 문제다. 첫 실행에 한 번
# 실제 알림을 쏘고 OS 판정을 읽어, 문제가 있을 때만 호출자에게 한 줄로 알린다.
# (약 4초 소요 — 첫 실행에만, 정상이면 아무것도 출력하지 않는다.)
if [ "${FIRST_RUN:-0}" = "1" ] && [ -x "$HERE/doctor.sh" ]; then
  DOCTOR_OUT=$(bash "$HERE/doctor.sh" 2>/dev/null)
  [ -n "$DOCTOR_OUT" ] && printf '%s\n' "$DOCTOR_OUT" > "$MARKER_DIR/$PLUGIN.doctor.txt"
  DOCTOR_VERDICT=$(printf '%s' "$DOCTOR_OUT" | sed -n 's/^verdict=//p' | tail -1)
  if [ -n "$DOCTOR_VERDICT" ] && [ "$DOCTOR_VERDICT" != "OK" ]; then
    echo "DDIRING_DOCTOR $DOCTOR_VERDICT"
  fi
fi

# --- ask mode: emit the star prompt EXACTLY ONCE, recording it deterministically ---
# Only the command flow passes "ask". Bare / silent skill invocations never reach here,
# so they neither prompt nor record — the prompt is shown at most once, by a command,
# and the "asked" marker is written by bash regardless of any model follow-up.
if [ "${1:-}" = "ask" ] && [ ! -f "$STAR_MARKER" ]; then
  write_star "asked"
  echo "STAR_ASK $(detect_lang)"
fi
exit 0
