# Live Scribe

A skill that lets your AI record a meeting on your Mac, transcribe it there with the speakers told apart (Cantonese, English and Mandarin mixed), and write a clean transcript and notes.

It works with AI agents that can run commands on your Mac, such as Claude Code or Codex. It does not work in a web chat, or on Windows or Linux.

## Install

Paste this to your AI:

> Clone https://github.com/timothy396/live-scribe into your skills folder, read SKILL.md, and set it up for me.

For Claude Code, that folder is `~/.claude/skills/live-scribe`. Setup explains what it installs and asks before it starts. It downloads about 3.5 GB, then tests itself.

To update: ask your AI to pull the newest files and run the setup again. Your voices, words and recordings are kept.

Then say "record this meeting", and "stop" when it ends.

## You need

- A Mac with an Apple chip and 16 GB of memory or more (it works with 8 GB, but less accurately). macOS 26 or later is best: older versions lack Apple's newer speech models, so transcripts are less accurate.
- [Homebrew](https://brew.sh) and Apple's command line tools (`xcode-select --install`).
- Cantonese and English turned on in System Settings > Keyboard > Dictation.

## Privacy

Recordings and speech recognition stay on your Mac once setup shows live captions as ready. The transcript text goes to whichever AI you use. Tell people you are recording.

## Good to know

- This is an early version. So far it has only been used on macOS 27, and the live recording step has had less testing in this version than the rest. Try a short recording first.
- Check names, prices and dates: speech recognition gets some wrong.
- The recorder is not signed by Apple. Its source is in `source/`.

## Built with

[FluidAudio](https://github.com/FluidInference/FluidAudio) (speaker separation and SenseVoice), [Qwen3-ASR](https://github.com/QwenLM/Qwen3-ASR) through [mlx-qwen3-asr](https://github.com/moona3k/mlx-qwen3-asr) (the main listener, downloaded at setup, Apache 2.0), [whisper.cpp](https://github.com/ggml-org/whisper.cpp), and Apple's speech recognition. Their licences are in `licences/`.

## Licence

[MIT](LICENSE): use it, change it and share it, with no warranty. The parts listed above and the speech models keep their own licences.
