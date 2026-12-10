# Tests

Test names start with an ID whose prefix says which layer it exercises:

| Prefix | Layer | Where | Runs in CI |
|---|---|---|---|
| `U-` | Pure logic in `LangCore` (wire format, config, routing, property lists, speech requests and containers, …). Speech: `U-SPK-1` to `U-SPK-9`. Transcription (multipart, locale resolution, formats, timeout wording): `U-STT-1` to `U-STT-5` | `Tests/LangCoreTests` | yes |
| `E-` | `LangEngine` with the mock engine, NaturalLanguage detection and error mapping. Speech: `E-SPK-1` to `E-SPK-6`. Transcription (service, upload unlinking, stale sweep): `E-STT-1` to `E-STT-4` | `Tests/LangEngineTests` | yes |
| `I-CLI-` | The release binary's CLI against the mock engine (`I-CLI-11` to `I-CLI-16` are `speak` and `voices`, `I-CLI-17` to `I-CLI-20` are `transcribe`) | `Tests/Integration/cli-contract.sh` | yes |
| `I-SRV-` | The HTTP server against the mock engine (`I-SRV-12` to `I-SRV-18` are speech and voices, `I-SRV-19` to `I-SRV-24` are transcription) | `Tests/Integration/serve-contract.sh` | yes |
| `R-` | The real Apple Translation and speech engines through an auto-started server and a LaunchAgent (`R-13` to `R-15` are speech, `R-16` and `R-17` are transcription) | `Tests/Integration/session-e2e.sh` | no |

Named steps without a numeric ID (for example `install-validation` or `undetected-source`) cover specific lifecycle and protocol edge cases in the same scripts.

## Running

```bash
swift build -c release -Xlinker -s
swift test
Tests/Integration/cli-contract.sh .build/release/maclang
Tests/Integration/serve-contract.sh .build/release/maclang
Tests/Integration/privacy-guard.sh
```

`session-e2e.sh` needs a Mac with a user logged in to a graphical session and the Translation language packs installed (the speech checks use the Korean Yuna voice when present and `R-16` recognizes that speech again, also as an m4a made with `afconvert`, which proves a server upload that is unlinked right after it is opened stays readable, so the Korean recognition model must be installed; set `E2E_SAMPLE_DIR` to keep the `R-13` audio as `sample-maclang.wav`). It isolates itself with `MACLANG_HOME`, `MACLANG_LABEL=kim.junmo.maclang.e2e` and `MACLANG_LAUNCH_AGENTS_DIR`, uses port 19091, and removes its LaunchAgent and files when it exits. It never calls the Translation framework or the speech synthesizer from the shell itself, because both block outside a GUI login session; all real translation and synthesis goes through the server.
