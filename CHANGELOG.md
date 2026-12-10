# Changelog

## Unreleased

`maclang speak` talks. Text becomes speech with the Mac's own voices, from the CLI (`maclang speak "…" --out hello.wav`) or from any OpenAI-style client through `POST /v1/audio/speech` (wav or raw pcm, 24 kHz mono), and `maclang voices` lists what is installed. Speech uses the same login-session routing as translation, and a synthesis that comes back empty is a `no_audio` error instead of a silent 200. `maclang transcribe` listens: it turns an audio file into text with the Mac's on-device speech recognizer, from the CLI (`maclang transcribe meeting.m4a --language ko`) or through `POST /v1/audio/transcriptions` (OpenAI-style multipart upload or raw audio), for the languages whose speech model is installed; any other language is a `not_installed` error that lists the installed ones.

## v0.1.0

First release. Apple's on-device translation now works from SSH, agents and daemons: `maclang` hands requests to a small server it keeps in your login session, so the Translation framework no longer hangs outside one. One dependency-free binary with a CLI, a LibreTranslate-compatible HTTP API and NaturalLanguage detection.
