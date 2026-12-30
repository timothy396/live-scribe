# Changes

## 1.3 (30 December 2026)
- New main listener, Qwen3-ASR, which runs on your Mac after the meeting. On our test (9.5 minutes of real Cantonese and English meetings, corrected by ear) it got 82% of words right before any repair, against 63% for version 1.2.
- It needs 16 GB of memory and a 2 GB download, which can sit on an external drive. Writing up takes longer: allow 15 to 25 minutes for each hour of meeting.
- If it is missing, the older engines are used and you are told.

## 1.2 (30 December 2026)
- Quiet voices: the room's hum is filtered out before deciding whether someone is speaking, and Cantonese is heard twice after the meeting, once as recorded and once with quiet voices brought up. Each turn keeps the better result.
- Repair: keeps a real word the engine heard when it makes sense, shows what was heard beside a guess, and splits questions from answers.
- Check: flags clear English words that two engines heard and the repair left out.
- New correction log: `scribe.sh correct` and `scribe.sh corrections`.

To update: pull the latest files, then ask your AI to run the setup again.

## 1.1 (30 December 2026)
- Repairs the wording from the meeting's context, then checks that nothing was lost.

## 1.0 (30 December 2026)
- First version.
