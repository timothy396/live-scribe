#!/bin/bash
# Live Scribe setup.  check: look only.  install --yes [--models <folder>]: do it, in the background.  status: how it is going.
set -u
SK="$(cd "$(dirname "$0")/.." && pwd)"; T="$HOME/.claude/tools/livescribe"; D="$HOME/Live Scribe"
LOG="$T/setup.log"; WM="$T/models/ggml-small.bin"; WB=/opt/homebrew/bin/whisper-cli
WSUM=1be3a9b2063867b937e64e2ec7483364a79917e157fa98c5d94b5c1fffea987b
L="$T/listener"; MEM=$(( $(sysctl -n hw.memsize 2>/dev/null || echo 0) / 1073741824 ))      # the main listener: its Python and its model
FM="$HOME/Library/Application Support/FluidAudio/Models"
ok() { echo "  ready    $1"; }; no() { echo "  MISSING  $1"; BAD=$((BAD+1)); }; BAD=0
sumok() { [ -f "$WM" ] && [ "$(shasum -a 256 "$WM" | cut -d' ' -f1)" = "$WSUM" ]; }
newpy() { for p in /opt/homebrew/bin/python3 /opt/homebrew/bin/python3.1[0-9]; do [ -x "$p" ] && "$p" -c 'import sys; sys.exit(sys.version_info<(3,10))' 2>/dev/null && { echo "$p"; return; }; done; return 1; }
heard() { [ -x "$L/python/bin/python" ] && [ -f "$L/model/weights.safetensors" ]; }
busy() { [ -f "$T/setup.pid" ] && kill -0 "$(cat "$T/setup.pid")" 2>/dev/null; }

machine() {
  [ "$(uname -s)" = Darwin ] || { echo "STOP: Live Scribe only works on a Mac."; exit 1; }
  [ "$(uname -m)" = arm64 ] || { echo "STOP: this needs a Mac with an Apple chip (M1 or later)."; exit 1; }
  V="$(sw_vers -productVersion)"; [ "${V%%.*}" -ge 15 ] || { echo "STOP: this needs macOS 15 or later; this Mac has $V."; exit 1; }
  ok "Mac with an Apple chip, macOS $V"
  xcode-select -p >/dev/null 2>&1 && ok "Python (Apple's command line tools)" || no "Python: run  xcode-select --install"
  F=$(df -g "$HOME" | awk 'NR==2{print $4}'); N=3; [ -L "$L" ] || heard || [ "$MEM" -lt 15 ] || N=6; [ "$F" -ge "$N" ] || { sumok && heard; } && ok "free space: $F GB" || no "free space: only $F GB; $N GB needed. An external drive can hold the largest part: see --models"
}
look() {
  machine
  [ -x "$T/core/livescribe" ] && [ -d "$T/LiveScribe.app" ] && ok "recorder" || no "recorder"
  if [ -x "$T/prepare" ]; then "$T/prepare" look || BAD=$((BAD+1)); elif [ -z "$(xattr -p com.apple.quarantine "$SK/engine/prepare" 2>/dev/null)" ]; then "$SK/engine/prepare" look || BAD=$((BAD+1)); else no "Apple's speech models: not checked until installed"; fi
  [ -x "$WB" ] && ok "Whisper program" || { no "Whisper program"; [ -x /opt/homebrew/bin/brew ] || no "Homebrew, needed for Whisper: https://brew.sh"; }
  sumok && ok "Whisper model" || no "Whisper model"
  if [ "$MEM" -lt 15 ]; then echo "  skipped  main listener: it needs 16 GB of memory and this Mac has $MEM GB. The smaller engines are used, which are less accurate"; else heard && ok "main listener" || no "main listener"; fi
  [ -d "$FM/sensevoice-small" ] && [ -d "$FM/speaker-diarization" ] && ok "SenseVoice and speaker models" || no "SenseVoice and speaker models"
  [ -f "$T/tested" ] && ok "tested on this Mac, $(cat "$T/tested")" || no "test on this Mac"
}
work() {
  mkdir -p "$T/core" "$T/voices/meetings" "$T/voices/session" "$T/models" "$D/Transcripts" "$D/Recordings"
  # keep an app that is already in place: replacing it makes macOS ask for the microphone again
  codesign --verify "$T/LiveScribe.app" 2>/dev/null || { rm -rf "$T/LiveScribe.app"; cp -R "$SK/engine/LiveScribe.app" "$T/"; }
  cmp -s "$SK/engine/core/livescribe" "$T/core/livescribe" || { cp "$SK/engine/core/livescribe" "$T/core/new" && mv "$T/core/new" "$T/core/livescribe"; }
  cp "$SK/engine/prepare" "$SK/engine/crosscheck.py" "$SK/engine/repair.py" "$SK/engine/corrections.py" "$SK/engine/listen.py" "$SK/engine/getmodel.py" "$T/"
  [ -e "$T/vocabulary.json" ] || cp "$SK/engine/vocabulary.json" "$T/"
  xattr -dr com.apple.quarantine "$T/LiveScribe.app" "$T/core/livescribe" "$T/prepare" 2>/dev/null
  chmod +x "$T/core/livescribe" "$T/prepare" "$T/LiveScribe.app/Contents/MacOS/livescribe"
  codesign --verify "$T/LiveScribe.app" && codesign --verify "$T/core/livescribe" && ok "recorder" || no "recorder: damaged copy, download the skill again"
  echo "Apple's speech models"; "$T/prepare" || BAD=$((BAD+1))
  echo "Whisper"
  [ -x "$WB" ] || { [ -x /opt/homebrew/bin/brew ] && /opt/homebrew/bin/brew install whisper-cpp >"$T/brew.log" 2>&1; }
  [ -x "$WB" ] && ok "Whisper program" || no "Whisper program (needs Homebrew: https://brew.sh)"
  sumok || { curl -fsSL -o "$WM.part" https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-small.bin && mv "$WM.part" "$WM"; }
  sumok && ok "Whisper model" || no "Whisper model"
  if [ "$MEM" -ge 15 ]; then
    echo "Main listener (the largest download, about 2 GB)"
    [ -L "$L" ] && [ ! -d "$L" ] && no "the drive that holds the main listener is not connected"
    [ -L "$L" ] || mkdir -p "$L"
    if ! heard && [ -d "$L" ]; then
      P="$(newpy)" || { [ -x /opt/homebrew/bin/brew ] && /opt/homebrew/bin/brew install python >>"$T/brew.log" 2>&1; P="$(newpy)"; }
      [ -n "$P" ] && { "$L/python/bin/python" -c 'import mlx_qwen3_asr, opencc' 2>/dev/null || { "$P" -m venv --clear "$L/python" && "$L/python/bin/pip" install -q --disable-pip-version-check mlx==0.33.0 mlx-qwen3-asr==0.4.4 opencc-python-reimplemented==0.1.7; }; } && HF_HUB_DISABLE_TELEMETRY=1 HF_HOME="$L/.hf" "$L/python/bin/python" -I "$T/getmodel.py" "$L/model" 2>"$T/getmodel.err" || { echo "  $(tail -1 "$T/getmodel.err" 2>/dev/null)"; }
    fi
  fi
  echo "SenseVoice and speaker models, tested on a made-up conversation (the first time takes some minutes)"
  A="$(mktemp -d)"; GOOD=""
  say -o "$A/check-room.wav" --data-format=LEI16@16000 "Good morning. Can we ship the first four hundred units by Friday? Yes, the parts arrive on Wednesday, so Friday is fine. Good. Please send the customer the new delivery date today."
  for _ in 1 2 3; do
    perl -e 'alarm 900; exec @ARGV' "$T/core/livescribe" --final "$A/check" >"$A/out.jsonl" 2>/dev/null
    # the engine says "final pass: ..." whenever it had to leave a model out
    if grep -q '"type":"line"' "$A/out.jsonl" && ! grep -q 'final pass:' "$A/out.jsonl"; then GOOD=1; break; fi
    grep -o 'final pass:[^"]*' "$A/out.jsonl" | sed 's/^/  trying again: /'
  done
  if [ "$MEM" -ge 15 ]; then
    [ -n "$GOOD" ] && heard && "$L/python/bin/python" -I "$T/listen.py" "$A/out.jsonl" --room "$A/check-room.wav" --model "$L/model" --out "$A/again.jsonl" >/dev/null 2>"$T/listen.err" && grep -q '"main": "qwen"' "$A/again.jsonl" && ok "main listener" || { GOOD=""; no "main listener"; }
  fi
  rm -f "$T"/voices/meetings/check--*.json; rm -rf "$A"
  [ -n "$GOOD" ] && { ok "SenseVoice and speaker models"; date '+%d %b %Y %H:%M' >"$T/tested"; } || no "test on this Mac"
  [ "$BAD" = 0 ] && echo "FINISHED: everything is ready." || echo "FINISHED, but $BAD thing(s) are missing. Fix them and run install again."
}
case "${1:-check}" in
  check) look; [ "$BAD" = 0 ] && echo "All ready." || echo "$BAD thing(s) missing. Nothing was changed." ;;
  install)
    [ "${2:-}" = --yes ] || { echo "Explain to the user what this installs (SKILL.md, section 1). After they agree, run: install --yes"; exit 1; }
    busy && { echo "already running; use: status"; exit 0; }
    pgrep -f -- "--tag [A-Za-z0-9-]*-rec" >/dev/null && { echo "STOP: a recording is running."; exit 1; }
    machine; [ "$BAD" = 0 ] || { echo "STOP: fix the missing things first."; exit 1; }
    mkdir -p "$T"
    if [ "${3:-}" = --models ]; then
      [ -d "${4:-}" ] || { echo "STOP: that folder does not exist: ${4:-}"; exit 1; }
      [ -e "$L" ] && [ ! -L "$L" ] && { echo "STOP: the main listener is already on this Mac, in $L"; exit 1; }
      mkdir -p "$4/Live Scribe Models" && ln -sfn "$(cd "$4" && pwd)/Live Scribe Models" "$L"
    fi
    : >"$LOG"
    nohup caffeinate -i bash "$SK/scripts/setup.sh" work >"$LOG" 2>&1 </dev/null & echo $! >"$T/setup.pid"
    echo "started. Check with: status" ;;
  work) work ;;
  status) cat "$LOG" 2>/dev/null || { echo "not started"; exit 1; }; busy && echo "... still working" || { grep -q FINISHED "$LOG" || echo "STOPPED before the end. Run install again."; } ;;
  *) sed -n 2p "$0"; exit 1 ;;
esac
