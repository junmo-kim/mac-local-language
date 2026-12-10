# maclang

On-device translation, language detection, speech synthesis, speech recognition and text generation for macOS, as a single Swift command-line tool.

- Translates with Apple's Translation framework. Text never leaves the Mac.
- Detects languages with NaturalLanguage, in any session.
- Speaks text with the system's voices (AVSpeechSynthesizer) and answers OpenAI-style `/v1/audio/speech` requests, so a voice assistant can use it as its TTS server.
- Transcribes audio files with SpeechAnalyzer and answers OpenAI-style `/v1/audio/transcriptions` requests (multipart or raw audio), so scripts and voice assistants get speech-to-text without a cloud service.
- Generates text with Apple's on-device language model (FoundationModels) and answers OpenAI-style `/v1/chat/completions` and `/v1/models` requests, so chat clients and scripts get a local LLM without a cloud service.
- Serves a LibreTranslate-compatible HTTP API on localhost for other tools and scripts.

No third-party dependencies. Requires macOS 26 or later on Apple silicon.

## Install

```sh
mise use -g github:junmo-kim/mac-local-language
```

or download the `maclang-<tag>-macos-arm64.tar.gz` asset from a release, verify its `.sha256`, and put `maclang` on your `PATH`.

## Usage

```sh
maclang translate "The quick brown fox" --to ko
echo "Bonjour tout le monde" | maclang translate --to en --format json
maclang detect "Bonjour tout le monde"          # fr
maclang languages --from en --format json
maclang speak "안녕하세요. 음성 합성 시험입니다." --out hello.wav
echo "Good morning" | maclang speak --speed 1.2 --out morning.wav && afplay morning.wav
maclang voices --language ko
maclang transcribe meeting.m4a --language ko
maclang transcribe --list-languages
maclang generate "Summarize: …" --instructions "Answer in one sentence."
echo "Name three fruits" | maclang generate --max-tokens 60 --format json
maclang doctor
```

Common options: `--from LANG|auto` (default `auto`), `--to LANG`, `--strategy high-fidelity|low-latency` (without `--strategy`, maclang always requests high fidelity), `--format text|json|yaml`, `--timeout SEC` (default 60; must be above 0 and at most 86400), `--route auto|local|server`. TEXT is read from stdin when omitted. Language codes are the minimal BCP 47 form (`zh` is Simplified, `zh-TW` is Traditional, `pt-PT`, `en`); `zt` is accepted as an alias for Traditional Chinese.

`speak` options: `--out FILE|-` (required; `-` writes the audio to stdout), `--voice V` (a voice id or name from `maclang voices`; by default the best installed voice for the text's language), `--language L` (pick the voice for this language instead of the detected one), `--speed X` (0.25 to 4.0, default 1.0; the rate saturates at 2.0, so 2.0 to 4.0 sound the same), `--format wav|pcm` (default `wav`), `--timeout SEC` (default 30), `--route auto|local|server`. `wav` is 16-bit mono 24 kHz; `pcm` is the same samples without a header (raw s16le). TEXT is limited to 4096 characters on every route, like the HTTP `input` (longer text is `invalid_request`, exit 64). Text that produces no audio fails with `no_audio` (exit 65) instead of writing an empty file. `voices` lists the installed voices (`--format yaml|json`, always in-process).

`transcribe` options: `FILE` (required; an audio file in WAV, AIFF, CAF, M4A/AAC, MP3 or FLAC, or `-` for the bytes on stdin), `--language L` (a code such as `ko` or `en-US`; optional when only one language is installed or the system language picks one), `--format text|json|verbose_json|srt|vtt` (default `text`: the transcript and one newline; `json` prints exactly the HTTP body `{"text":"…"}`; `verbose_json`, `srt` and `vtt` print the timed formats exactly as the HTTP API returns them, see Transcription), `--timeout SEC` (default 600, because recognizing a long recording takes minutes), `--route auto|local|server`. `maclang transcribe --list-languages [--format yaml|json]` prints `installed` and `supported` recognition languages. Only installed languages work (see Limitations): any other one fails with `not_installed` (exit 69) and names the installed ones. A malformed code such as `korean` is `invalid_request` (exit 64) on `language`, with a pointer to `--list-languages`.

`generate` options: `PROMPT` (stdin when omitted), `--instructions TEXT` (system-level directions), `--temperature T` (0 to 2), `--max-tokens N` (1 to 8192; the 8192-token context holds the prompt plus the response), `--schema FILE` (answer with JSON that follows the JSON Schema in FILE; see Chat completions for the supported subset), `--stream` (print the text piece by piece as the model writes it, then one newline; not with `--format json`; a `--schema` answer arrives in one piece), `--format text|json` (default `text`: the completion and one newline; `json` prints an OpenAI chat completion like the HTTP body, with `usage` always 0), `--timeout SEC` (default 120, because the first call after a cold start loads the model and can take about 45 seconds), `--route auto|local|server`. Each call is a fresh, stateless session. A request the safety guardrails block fails with `content_blocked` (exit 65); a model that cannot run right now fails with `model_unavailable` (exit 75).

Data goes to stdout and errors to stderr as `error: <message> (<code>)`.

## Why a server?

Apple's Translation framework only works from a process that runs inside a graphical (Aqua) login session, and so does speech synthesis in practice. From SSH, a CI agent or another non-GUI context, a direct call never returns. So `maclang` decides per call (`translate`, `languages`, `speak`, `transcribe` and `generate` follow this table; `detect` and `voices` are always local):

| `--route` | engine | session | result |
|---|---|---|---|
| `local` | any | any | run in this process |
| `server` | any | any | forward to the server |
| `auto` | mock | any | local |
| `auto` | Apple | GUI | local |
| `auto` | Apple | not GUI | forward to the server |

When forwarding, the CLI checks `GET /health` on the configured host and port. If nothing answers it builds a small signed app bundle (`MacLang.app`) in its home directory and starts it with `open`, which places the server inside your GUI session, then waits for it to become healthy (set `MACLANG_AUTOSTART=0` to disable). `detect` is always local.

## HTTP API

`maclang serve [--host H] [--port N] [--max-body-kib K] [--max-audio-mib M] [--engine-timeout SEC] [--generate-timeout SEC] [--transcribe-timeout SEC]` listens on `127.0.0.1:9091` by default (see `config.json` below). The real engine refuses to start outside a GUI session (exit 75).

| Request | Notes |
|---|---|
| `GET /health` | `{"status":"ok","version":…,"pid":…,"session":…,"engine":…,"label":…,"executable":…}` |
| `POST /translate` | JSON or form body: `q` (string or array of up to 100), `source` (`auto` allowed), `target`, optional `format` (`text`), `alternatives`, `api_key` (ignored), and the extension `strategy` (`high-fidelity` or `low-latency`). Answers `{"translatedText":…}` plus `detectedLanguage` when `source` is `auto`; text whose language cannot be detected is translated as English and reported with confidence 0 (as LibreTranslate does). |
| `POST /detect` | `q` (string). Answers up to three `{"confidence":0-100,"language":…}` entries, or `unable_to_detect` when nothing can be detected. |
| `GET /languages` | Optional `?strategy=`. Answers `[{"code","name","targets"}]`, targets limited to installed language packs. |
| `POST /v1/audio/speech` | OpenAI-compatible speech. See below. |
| `POST /v1/audio/transcriptions` | OpenAI-compatible speech recognition. See below. |
| `POST /v1/chat/completions` | OpenAI-compatible chat completion, streamed with `"stream": true`, JSON with `response_format` json_schema. See below. |
| `GET /v1/models` | `{"object":"list","data":[{"id":"apple-on-device","object":"model","created":0,"owned_by":"apple"}]}` |
| `GET /voices` | Optional `?language=ko`. Answers `[{"id","name","language","quality"}]`, sorted by language, then quality (premium, enhanced, default), then id. |

### Speech

`POST /v1/audio/speech` takes the fields of OpenAI's [create speech](https://platform.openai.com/docs/api-reference/audio/createSpeech) endpoint (JSON or form body):

| field | rule |
|---|---|
| `input` | required, at most 4096 characters, not blank |
| `voice` | optional. A voice id or name from `GET /voices` (a name such as `yuna` picks the best installed voice of that name, preferring the text's language). Omitted, empty or an OpenAI preset name (`alloy`, `nova`, …) picks the best voice for the language |
| `model`, `instructions` | accepted and ignored |
| `response_format` | `wav` (default) or `pcm`; `mp3`, `opus`, `aac` and `flac` are rejected with `invalid_request` |
| `speed` | 0.25 to 4.0, default 1.0 (approximate; the rate saturates at 2.0, so values above 2.0 sound like 2.0, see Limitations) |
| `language` | maclang extension: language of the voice to pick, for example `ko` |
| `stream_format` | `audio` only |

A `200` answers the whole file with `Content-Type: audio/wav` (RIFF/WAVE, PCM 16-bit little-endian, mono, 24000 Hz) or `audio/pcm`, and a `Content-Length`. The `Authorization` header is ignored. Synthesis that yields (almost) no audio is a `422 no_audio`, never an empty `200`.

```sh
curl -s http://127.0.0.1:9091/v1/audio/speech \
  -H 'Content-Type: application/json' \
  -d '{"model":"tts-1","input":"오늘 저녁 일곱 시에 거실 불을 켜 드릴게요.","voice":"yuna","response_format":"wav"}' \
  -o speech.wav
```

Speech runs on its own queue, so a long synthesis does not hold translations back. Server logs show only the request line.

### Transcription

`POST /v1/audio/transcriptions` takes the upload of OpenAI's [create transcription](https://platform.openai.com/docs/api-reference/audio/createTranscription) endpoint, as `multipart/form-data`:

| part | rule |
|---|---|
| `file` | required; the audio (WAV, AIFF, CAF, M4A/AAC, MP3 or FLAC; file name and part type do not matter) |
| `language` | optional; `ko`, `en-US`, … Resolved to an installed recognition language. Omit it only if one language is installed (or the system language is one of several) |
| `response_format` | `json` (default, `{"text":"…"}`), `text` (`text/plain`, the transcript without a trailing newline), `verbose_json`, `srt` (`text/plain`) or `vtt` (`text/vtt`); see below |
| `model`, `prompt`, `temperature`, `timestamp_granularities[]` | accepted and ignored |

As a maclang extension the body may also be the raw audio (`Content-Type: audio/*` or `application/octet-stream`), with the options in the query string (`?language=ko&response_format=text`). Any other `Content-Type` is `invalid_request` on `Content-Type`. A silent recording is a normal `200` with `{"text":""}`; a file with no audio frames is `422 no_audio`; undecodable bytes are `invalid_request` on `file`. Uploads are limited to 25 MiB (`serve --max-audio-mib`; only `POST` on this path gets it, every other path and method keeps `--max-body-kib`), run on their own queue under `serve --transcribe-timeout` (default 600 s; a timeout names it in the `fix`), and are kept only in a private temporary file (directory 0700, file 0600) that is unlinked as soon as the decoder has opened it, so a timeout, a signal or an exit cannot leave the audio behind (`serve` also removes `maclang-*` directories older than 10 minutes from the temp directory at start, in case a crash interrupted one). Over the size limit, split the recording or raise `--max-audio-mib`. A connection that sends nothing for 30 seconds is dropped (the timer restarts with every received chunk, so a slow upload is fine) and logged as `? -> dropped (idle)`. `Expect: 100-continue` is honored (curl sends it for bodies over 1 MiB): an upload within the limit gets `100 Continue` at once, an oversized one the `413` before any body is sent. Server logs show only the request line.

`verbose_json` is `{"task":"transcribe","language":"korean","duration":9.853,"text":"…","segments":[{"id":0,"start":0,"end":3.3,"text":"…"},…]}` in that key order: `language` is the English name of the recognition language, `duration` the length of the audio in seconds, and each segment one sentence with its start and end in seconds (milliseconds precision). Segments end at sentence punctuation and where the recognizer ends a result; their times come from the recognizer's word timings, never go backwards and stay within `duration`. `srt` and `vtt` are the same segments as SubRip (numbered cues, `00:00:03,300`) and WebVTT (`WEBVTT` header, `00:00:03.300`) subtitles; a recording without speech gives an empty `srt` and a `vtt` with only its header. Segments carry no token, log-probability or word lists.

```sh
curl -s http://127.0.0.1:9091/v1/audio/transcriptions -F file=@speech.wav -F model=whisper-1 -F language=ko
# {"text":"오늘 저녁 7시에 거실 불을 켜 드릴게요."}
curl -s http://127.0.0.1:9091/v1/audio/transcriptions -F file=@speech.wav -F language=ko -F response_format=srt
curl -s 'http://127.0.0.1:9091/v1/audio/transcriptions?language=ko&response_format=text' \
  -H 'Content-Type: audio/wav' --data-binary @speech.wav
```

### Chat completions

`POST /v1/chat/completions` takes the JSON of OpenAI's [create chat completion](https://platform.openai.com/docs/api-reference/chat/create) endpoint and answers with the on-device model:

| field | rule |
|---|---|
| `messages` | required, non-empty. Each entry has a `role` (`system`, `developer`, `user`, `assistant`) and `content` (a string or `[{"type":"text","text":…}]`). The last entry must be a non-blank `user` message. Image parts are rejected (use `macvis ask` for images). `system` and `developer` messages become the model's instructions; earlier `user` and `assistant` turns are passed as a transcript before the last message |
| `model` | accepted and ignored (the answer always says `apple-on-device`) |
| `temperature` | optional, 0 to 2 |
| `max_tokens`, `max_completion_tokens` | optional, 1 to 8192 (`max_completion_tokens` wins when both are sent) |
| `stream` | `true` streams the answer as server-sent events (below); `false` or omitted returns one JSON completion |
| `stream_options` | with `stream`: `{"include_usage":true}` adds a final usage chunk (counts are 0) |
| `n` | `1` only |
| `response_format` | `{"type":"text"}` (default) or `{"type":"json_schema","json_schema":{"name":…,"schema":{…}}}` (below); `json_object` is `invalid_request` (the model needs a schema to guarantee JSON; the `fix` shows the json_schema form) |
| `tools`, `tool_choice` | rejected with `invalid_request` |
| `top_p`, `user`, `seed`, … | accepted and ignored |

A `200` answers `{"id":"chatcmpl-…","object":"chat.completion","created":…,"model":"apple-on-device","choices":[{"index":0,"message":{"role":"assistant","content":"…"},"finish_reason":"stop"}],"usage":{…}}` in that key order. The on-device model does not report token counts, so every `usage` number is 0. Every request starts a new model session (the server keeps no conversation), runs on its own queue and is bounded by `serve --generate-timeout` (default 120 s). The `Authorization` header is ignored. Server logs show only the request line, never prompts or completions.

```sh
curl -s http://127.0.0.1:9091/v1/chat/completions \
  -H 'Content-Type: application/json' \
  -d '{"model":"gpt-4o","messages":[{"role":"system","content":"Answer in one short sentence."},{"role":"user","content":"What is the capital of South Korea?"}]}'
```

With `"stream": true` the answer is `Content-Type: text/event-stream`: `data: {…}` events of `chat.completion.chunk` objects (same `id` and `created` throughout), first the assistant role, then one event per piece of text as the model writes it (`"delta":{"content":"…"}`), then an empty delta with `"finish_reason":"stop"`, the usage chunk if asked for, and `data: [DONE]`. The headers wait for the first piece, so an error before it (a blocked prompt, an unavailable model, the queue timeout) is the ordinary JSON error response; an error after it is sent as one `data:` event holding the same error body, and the stream ends without `[DONE]`. Server logs show `-> 200 stream` (or the error code, or `dropped` when the client went away).

With `response_format` `json_schema`, the content is JSON that follows the schema: the model is constrained by FoundationModels' guided generation, not merely asked. The schema may use `type` (`object`, `string`, `integer`, `number`, `boolean`, `array`; one type per node), `properties`, `required` (other properties may be left out), `items` (one schema), `enum` (strings only), `additionalProperties: false`, local `$ref` into `$defs` or `definitions` at the root (inlined; not recursive), and the annotations `title`, `description`, `default`, `examples`, `$schema`, `$id`, `$comment`; at most 10 levels and 100 properties per object. Any other keyword (`minimum`, `pattern`, `format`, `anyOf`, a `null` type, …) is `invalid_request` with `field` set to its place in the schema (for example `response_format.json_schema.schema.properties.age`) and `received` set to the keyword, because ignoring it would return JSON that does not honor it. `strict` is accepted and ignored (the answer is always constrained). Keys come back in the model's order, not the schema's. Streamed, a schema answer is a single content event with the whole JSON.

```sh
curl -sN http://127.0.0.1:9091/v1/chat/completions -H 'Content-Type: application/json' \
  -d '{"messages":[{"role":"user","content":"Describe Seoul in three sentences."}],"stream":true}'
curl -s http://127.0.0.1:9091/v1/chat/completions -H 'Content-Type: application/json' \
  -d '{"messages":[{"role":"user","content":"What is the capital of South Korea?"}],"response_format":{"type":"json_schema","json_schema":{"name":"capital","schema":{"type":"object","properties":{"city":{"type":"string"}},"required":["city"]}}}}'
```

OpenAI client libraries work by pointing their base URL at the server, for example `OpenAI(base_url="http://127.0.0.1:9091/v1", api_key="unused")` in Python.

The API accepts JSON and `application/x-www-form-urlencoded` bodies with a `Content-Length` (multipart only on `/v1/audio/transcriptions`, no chunked uploads), sends no CORS headers, and is meant for local clients; it has no authentication, so keep it bound to loopback unless you know what you are doing.

Errors are `{"error":"…","code":"…","fix":"…"}`, plus `"field"` and `"received"` (an echo of the offending input) when they apply, always in that key order. `error` is the human message (kept for LibreTranslate compatibility), `fix` is the next action to take. The CLI prints `error: <message> (<code>)` on stderr, followed by `fix:` (and `field:` / `received:`) lines; when it forwarded the request, those come from the server's answer. The table lists each code's default fix; many errors carry a more specific one.

| code | HTTP | CLI exit | Fix (default) |
|---|---|---|---|
| `invalid_request` | 400 | 64 | see `maclang <command> --help`; HTTP API: `POST /translate {"q":"Hello","source":"auto","target":"ko"}` |
| `unsupported_language` | 400 | 69 | list installed pairs with `maclang languages --from <source>` (HTTP: `GET /languages`) and use one of the listed codes |
| `not_installed` | 400 | 69 | install the pair in System Settings > General > Language & Region > Translation Languages, or omit `--strategy` (maclang then requests high fidelity). For transcription: pick an installed language (`maclang transcribe --list-languages`); maclang does not download speech models |
| `unable_to_detect` | 400 | 65 (`detect` only) | pass the language explicitly (`--from <code>`; HTTP: `"source"`) |
| `payload_too_large` | 413 | 64 | split the text into smaller requests, or start the server with a larger `serve --max-body-kib` (audio uploads: `--max-audio-mib`) |
| `unsupported_voice` | 400 | 69 | list voices with `maclang voices --language <code>` (HTTP: `GET /voices?language=<code>`) and pass an id or name, or omit voice for the best voice of the text's language |
| `no_audio` | 422 | 65 | (speech) the voice produced no audio for this text; send text with speakable words (not only punctuation or symbols) or pick another voice (`maclang voices`); if every request fails, run `maclang doctor` and check the server log |
| `content_blocked` | 422 | 65 | (generation) rephrase the prompt; Apple's on-device safety guardrails blocked this request or its response |
| `model_unavailable` | 503 | 75 | (generation) if this Mac is locked, unlock it and retry; make sure Apple Intelligence is on (System Settings > Apple Intelligence & Siri); run `maclang doctor`. The message names the original framework error (for example `ModelManagerServices.ModelManagerError 1013`) or the availability reason |
| `not_found` | 404 | 64 | use `GET /health`, `POST /translate`, `POST /detect`, `GET /languages`, `POST /v1/audio/speech`, `POST /v1/audio/transcriptions`, `GET /voices`, `POST /v1/chat/completions` or `GET /v1/models` |
| `method_not_allowed` | 405 | 64 | use the method listed for this path |
| `timeout` | 504 | 75 | retry; for long texts raise `--timeout` (CLI) or `serve --engine-timeout` (transcription: `serve --transcribe-timeout`); check `maclang service status` |
| `session_unavailable` | CLI only | 75 | log in to this Mac's desktop (a locked screen is fine), then retry; check `maclang doctor` and the server log |
| `invalid_config` | CLI only | 78 | fix or delete `config.json` in the maclang home (example: `{"host":"127.0.0.1","port":9091}`) or rerun `maclang service install --port <N>` |
| `internal` | 500 | 1 | retry; if it persists, check the server log and `maclang doctor` |

`--format json` on the CLI prints exactly the body the HTTP API returns (for `generate` over the server route; in-process runs make their own `id` and `created`). Server logs never contain request text, translations, prompts, completions or voice choices. A prompt that is too long for the 8192-token context is `invalid_request` on `messages`, and a prompt in a language the model does not support is `unsupported_language`.

## Run it as a service

```sh
maclang service install --port 9091   # writes config.json and a LaunchAgent, then loads it
maclang service status
maclang service stop | start
maclang service uninstall
```

State lives in `~/Library/Application Support/maclang` (`config.json`, `MacLang.app`, `logs/server.log`). `MACLANG_HOME`, `MACLANG_LABEL` and `MACLANG_LAUNCH_AGENTS_DIR` relocate it, which is useful for testing.

## Limitations

- The server only runs while a user is logged in to a graphical session. Nothing translates or speaks before login, and with FileVault the login screen comes first.
- Language packs are installed in System Settings > General > Language & Region > Translation Languages. A missing pack is reported as `not_installed`. Without `--strategy`, maclang uses the system's preferred strategy (high fidelity on macOS 27); `low-latency` usually needs its own packs.
- Output quality is that of Apple's on-device models, which tend to be literal.
- Speech is `wav` or `pcm` only (24 kHz mono 16-bit); there is no mp3, opus, aac or flac, and no streaming. `speed` maps to the synthesizer's rate (0.5 x speed, capped at the rate's maximum of 1.0), whose tempo is not linear, so it is approximate; because the rate saturates at speed 2.0, speeds from 2.0 to 4.0 sound the same. Voices come from System Settings > Accessibility > Spoken Content > System Voice > Manage Voices; a voice you pick by name that is not installed is `unsupported_voice`. A text longer than a few hundred characters can exceed the default 30 s limit (`serve --engine-timeout`, `speak --timeout`). The API has no authentication, as above.
- Transcription works only for languages whose speech model is already installed on the Mac (`maclang transcribe --list-languages` shows `installed` and `supported`). maclang never downloads models, and asking for another language fails with `not_installed` instead of the framework's misleading "Audio format is not supported". Timestamps are per sentence (`verbose_json`, `srt`, `vtt`); there are no word-level timestamps (`timestamp_granularities[]` is ignored), no streaming and no translation of the result. Like speech, it needs the graphical login session (outside it the CLI forwards to the server), and uploads over 25 MiB are refused.
- Generation uses Apple's small on-device model: no tool calling, no images, no JSON mode without a schema (`json_object`), `n` is 1 and `usage` is always 0. Structured output supports the JSON Schema subset listed under Chat completions, and a streamed schema answer arrives in one piece. The context is 8192 tokens for prompt plus response. The first call after the model was unloaded can take about 45 seconds (`--timeout`, `serve --generate-timeout`), the following ones about a second. Like the other engines it needs the graphical login session. After a long time with the screen locked the framework has been seen to fail with `ModelManagerError 1013`; maclang reports it as `model_unavailable` with that code in the message instead of hiding it.
- `MACLANG_ENGINE=mock` swaps in a fake engine for tests. It is not for real use.

## Development

```sh
swift build -c release -Xlinker -s
swift test
Tests/Integration/cli-contract.sh .build/release/maclang
Tests/Integration/serve-contract.sh .build/release/maclang
```

`Tests/Integration/session-e2e.sh` exercises the real engine and LaunchAgent and needs a graphical login session. It is not run in CI.

Releases: write the release's one-paragraph highlight under `## Unreleased` in `CHANGELOG.md` and rename it to `## vX.Y.Z` before tagging. `scripts/gen-release-notes.sh` puts it at the top of the GitHub release notes, followed by the commit list.

## License

MIT, see [LICENSE](LICENSE).
