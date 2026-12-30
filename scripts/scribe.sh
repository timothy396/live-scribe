#!/bin/bash
# Live Scribe.  start [auto|zh-HK|en-US] [--call] | status | recent [n] | watch [seconds] | stop
#               finish [name] | progress [name] | check [name] | name <S1> "<Name>" [recording] | correct … | corrections | list
set -u
T="$HOME/.claude/tools/livescribe"; D="$HOME/Live Scribe"; TR="$D/Transcripts"; AU="$D/Recordings"; WK="$D/.work"
APP="$T/LiveScribe.app"; TAG=livescribe-skill-rec; CUR="$WK/current"
WB=/opt/homebrew/bin/whisper-cli; WM="$T/models/ggml-small.bin"
[ -x "$T/core/livescribe" ] || { echo "error: not installed yet. Run setup.sh check"; exit 1; }
mkdir -p "$TR" "$AU" "$WK"
running() { pgrep -f -- "--tag $TAG" >/dev/null 2>&1; }
other() { pgrep -f -- "--tag ls-[A-Za-z0-9-]*-rec" >/dev/null 2>&1; }
cur() { cat "$CUR" 2>/dev/null; }
pick() { N="${1:-$(cur)}"; case "$N" in ""|*/*) echo "error: no such recording. Use: list" >&2; exit 1;; esac; [ -f "$AU/$N-room.wav" ] || { echo "error: no recording called $N. Use: list" >&2; exit 1; }; }
lines() { # events -> readable lines.  clock: time of day; offset: minutes into the recording
/usr/bin/python3 -I - "$1" "$2" <<'PY'
import json,sys,time
t0=None
for raw in open(sys.argv[1],encoding='utf-8',errors='replace'):
    try: e=json.loads(raw)
    except Exception: continue
    if t0 is None and 't' in e: t0=e['t']
    if e.get('type')!='final' or not e.get('text'): continue
    s=int(e.get('speaker',-1)); who='?' if s<0 else ('S%d'%(s+1) if s<10 else 'R%d'%(s-9)); d=max(0,int(e['t']-(t0 or e['t'])))
    print('[%s] %s: %s'%(time.strftime('%H:%M',time.localtime(e['t'])) if sys.argv[2]=='clock' else '%02d:%02d'%(d//60,d%60),who,e['text']))
PY
}
case "${1:-}" in
  start)
    shift; L=auto; CALL=""
    for a in "$@"; do case "$a" in auto|zh-HK|en-US) L="$a";; --call) CALL=--call;; *) echo "error: unknown option $a"; exit 1;; esac; done
    running && { echo "already recording: $(cur)"; exit 0; }
    other && { echo "error: the Live Scribe panel is already recording in a Claude session. Use that one."; exit 1; }
    N="$(date +%Y-%m-%d-%H%M%S)"; F="$WK/$N.jsonl"; : >"$F"
    open -n -a "$APP" --stdout "$F" --stderr /dev/null --args "$L" $CALL --tag "$TAG" --audio "$AU/$N" || { echo "error: could not open the recorder"; exit 1; }
    for _ in $(seq 1 30); do grep -qE '"type":"error"|listening' "$F" && break; sleep 1; done
    if grep -q '"type":"error"' "$F"; then echo "error: $(grep '"type":"error"' "$F" | tail -1)"; exit 1; fi
    grep -q listening "$F" || { echo "error: no answer after 30 s. macOS may be asking for the microphone or speech recognition: allow both, run stop, then start again."; echo "$N" >"$CUR"; exit 1; }
    echo "$N" >"$CUR"; echo "recording: $N" ;;
  status) if running; then echo "recording: $(cur)"; elif other; then echo "the Live Scribe panel of a Claude session is recording"; else echo "not recording. last: $(cur)"; fi ;;
  recent) [ -f "$WK/$(cur).jsonl" ] || { echo "nothing recorded yet"; exit 1; }; lines "$WK/$(cur).jsonl" clock | tail -n "${2:-20}" ;;
  watch)
    F="$WK/$(cur).jsonl"; [ -f "$F" ] || { echo "not recording"; exit 1; }; SEEN=$(lines "$F" clock | wc -l)
    while running; do sleep "${2:-45}"; NOW=$(lines "$F" clock | wc -l); [ "$NOW" -gt "$SEEN" ] && { echo "--- said since the last update"; lines "$F" clock | tail -n +$((SEEN+1)); SEEN=$NOW; }; done; echo "recording has ended" ;;
  stop)
    running || { echo "not recording. last: $(cur)"; exit 0; }
    pkill -TERM -f -- "$APP/Contents/MacOS/livescribe .*--tag $TAG"
    for _ in $(seq 1 15); do running || break; sleep 1; done
    running && { echo "error: the recorder is still running"; exit 1; }
    [ -s "$AU/$(cur)-room.wav" ] && echo "stopped: $(cur). $(lines "$WK/$(cur).jsonl" clock | wc -l | tr -d ' ') lines of live captions. Next: finish" || { echo "error: stopped, but no recording was saved"; exit 1; } ;;
  finish)
    pick "${2:-}"; running && [ "$N" = "$(cur)" ] && { echo "error: still recording. Use: stop"; exit 1; }
    [ -f "$WK/$N.pid" ] && kill -0 "$(cat "$WK/$N.pid")" 2>/dev/null && { echo "already working on $N. Use: progress"; exit 0; }
    : >"$WK/$N.log"; nohup caffeinate -i bash "$0" work "$N" >"$WK/$N.log" 2>&1 </dev/null & echo $! >"$WK/$N.pid"; echo "working on $N. Use: progress" ;;
  work)
    pick "$2"; LV="$TR/$N live captions.txt"; CK="$TR/$N checked.txt"; J="$WK/$N final.jsonl"
    if [ -f "$WK/$N.jsonl" ]; then lines "$WK/$N.jsonl" offset >"$LV"; else : >"$LV"; fi
    echo "1 of 4  rebuilding the transcript from the recording"
    "$T/core/livescribe" --final "$AU/$N" >"$J" 2>"$WK/$N.err"
    grep -o 'final pass:[^"]*' "$J" | sed 's/^/WARNING /'
    if ! grep -q '"type":"done"' "$J"; then echo "FAILED: the recording could not be rebuilt. The live captions are here: $LV"; exit 1; fi
    if ! grep -q '"type":"line"' "$J"; then echo "FAILED: no speech was found in the recording. Live captions: $LV"; exit 1; fi
    echo "2 of 4  main listener: each turn is heard again"
    if [ -x "$T/listener/python/bin/python" ] && [ -f "$T/listener/model/weights.safetensors" ]; then
      SEC=$(( $(stat -f %z "$AU/$N-room.wav") / 32000 ))
      /usr/bin/perl -e 'alarm shift; exec @ARGV' $((900 + SEC)) "$T/listener/python/bin/python" -I "$T/listen.py" "$J" --room "$AU/$N-room.wav" --call "$AU/$N-call.wav" --model "$T/listener/model" --out "$J" >"$WK/$N listen.log" 2>>"$WK/$N.err" || echo "WARNING the main listener failed, so the wording is less accurate"
    else echo "WARNING the main listener is not installed, or its drive is not connected, so the wording is less accurate"; fi
    echo "3 of 4  second listener"; W=()
    if [ -x "$WB" ] && [ -f "$WM" ]; then
      SEC=$(( $(stat -f %z "$AU/$N-room.wav") / 32000 ))
      if /usr/bin/perl -e 'alarm shift; exec @ARGV' $((300 + SEC / 2)) /usr/bin/nice -n 10 "$WB" -m "$WM" -l zh -bs 1 -bo 1 -mc 0 -t 4 -np -oj -of "$WK/$N whisper" "$AU/$N-room.wav" >/dev/null 2>&1; then W=(--whisper "$WK/$N whisper.json"); else echo "WARNING the second listener failed; numbers are less certain"; fi
    else echo "WARNING the second listener is not installed; numbers are less certain"; fi
    echo "4 of 4  comparing what each engine heard"
    if ! /usr/bin/python3 -I "$T/crosscheck.py" "$J" --live "$LV" ${W[@]+"${W[@]}"} --terms "$T/vocabulary.json" --out "$CK"; then
      echo "WARNING the comparison failed, so this transcript may have holes"
      /usr/bin/python3 -I - "$J" >"$CK" <<'PY'
import json,sys
for r in open(sys.argv[1]):
    e=json.loads(r) if r.startswith('{') else {}
    if e.get('type')=='line': s=int(e['start']); print('[%02d:%02d] %s: %s'%(s//60,s%60,e['speaker'],e['text']))
PY
    fi
    /usr/bin/python3 -I - "$J" <<'PY'
import json,sys
n={}
for r in open(sys.argv[1]):
    e=json.loads(r) if r.startswith('{') else {}
    if e.get('type')=='name': n[e['speaker']]=e['name']
if n: print('Voices recognised: '+', '.join('%s = %s'%x for x in n.items()))
PY
    PT="$WK/$N parts"; PN=$(/usr/bin/python3 -I "$T/repair.py" packet "$CK" --final "$J" --live "$LV" ${W[@]+"${W[@]}"} --out "$PT" | sed -n 's/.*"parts": \([0-9]*\).*/\1/p')
    [ -n "$PN" ] && echo "Repair parts: $PN, in $PT" || echo "WARNING the repair parts could not be made; repair from the checked transcript with the live captions beside it"
    echo "FINISHED"; echo "Checked transcript: $CK"; echo "Live captions: $LV"; echo "Now follow references/write-up.md" ;;
  progress)
    pick "${2:-}"; cat "$WK/$N.log" 2>/dev/null || { echo "not started. Use: finish"; exit 1; }
    kill -0 "$(cat "$WK/$N.pid" 2>/dev/null)" 2>/dev/null && echo "... still working" || grep -qE 'FINISHED|FAILED' "$WK/$N.log" || echo "STOPPED before the end. Run finish again." ;;
  name)
    [ $# -ge 3 ] || { echo 'usage: name S1 "Name" [recording]'; exit 1; }; pick "${4:-}"
    /usr/bin/python3 -I - "$T/voices" "$N" "$2" "$3" <<'PY'
import json,os,re,sys,time
d,m,l,n=sys.argv[1:]; n=n.strip()[:24]
if not re.fullmatch(r'[SR]\d+',l) or not n: sys.exit('error: give a label such as S1 and a name')
f=f'{d}/meetings/{m}--{l}.json'
if not os.path.exists(f): sys.exit(f'error: no voice kept for {l} in {m}')
j=json.load(open(f))
if j.get('seconds',0)<20: sys.exit(f'not saved: {l} spoke for under 20 seconds, too little to know the voice by')
s=re.sub(r'[^a-z0-9\u4e00-\u9fff]+','-',n.lower()).strip('-') or 'voice-%d'%time.time()
json.dump({'name':n,'embedding':j['embedding'],'saved':time.strftime('%Y-%m-%dT%H:%M:%S'),'from':m},open(f'{d}/{s}.json','w'),ensure_ascii=False); print(f'{n} will be recognised in later meetings')
PY
    ;;
  check)
    pick "${2:-}"; [ -f "$TR/$N transcript.md" ] || { echo "error: write \"$TR/$N transcript.md\" first"; exit 1; }
    /usr/bin/python3 -I "$T/repair.py" check "$WK/$N parts" "$TR/$N transcript.md" --terms "$T/vocabulary.json" --known "$WK/$N context.md" ;;
  correct) shift; /usr/bin/python3 -I "$T/corrections.py" add "$@" ;;
  corrections) /usr/bin/python3 -I "$T/corrections.py" report ;;
  list) ls -1t "$AU" | sed -n 's/-room\.wav$//p' ;;
  *) sed -n 2,3p "$0"; exit 1 ;;
esac
