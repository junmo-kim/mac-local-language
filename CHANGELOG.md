# Changelog

## Unreleased

Chat completions stream and follow schemas, and transcripts carry timestamps. `"stream": true` sends the answer as server-sent events while the model writes it (`generate --stream` in the CLI), `response_format` `json_schema` constrains the answer to JSON that follows a JSON Schema subset (`generate --schema FILE`), and transcription returns `verbose_json`, `srt` and `vtt` with sentence timings (`transcribe --format`), so OpenAI clients that stream, ask for structured output or make subtitles work unchanged.

## v0.2.0

maclang now speaks, listens and writes. `speak`, `transcribe` and `generate` bring the Mac's on-device voices, speech recognizer and language model to the CLI and to OpenAI-style endpoints (`/v1/audio/speech`, `/v1/audio/transcriptions`, `/v1/chat/completions`), through the same login-session server as translation, so they work from SSH, agents and other machines too.

## v0.1.0

First release. Apple's on-device translation now works from SSH, agents and daemons: `maclang` hands requests to a small server it keeps in your login session, so the Translation framework no longer hangs outside one. One dependency-free binary with a CLI, a LibreTranslate-compatible HTTP API and NaturalLanguage detection.
