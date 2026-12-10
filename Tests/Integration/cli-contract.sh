#!/usr/bin/env bash
# CLI contract test. Usage: cli-contract.sh <maclang-binary>
# Everything runs against the mock engine (MACLANG_ENGINE=mock) except the doctor check,
# which must work without it. The real Translation framework is never called here.
set -euo pipefail

bin=${1:?usage: cli-contract.sh <binary>}
export MACLANG_HOME MACLANG_AUTOSTART=0
MACLANG_HOME=$(mktemp -d)
server_pid=""
cleanup() {
  [[ -n "$server_pid" ]] && kill "$server_pid" 2>/dev/null && wait "$server_pid" 2>/dev/null
  rm -rf "$MACLANG_HOME"
}
trap cleanup EXIT
port=19091

fail() { echo "FAIL: $*" >&2; exit 1; }
now_ms() { perl -MTime::HiRes=time -e 'printf "%d\n", time()*1000'; }
expect_eq() { [[ "$2" == "$3" ]] || fail "$1: expected [$3], got [$2]"; }
mock() { MACLANG_ENGINE=mock "$@"; }
# every error ends with a `fix:` line (self-healing guide); $1 = stderr file, $2 = text the fix must contain
expect_fix() { grep -q '^fix: .*'"$2" "$1" || fail "fix line missing/wrong ($2): $(cat "$1")"; }

# --version
expect_eq "version" "$("$bin" --version)" "maclang 0.3.0"

# I-CLI-1: text / json / yaml
expect_eq "I-CLI-1 text" "$(mock "$bin" translate "hello" --from en --to ko)" "[mock en→ko] hello"
expect_eq "I-CLI-1 json" "$(mock "$bin" translate "hello" --from en --to ko --format json)" '{"translatedText":"[mock en→ko] hello"}'
expect_eq "I-CLI-1 yaml" "$(mock "$bin" translate "hello" --from en --to ko --format yaml)" 'translatedText: "[mock en→ko] hello"'
auto=$(mock "$bin" translate "Bonjour tout le monde" --to ko --format json)
[[ "$auto" == '{"translatedText":"[mock fr→ko] Bonjour tout le monde","detectedLanguage":{"confidence":'*',"language":"fr"}}' ]] \
  || fail "I-CLI-1 auto json: $auto"
expect_eq "I-CLI-1 alias zt" "$(mock "$bin" translate "x" --from en --to zt)" "[mock en→zh-TW] x"
expect_eq "I-CLI-1 languages json" "$(mock "$bin" languages --format json)" \
  '[{"code":"en","name":"English","targets":["ja","ko"]},{"code":"ko","name":"Korean","targets":["en"]}]'
expect_eq "I-CLI-1 languages --from" "$(mock "$bin" languages --from ko --format json)" \
  '[{"code":"ko","name":"Korean","targets":["en"]}]'
mock "$bin" languages | grep -q '^- code: en$' || mock "$bin" languages | grep -q 'code: en' || fail "I-CLI-1 languages yaml"
set +e
mock "$bin" translate "x" --from en --to xx >/dev/null 2>"$MACLANG_HOME/err"; rc=$?
set -e
expect_eq "I-CLI-1 unsupported exit" "$rc" "69"
grep -q 'unsupported_language' "$MACLANG_HOME/err" || fail "I-CLI-1 unsupported stderr"
expect_fix "$MACLANG_HOME/err" 'maclang languages --from'
grep -q '^field: target$' "$MACLANG_HOME/err" || fail "I-CLI-1 field echo: $(cat "$MACLANG_HOME/err")"
grep -q '^received: xx$' "$MACLANG_HOME/err" || fail "I-CLI-1 received echo"

# I-CLI-2: stdin (one trailing newline stripped)
expect_eq "I-CLI-2 stdin" "$(printf 'hello\n' | mock "$bin" translate --from en --to ko)" "[mock en→ko] hello"
expect_eq "I-CLI-2 stdin multi-line" "$(printf 'a\nb\n' | mock "$bin" translate --from en --to ko --format json)" '{"translatedText":"[mock en→ko] a\nb"}'

# I-CLI-3: empty input -> 64
for input in "" "   " $'\n'; do
  set +e; printf '%s' "$input" | mock "$bin" translate --from en --to ko >/dev/null 2>&1; rc=$?; set -e
  expect_eq "I-CLI-3 empty stdin [$input]" "$rc" "64"
done
set +e; printf '' | mock "$bin" translate --from en --to ko >/dev/null 2>"$MACLANG_HOME/err"; set -e
expect_fix "$MACLANG_HOME/err" 'maclang translate'
grep -q '^error: input text is empty (invalid_request)$' "$MACLANG_HOME/err" || fail "empty input message"
set +e; mock "$bin" translate "  " --from en --to ko >/dev/null 2>&1; rc=$?; set -e
expect_eq "I-CLI-3 blank arg" "$rc" "64"
set +e; mock "$bin" translate "x" --from en >/dev/null 2>&1; rc=$?; set -e
expect_eq "I-CLI-3 missing --to" "$rc" "64"
set +e; "$bin" bogus >/dev/null 2>&1; rc=$?; set -e
expect_eq "unknown command" "$rc" "64"

# timeout-bounds: timeouts must be finite and in (0, 86400]
for bad in 0 -1 nan inf 86401 abc; do
  set +e; mock "$bin" translate "x" --from en --to ko --timeout "$bad" >/dev/null 2>&1; rc=$?; set -e
  expect_eq "timeout-bounds --timeout $bad" "$rc" "64"
done
set +e; mock "$bin" serve --engine-timeout 0 >/dev/null 2>&1; rc=$?; set -e
expect_eq "timeout-bounds --engine-timeout 0" "$rc" "64"
expect_eq "timeout-bounds max accepted" "$(mock "$bin" translate "x" --from en --to ko --timeout 86400)" "[mock en→ko] x"
# strategy-help: the default strategy is documented
"$bin" translate --help | grep -q 'Without --strategy, maclang always requests high fidelity.' || fail "strategy-help help text"

# I-CLI-4: detect uses the real NaturalLanguage framework
expect_eq "I-CLI-4 text" "$("$bin" detect "Bonjour tout le monde")" "fr"
d=$("$bin" detect "Bonjour tout le monde" --format json)
[[ "$d" == '[{"confidence":'*',"language":"fr"}'* ]] || fail "I-CLI-4 json: $d"
set +e; "$bin" detect "12345" >/dev/null 2>&1; rc=$?; set -e
expect_eq "I-CLI-4 undetectable" "$rc" "65"

# I-CLI-9: --timeout bounds a slow engine
start=$(now_ms)
set +e; MACLANG_MOCK_DELAY_MS=3000 mock "$bin" translate "x" --from en --to ko --timeout 1 >/dev/null 2>"$MACLANG_HOME/err"; rc=$?; set -e
elapsed=$(( $(now_ms) - start ))
expect_eq "I-CLI-9 exit" "$rc" "75"
(( elapsed < 2000 )) || fail "I-CLI-9 took ${elapsed}ms"
grep -q 'timeout' "$MACLANG_HOME/err" || fail "I-CLI-9 stderr"

# I-CLI-10: doctor never touches the Translation framework outside a GUI session
session=$(/bin/launchctl managername 2>/dev/null || echo unknown)
start=$(now_ms)
set +e; out=$(env -u MACLANG_ENGINE "$bin" doctor --format json 2>"$MACLANG_HOME/err"); rc=$?; set -e
elapsed=$(( $(now_ms) - start ))
expect_eq "I-CLI-10 exit" "$rc" "0"
echo "$out" | grep -q "\"session\":\"$session\"" || fail "I-CLI-10 session: $out"
if [[ "$session" != "Aqua" ]]; then
  (( elapsed < 3000 )) || fail "I-CLI-10 took ${elapsed}ms"
  echo "$out" | grep -q '"translation"' && fail "I-CLI-10 translation key outside Aqua"
fi
echo "$out" | grep -q '"version":"0.3.0"' || fail "I-CLI-10 version"
for key in macos strategy_api engine home label bundle agent server; do
  echo "$out" | grep -q "\"$key\":" || fail "I-CLI-10 missing key $key"
done

# --- speech (mock engine) ---
wav_info() { python3 -I -c 'import sys,wave; w=wave.open(sys.argv[1]); print(w.getnchannels(), w.getsampwidth()*8, w.getframerate(), w.getnframes())' "$1"; }

# I-CLI-11: speak writes a 24 kHz mono 16-bit wav and prints nothing
set +e; mock "$bin" speak "안녕하세요" --out "$MACLANG_HOME/f.wav" >"$MACLANG_HOME/out" 2>"$MACLANG_HOME/err"; rc=$?; set -e
expect_eq "I-CLI-11 exit" "$rc" "0"
[[ ! -s "$MACLANG_HOME/out" ]] || fail "I-CLI-11 stdout not empty"
[[ ! -s "$MACLANG_HOME/err" ]] || fail "I-CLI-11 stderr not empty: $(cat "$MACLANG_HOME/err")"
read -r ch bits rate frames <<<"$(wav_info "$MACLANG_HOME/f.wav")"
expect_eq "I-CLI-11 wav format" "$ch $bits $rate" "1 16 24000"
(( frames > 5000 )) || fail "I-CLI-11 frames $frames"
[[ "$(head -c 4 "$MACLANG_HOME/f.wav")" == "RIFF" ]] || fail "I-CLI-11 RIFF"
# an existing file is replaced; text can be given after the options too
mock "$bin" speak --out "$MACLANG_HOME/f.wav" "hello there" --voice Mockb
expect_eq "I-CLI-11 replaced" "$(wav_info "$MACLANG_HOME/f.wav" | cut -d' ' -f1-3)" "1 16 24000"

# I-CLI-12: --out - sends raw pcm to stdout; stdin is the text source
printf 'hi\n' | mock "$bin" speak --out - --format pcm --voice Mockb >"$MACLANG_HOME/out.pcm" 2>"$MACLANG_HOME/err"
n=$(wc -c <"$MACLANG_HOME/out.pcm" | tr -d ' ')
(( n >= 4798 && n <= 4802 )) || fail "I-CLI-12 pcm bytes $n"   # 2 characters x 0.05 s x 24000 Hz x 2 bytes
[[ ! -s "$MACLANG_HOME/err" ]] || fail "I-CLI-12 stderr not empty: $(cat "$MACLANG_HOME/err")"
mock "$bin" speak "hello" --out - --voice Mockb 2>/dev/null | head -c 4 | grep -q RIFF || fail "I-CLI-12 wav on stdout"

# I-CLI-11: the 4096-character limit of the HTTP API holds on every route of the CLI
long_text=$(python3 -I -c 'print("a" * 4097)')
for route in local server; do
  set +e; mock "$bin" speak "$long_text" --out "$MACLANG_HOME/long.wav" --route $route >/dev/null 2>"$MACLANG_HOME/err"; rc=$?; set -e
  expect_eq "I-CLI-11 4097 characters ($route) exit" "$rc" "64"
  grep -q '^field: TEXT$' "$MACLANG_HOME/err" || fail "I-CLI-11 4097 characters ($route) field: $(cat "$MACLANG_HOME/err")"
  grep -q '^received: 4097 characters$' "$MACLANG_HOME/err" || fail "I-CLI-11 4097 characters ($route) received: $(cat "$MACLANG_HOME/err")"
  expect_fix "$MACLANG_HOME/err" '4096'
  [[ ! -e "$MACLANG_HOME/long.wav" ]] || fail "I-CLI-11 4097 characters ($route) wrote a file"
done
python3 -I -c 'print("a" * 4096)' | mock "$bin" speak --out "$MACLANG_HOME/ok4096.wav" --route local || fail "I-CLI-11 4096 characters must pass"

# I-CLI-11: --help says that rate saturates at speed 2.0
"$bin" speak --help | tr '\n' ' ' | grep -q 'saturates at 2.0' || fail "I-CLI-11 speak --help must say that the rate saturates at --speed 2.0"

# I-CLI-13: errors carry a fix; usage 64, unknown voice 69
set +e; mock "$bin" speak "hello" >/dev/null 2>"$MACLANG_HOME/err"; rc=$?; set -e
expect_eq "I-CLI-13 --out missing exit" "$rc" "64"
expect_fix "$MACLANG_HOME/err" '--out speech.wav'
grep -q '^field: --out$' "$MACLANG_HOME/err" || fail "I-CLI-13 --out field: $(cat "$MACLANG_HOME/err")"
set +e; mock "$bin" speak "hello" --out - --format mp3 >/dev/null 2>"$MACLANG_HOME/err"; rc=$?; set -e
expect_eq "I-CLI-13 --format mp3 exit" "$rc" "64"
grep -q '^received: mp3$' "$MACLANG_HOME/err" || fail "I-CLI-13 format echo: $(cat "$MACLANG_HOME/err")"
expect_fix "$MACLANG_HOME/err" 'wav'
set +e; mock "$bin" speak "hello" --out - --speed 9 >/dev/null 2>"$MACLANG_HOME/err"; rc=$?; set -e
expect_eq "I-CLI-13 --speed 9 exit" "$rc" "64"
grep -q '^field: --speed$' "$MACLANG_HOME/err" || fail "I-CLI-13 speed field: $(cat "$MACLANG_HOME/err")"
set +e; mock "$bin" speak "안녕하세요" --out "$MACLANG_HOME/nope.wav" --voice nope >/dev/null 2>"$MACLANG_HOME/err"; rc=$?; set -e
expect_eq "I-CLI-13 --voice nope exit" "$rc" "69"
grep -q 'unsupported_voice' "$MACLANG_HOME/err" || fail "I-CLI-13 voice stderr"
expect_fix "$MACLANG_HOME/err" 'maclang voices'
[[ ! -e "$MACLANG_HOME/nope.wav" ]] || fail "I-CLI-13 file written despite the error"
set +e; mock "$bin" speak "   " --out - >/dev/null 2>"$MACLANG_HOME/err"; rc=$?; set -e
expect_eq "I-CLI-13 blank exit" "$rc" "64"
expect_fix "$MACLANG_HOME/err" 'maclang speak'
set +e; printf '' | mock "$bin" speak --out - >/dev/null 2>&1; rc=$?; set -e
expect_eq "I-CLI-13 empty stdin exit" "$rc" "64"
set +e; mock "$bin" speak "hello" --out "$MACLANG_HOME/no-such-dir/x.wav" >/dev/null 2>"$MACLANG_HOME/err"; rc=$?; set -e
expect_eq "I-CLI-13 unwritable exit" "$rc" "64"
grep -q '^field: --out$' "$MACLANG_HOME/err" || fail "I-CLI-13 unwritable field: $(cat "$MACLANG_HOME/err")"
set +e; mock "$bin" speak "hello" --out - --language xx-INVALID >/dev/null 2>"$MACLANG_HOME/err"; rc=$?; set -e
expect_eq "I-CLI-13 --language exit" "$rc" "64"
set +e; mock "$bin" speak "hello" --out - --language ja >/dev/null 2>"$MACLANG_HOME/err"; rc=$?; set -e
expect_eq "I-CLI-13 language without voice exit" "$rc" "69"
"$bin" speak --help | grep -q -- '--out' || fail "I-CLI-13 speak --help"
"$bin" voices --help | grep -q -- '--language' || fail "I-CLI-13 voices --help"
"$bin" --help | grep -q '^  speak ' || fail "I-CLI-13 usage lists speak"
"$bin" --help | grep -q '^  voices ' || fail "I-CLI-13 usage lists voices"
set +e; unknown=$("$bin" bogus 2>&1 >/dev/null); set -e
[[ "$unknown" == *"speak, voices"* ]] || fail "I-CLI-13 unknown command lists speak, voices: $unknown"

# I-CLI-14: no audio is exit 65, never an empty file
set +e; mock "$bin" speak "[[silent]]" --out "$MACLANG_HOME/silent.wav" --voice Mocka >/dev/null 2>"$MACLANG_HOME/err"; rc=$?; set -e
expect_eq "I-CLI-14 exit" "$rc" "65"
grep -q '(no_audio)' "$MACLANG_HOME/err" || fail "I-CLI-14 stderr: $(cat "$MACLANG_HOME/err")"
expect_fix "$MACLANG_HOME/err" 'maclang doctor'
[[ ! -e "$MACLANG_HOME/silent.wav" ]] || fail "I-CLI-14 wrote a file"

# I-CLI-15: voices, same JSON as GET /voices
expect_eq "I-CLI-15 json" "$(mock "$bin" voices --format json)" \
  '[{"id":"mock.en","name":"Mockb","language":"en-US","quality":"default"},{"id":"mock.ko.premium","name":"Mocka (Premium)","language":"ko-KR","quality":"premium"},{"id":"mock.ko.compact","name":"Mocka","language":"ko-KR","quality":"default"}]'
expect_eq "I-CLI-15 ko ids" "$(mock "$bin" voices --language ko --format json | python3 -I -c 'import json,sys; print([v["id"] for v in json.load(sys.stdin)])')" "['mock.ko.premium', 'mock.ko.compact']"
expect_eq "I-CLI-15 yaml" "$(mock "$bin" voices --language en | grep -c '^  id: mock.en$')" 1
expect_eq "I-CLI-15 empty" "$(mock "$bin" voices --language ja --format json)" "[]"
set +e; mock "$bin" voices --language xx-INVALID >/dev/null 2>&1; rc=$?; set -e
expect_eq "I-CLI-15 bad language exit" "$rc" "64"
set +e; mock "$bin" voices --format text >/dev/null 2>&1; rc=$?; set -e
expect_eq "I-CLI-15 bad format exit" "$rc" "64"

# --- transcription (mock engine) ---
make_wav() { python3 -I -c 'import sys,wave,struct; w=wave.open(sys.argv[1],"wb"); w.setnchannels(1); w.setsampwidth(2); w.setframerate(16000); w.writeframes(b"".join(struct.pack("<h", (i%100)*50) for i in range(int(sys.argv[2])))); w.close()' "$1" "$2"; }
make_wav "$MACLANG_HOME/t.wav" 16000
make_wav "$MACLANG_HOME/empty.wav" 0
printf 'this is not audio' >"$MACLANG_HOME/corrupt.bin"

# I-CLI-17: transcribe prints the text and one newline; json is the HTTP body; stdin works with "-"
set +e; mock "$bin" transcribe "$MACLANG_HOME/t.wav" --language ko >"$MACLANG_HOME/out" 2>"$MACLANG_HOME/err"; rc=$?; set -e
expect_eq "I-CLI-17 exit" "$rc" "0"
expect_eq "I-CLI-17 text" "$(cat "$MACLANG_HOME/out")" "[mock ko-KR] 16000 frames"
expect_eq "I-CLI-17 one line" "$(wc -l <"$MACLANG_HOME/out" | tr -d ' ')" 1
[[ ! -s "$MACLANG_HOME/err" ]] || fail "I-CLI-17 stderr not empty: $(cat "$MACLANG_HOME/err")"
expect_eq "I-CLI-17 json" "$(mock "$bin" transcribe "$MACLANG_HOME/t.wav" --language ko --format json)" '{"text":"[mock ko-KR] 16000 frames"}'
expect_eq "I-CLI-17 options before FILE" "$(mock "$bin" transcribe --language en --format text "$MACLANG_HOME/t.wav")" "[mock en-US] 16000 frames"
expect_eq "I-CLI-17 stdin" "$(mock "$bin" transcribe - --language ko <"$MACLANG_HOME/t.wav")" "[mock ko-KR] 16000 frames"
expect_eq "I-CLI-17 stdin json" "$(mock "$bin" transcribe - --language ko --format json <"$MACLANG_HOME/t.wav")" '{"text":"[mock ko-KR] 16000 frames"}'
[[ -z "$(find "${TMPDIR:-/tmp}" -maxdepth 1 -name 'maclang-*' -newer "$MACLANG_HOME/t.wav" 2>/dev/null)" ]] || fail "I-CLI-17 stdin left a temp directory"

# I-CLI-18: errors carry a fix; usage 64, unavailable language 69, empty recording 65
set +e; mock "$bin" transcribe >/dev/null 2>"$MACLANG_HOME/err"; rc=$?; set -e
expect_eq "I-CLI-18 no FILE exit" "$rc" "64"
grep -q '^field: FILE$' "$MACLANG_HOME/err" || fail "I-CLI-18 no FILE field: $(cat "$MACLANG_HOME/err")"
expect_fix "$MACLANG_HOME/err" 'maclang transcribe'
set +e; mock "$bin" transcribe "$MACLANG_HOME/nope.wav" --language ko >/dev/null 2>"$MACLANG_HOME/err"; rc=$?; set -e
expect_eq "I-CLI-18 missing file exit" "$rc" "64"
grep -q '^field: FILE$' "$MACLANG_HOME/err" || fail "I-CLI-18 missing file field: $(cat "$MACLANG_HOME/err")"
grep -q "^received: $MACLANG_HOME/nope.wav\$" "$MACLANG_HOME/err" || fail "I-CLI-18 missing file received: $(cat "$MACLANG_HOME/err")"
set +e; mock "$bin" transcribe "$MACLANG_HOME" --language ko >/dev/null 2>"$MACLANG_HOME/err"; rc=$?; set -e
expect_eq "I-CLI-18 directory exit" "$rc" "64"
set +e; mock "$bin" transcribe "$MACLANG_HOME/t.wav" "$MACLANG_HOME/t.wav" --language ko >/dev/null 2>&1; rc=$?; set -e
expect_eq "I-CLI-18 two files exit" "$rc" "64"
set +e; mock "$bin" transcribe "$MACLANG_HOME/t.wav" --language ja >/dev/null 2>"$MACLANG_HOME/err"; rc=$?; set -e
expect_eq "I-CLI-18 not_installed exit" "$rc" "69"
grep -q '(not_installed)' "$MACLANG_HOME/err" || fail "I-CLI-18 not_installed stderr: $(cat "$MACLANG_HOME/err")"
expect_fix "$MACLANG_HOME/err" 'transcribe --list-languages'
grep -q '^received: ja$' "$MACLANG_HOME/err" || fail "I-CLI-18 received echo"
set +e; mock "$bin" transcribe "$MACLANG_HOME/t.wav" --language xx >/dev/null 2>"$MACLANG_HOME/err"; rc=$?; set -e
expect_eq "I-CLI-18 unsupported exit" "$rc" "69"
set +e; mock "$bin" transcribe "$MACLANG_HOME/t.wav" --language korean >/dev/null 2>"$MACLANG_HOME/err"; rc=$?; set -e
expect_eq "I-CLI-18 malformed language exit" "$rc" "64"
grep -q '(invalid_request)' "$MACLANG_HOME/err" || fail "I-CLI-18 malformed language code: $(cat "$MACLANG_HOME/err")"
grep -q '^field: language$' "$MACLANG_HOME/err" || fail "I-CLI-18 malformed language field: $(cat "$MACLANG_HOME/err")"
grep -q '^received: korean$' "$MACLANG_HOME/err" || fail "I-CLI-18 malformed language received: $(cat "$MACLANG_HOME/err")"
expect_fix "$MACLANG_HOME/err" 'maclang transcribe --list-languages'
set +e; mock "$bin" transcribe "$MACLANG_HOME/t.wav" --language ko --format yaml >/dev/null 2>&1; rc=$?; set -e
expect_eq "I-CLI-18 bad format exit" "$rc" "64"
set +e; mock "$bin" transcribe "$MACLANG_HOME/corrupt.bin" --language ko >/dev/null 2>"$MACLANG_HOME/err"; rc=$?; set -e
expect_eq "I-CLI-18 corrupt exit" "$rc" "64"
grep -q '^field: file$' "$MACLANG_HOME/err" || fail "I-CLI-18 corrupt field: $(cat "$MACLANG_HOME/err")"
expect_fix "$MACLANG_HOME/err" 'WAV, AIFF, CAF, M4A/AAC, MP3 or FLAC'
set +e; mock "$bin" transcribe "$MACLANG_HOME/empty.wav" --language ko >/dev/null 2>"$MACLANG_HOME/err"; rc=$?; set -e
expect_eq "I-CLI-18 empty wav exit" "$rc" "65"
grep -q '(no_audio)' "$MACLANG_HOME/err" || fail "I-CLI-18 empty wav stderr: $(cat "$MACLANG_HOME/err")"
set +e; printf '' | mock "$bin" transcribe - --language ko >/dev/null 2>&1; rc=$?; set -e
expect_eq "I-CLI-18 empty stdin exit" "$rc" "64"
"$bin" transcribe --help | grep -q -- '--list-languages' || fail "I-CLI-18 transcribe --help"
# I-CLI-18: --timeout defaults to 600 for transcription; a timeout names --timeout, not --engine-timeout
"$bin" transcribe --help | grep -q -- '--timeout defaults to 600' || fail "I-CLI-18 transcribe --help default timeout"
set +e; MACLANG_MOCK_DELAY_MS=3000 mock "$bin" transcribe "$MACLANG_HOME/t.wav" --language ko --route local --timeout 1 >/dev/null 2>"$MACLANG_HOME/err"; rc=$?; set -e
expect_eq "I-CLI-18 timeout exit" "$rc" "75"
grep -q '(timeout)' "$MACLANG_HOME/err" || fail "I-CLI-18 timeout stderr: $(cat "$MACLANG_HOME/err")"
expect_fix "$MACLANG_HOME/err" 'raise `--timeout`'
grep -q 'engine-timeout' "$MACLANG_HOME/err" && fail "I-CLI-18 timeout fix names --engine-timeout: $(cat "$MACLANG_HOME/err")"
"$bin" --help | grep -q '^  transcribe ' || fail "I-CLI-18 usage lists transcribe"
set +e; unknown=$("$bin" bogus 2>&1 >/dev/null); set -e
[[ "$unknown" == *"speak, voices, transcribe"* ]] || fail "I-CLI-18 unknown command lists transcribe: $unknown"

# I-CLI-19: --list-languages runs in-process and needs no FILE
expect_eq "I-CLI-19 json" "$(mock "$bin" transcribe --list-languages --format json)" '{"installed":["en-US","ko-KR"],"supported":["en-US","ja-JP","ko-KR"]}'
mock "$bin" transcribe --list-languages | grep -q '^installed:$' || fail "I-CLI-19 yaml: $(mock "$bin" transcribe --list-languages)"
mock "$bin" transcribe --list-languages | grep -q -- '- ko-KR' || fail "I-CLI-19 yaml entries"
set +e; mock "$bin" transcribe --list-languages --format text >/dev/null 2>&1; rc=$?; set -e
expect_eq "I-CLI-19 text format exit" "$rc" "64"

# --- server route (mock server on 19091, config.json points the CLI at it) ---
lsof -nP -iTCP:$port -sTCP:LISTEN >/dev/null 2>&1 && fail "port $port is busy"
printf '{"host":"127.0.0.1","port":%d}' "$port" >"$MACLANG_HOME/config.json"

# I-CLI-6: no server + autostart disabled -> 75
set +e; mock "$bin" translate "x" --from en --to ko --route server >/dev/null 2>"$MACLANG_HOME/err"; rc=$?; set -e
expect_eq "I-CLI-6 exit" "$rc" "75"
grep -q session_unavailable "$MACLANG_HOME/err" || fail "I-CLI-6 stderr"
expect_fix "$MACLANG_HOME/err" 'MACLANG_AUTOSTART.*maclang service start' 

start_server() {
  for _ in $(seq 1 40); do
    MACLANG_ENGINE=mock "$bin" serve --port $port 2>"$MACLANG_HOME/server.log" &
    server_pid=$!
    for _ in $(seq 1 30); do
      curl -s -m1 "http://127.0.0.1:$port/health" >/dev/null 2>&1 && return 0
      kill -0 "$server_pid" 2>/dev/null || break
      sleep 0.1
    done
    kill "$server_pid" 2>/dev/null || true; wait "$server_pid" 2>/dev/null || true; server_pid=""
    sleep 1   # a previous run's TIME_WAIT can briefly block the bind
  done
  fail "server did not start"
}
stop_server() { kill "$server_pid" 2>/dev/null || true; wait "$server_pid" 2>/dev/null || true; server_pid=""; }

start_server

# I-CLI-5: --route server output == local mock output (all formats, batch-free paths)
for fmt in text json yaml; do
  local_out=$(mock "$bin" translate "Bonjour tout le monde" --to ko --format $fmt --route local)
  server_out=$(mock "$bin" translate "Bonjour tout le monde" --to ko --format $fmt --route server)
  expect_eq "I-CLI-5 translate $fmt" "$server_out" "$local_out"
  local_out=$(mock "$bin" translate "hello" --from en --to ko --format $fmt --route local)
  server_out=$(mock "$bin" translate "hello" --from en --to ko --format $fmt --route server)
  expect_eq "I-CLI-5 translate explicit $fmt" "$server_out" "$local_out"
done
for fmt in json yaml; do
  expect_eq "I-CLI-5 languages $fmt" "$(mock "$bin" languages --format $fmt --route server)" "$(mock "$bin" languages --format $fmt --route local)"
  expect_eq "I-CLI-5 languages --from $fmt" "$(mock "$bin" languages --from ko --format $fmt --route server)" "$(mock "$bin" languages --from ko --format $fmt --route local)"
done

# I-CLI-16: --route server returns the same bytes as the local route (wav and pcm), and voices need no server
mock "$bin" speak "안녕하세요" --out "$MACLANG_HOME/local.wav" --route local
mock "$bin" speak "안녕하세요" --out "$MACLANG_HOME/server.wav" --route server
cmp -s "$MACLANG_HOME/local.wav" "$MACLANG_HOME/server.wav" || fail "I-CLI-16 wav differs between routes"
mock "$bin" speak "hello" --voice Mockb --speed 1.5 --format pcm --out - --route local >"$MACLANG_HOME/local.pcm"
mock "$bin" speak "hello" --voice Mockb --speed 1.5 --format pcm --out - --route server >"$MACLANG_HOME/server.pcm"
cmp -s "$MACLANG_HOME/local.pcm" "$MACLANG_HOME/server.pcm" || fail "I-CLI-16 pcm differs between routes"
set +e; mock "$bin" speak "안녕하세요" --out - --voice nope --route server >/dev/null 2>"$MACLANG_HOME/err"; rc=$?; set -e
expect_eq "I-CLI-16 server error exit" "$rc" "69"
grep -q '^field: voice$' "$MACLANG_HOME/err" || fail "I-CLI-16 server field: $(cat "$MACLANG_HOME/err")"
set +e; mock "$bin" speak "[[silent]]" --out - --voice Mocka --route server >/dev/null 2>"$MACLANG_HOME/err"; rc=$?; set -e
expect_eq "I-CLI-16 server no_audio exit" "$rc" "65"

# I-CLI-20: --route server gives the same output and the same errors as the local route
for fmt in text json; do
  expect_eq "I-CLI-20 $fmt" "$(mock "$bin" transcribe "$MACLANG_HOME/t.wav" --language ko --format $fmt --route server)" \
    "$(mock "$bin" transcribe "$MACLANG_HOME/t.wav" --language ko --format $fmt --route local)"
done
expect_eq "I-CLI-20 stdin" "$(mock "$bin" transcribe - --language en --route server <"$MACLANG_HOME/t.wav")" "[mock en-US] 16000 frames"
set +e; mock "$bin" transcribe "$MACLANG_HOME/t.wav" --language ja --route server >/dev/null 2>"$MACLANG_HOME/err"; rc=$?; set -e
expect_eq "I-CLI-20 server not_installed exit" "$rc" "69"
grep -q '^field: language$' "$MACLANG_HOME/err" || fail "I-CLI-20 server field: $(cat "$MACLANG_HOME/err")"
set +e; mock "$bin" transcribe "$MACLANG_HOME/empty.wav" --language ko --route server >/dev/null 2>&1; rc=$?; set -e
expect_eq "I-CLI-20 server no_audio exit" "$rc" "65"
set +e; mock "$bin" transcribe "$MACLANG_HOME/corrupt.bin" --language ko --route server >/dev/null 2>"$MACLANG_HOME/err"; rc=$?; set -e
expect_eq "I-CLI-20 server corrupt exit" "$rc" "64"
set +e; mock "$bin" transcribe "$MACLANG_HOME/nope.wav" --language ko --route server >/dev/null 2>&1; rc=$?; set -e
expect_eq "I-CLI-20 missing file never reaches the server" "$rc" "64"

# I-CLI-21: generate prints the completion; PROMPT or stdin; json is the OpenAI completion body
expect_eq "I-CLI-21 text" "$(mock "$bin" generate "hi" --instructions "be brief")" "[mock] (be brief) hi"
expect_eq "I-CLI-21 no instructions" "$(mock "$bin" generate "hi")" "[mock] hi"
expect_eq "I-CLI-21 stdin" "$(printf 'from stdin\n' | mock "$bin" generate --instructions "s")" "[mock] (s) from stdin"
expect_eq "I-CLI-21 text ends with one newline" "$(mock "$bin" generate "hi" | od -An -c | tr -d ' ')" '[mock]hi\n'
j=$(mock "$bin" generate "hi" --instructions "be brief" --format json --temperature 0.5 --max-tokens 20)
expect_eq "I-CLI-21 json keys" "$(python3 -I -c 'import json,sys; d=json.load(sys.stdin); print(list(d), d["choices"][0]["message"]["content"], d["choices"][0]["finish_reason"], d["model"])' <<<"$j")" "['id', 'object', 'created', 'model', 'choices', 'usage'] [mock] (be brief) hi stop apple-on-device"
expect_eq "I-CLI-21 json id" "$(python3 -I -c 'import json,re,sys; print(re.fullmatch(r"chatcmpl-[0-9a-f]{32}", json.load(sys.stdin)["id"]) is not None)' <<<"$j")" True

# I-CLI-22: option errors and framework failures map to exit codes with a fix
for bad in "--temperature 3" "--temperature -1" "--temperature abc" "--max-tokens 0" "--max-tokens 8193" "--max-tokens 1.5" "--format yaml" "--route nowhere" "--timeout 0"; do
  set +e; mock "$bin" generate "hi" $bad >/dev/null 2>"$MACLANG_HOME/err"; rc=$?; set -e
  expect_eq "I-CLI-22 [$bad] exit" "$rc" "64"
  grep -q '^fix: ' "$MACLANG_HOME/err" || fail "I-CLI-22 [$bad] fix missing: $(cat "$MACLANG_HOME/err")"
done
set +e; mock "$bin" generate "hi" --temperature 3 >/dev/null 2>"$MACLANG_HOME/err"; set -e
grep -q '^field: --temperature$' "$MACLANG_HOME/err" || fail "I-CLI-22 temperature field: $(cat "$MACLANG_HOME/err")"
grep -q '^received: 3$' "$MACLANG_HOME/err" || fail "I-CLI-22 temperature received"
set +e; mock "$bin" generate "hi" --max-tokens 0 >/dev/null 2>"$MACLANG_HOME/err"; set -e
grep -q '^field: --max-tokens$' "$MACLANG_HOME/err" || fail "I-CLI-22 max-tokens field: $(cat "$MACLANG_HOME/err")"
for input in "" "   " $'\n'; do
  set +e; printf '%s' "$input" | mock "$bin" generate >/dev/null 2>"$MACLANG_HOME/err"; rc=$?; set -e
  expect_eq "I-CLI-22 empty stdin [$input]" "$rc" "64"
done
expect_fix "$MACLANG_HOME/err" 'maclang generate'
set +e; mock "$bin" generate "[[unavailable]]" >/dev/null 2>"$MACLANG_HOME/err"; rc=$?; set -e
expect_eq "I-CLI-22 unavailable exit" "$rc" "75"
grep -q 'model_unavailable' "$MACLANG_HOME/err" || fail "I-CLI-22 unavailable stderr: $(cat "$MACLANG_HOME/err")"
grep -q '1013' "$MACLANG_HOME/err" || fail "I-CLI-22 unavailable keeps the origin code"
expect_fix "$MACLANG_HOME/err" 'maclang doctor'
set +e; mock "$bin" generate "x [[blocked]]" >/dev/null 2>"$MACLANG_HOME/err"; rc=$?; set -e
expect_eq "I-CLI-22 blocked exit" "$rc" "65"
grep -q 'content_blocked' "$MACLANG_HOME/err" || fail "I-CLI-22 blocked stderr"

# I-CLI-23: --route server gives the same output and the same errors as the local route
expect_eq "I-CLI-23 text" "$(mock "$bin" generate "hi" --instructions "be brief" --route server)" "$(mock "$bin" generate "hi" --instructions "be brief" --route local)"
expect_eq "I-CLI-23 stdin" "$(printf 'a\nb\n' | mock "$bin" generate --route server)" "$(printf 'a\nb\n' | mock "$bin" generate --route local)"
expect_eq "I-CLI-23 json shape" "$(mock "$bin" generate "hi" --format json --route server | python3 -I -c 'import json,sys; d=json.load(sys.stdin); print(list(d), d["choices"][0]["message"]["content"])')" "['id', 'object', 'created', 'model', 'choices', 'usage'] [mock] hi"
set +e; mock "$bin" generate "[[unavailable]]" --route server >/dev/null 2>"$MACLANG_HOME/err"; rc=$?; set -e
expect_eq "I-CLI-23 server unavailable exit" "$rc" "75"
grep -q 'model_unavailable' "$MACLANG_HOME/err" && grep -q '1013' "$MACLANG_HOME/err" || fail "I-CLI-23 server unavailable stderr: $(cat "$MACLANG_HOME/err")"
set +e; mock "$bin" generate "x [[blocked]]" --route server >/dev/null 2>&1; rc=$?; set -e
expect_eq "I-CLI-23 server blocked exit" "$rc" "65"

# I-CLI-24: generate --stream prints the pieces as they come (local and server routes give the same text),
# refuses --format json, and a failure after the first piece keeps that piece on stdout and exits with the code
expect_eq "I-CLI-24 local" "$(mock "$bin" generate "hi there" --instructions "be brief" --stream --route local)" "[mock] (be brief) hi there"
expect_eq "I-CLI-24 server" "$(mock "$bin" generate "hi there" --instructions "be brief" --stream --route server)" "[mock] (be brief) hi there"
expect_eq "I-CLI-24 one newline" "$(mock "$bin" generate "hi" --stream --route server | od -An -c | tr -d ' ')" '[mock]hi\n'
timeline=$(MACLANG_MOCK_DELAY_MS=1000 MACLANG_ENGINE=mock "$bin" generate "a b c d e" --stream --route local | perl -MTime::HiRes=time -e '$t=time; $|=1; my $first; while (sysread(STDIN, my $b, 4096)) { $first //= time } printf "%d\n", (time-$first)*1000')
(( timeline >= 400 )) || fail "I-CLI-24 the first piece came only ${timeline}ms before the end"
set +e; mock "$bin" generate "hi" --stream --format json >/dev/null 2>"$MACLANG_HOME/err"; rc=$?; set -e
expect_eq "I-CLI-24 json exit" "$rc" 64
grep -q '^field: --stream$' "$MACLANG_HOME/err" || fail "I-CLI-24 json field: $(cat "$MACLANG_HOME/err")"
expect_fix "$MACLANG_HOME/err" 'drop --stream'
for r in local server; do
  set +e; out=$(mock "$bin" generate "x [[midfail]]" --stream --route $r 2>"$MACLANG_HOME/err"); rc=$?; set -e
  expect_eq "I-CLI-24 midfail $r exit" "$rc" 65
  expect_eq "I-CLI-24 midfail $r stdout" "$out" "[mock] "
  grep -q 'content_blocked' "$MACLANG_HOME/err" || fail "I-CLI-24 midfail $r stderr: $(cat "$MACLANG_HOME/err")"
  set +e; mock "$bin" generate "x [[blocked]]" --stream --route $r >/dev/null 2>&1; rc=$?; set -e
  expect_eq "I-CLI-24 blocked $r exit" "$rc" 65
done

# I-CLI-25: generate --schema FILE constrains the answer to the JSON Schema (local and server routes print
# the same JSON); unreadable files and unsupported keywords fail with a field and a fix
printf '%s' '{"type":"object","properties":{"city":{"type":"string"},"population_millions":{"type":"number"}},"required":["city","population_millions"]}' >"$MACLANG_HOME/city.schema.json"
printf '%s' '{"type":"object","properties":{"age":{"type":"integer","minimum":0}}}' >"$MACLANG_HOME/bad.schema.json"
printf 'not json' >"$MACLANG_HOME/notjson.schema.json"
expect_eq "I-CLI-25 local" "$(mock "$bin" generate "capital?" --schema "$MACLANG_HOME/city.schema.json" --route local)" '{"city":"mock","population_millions":0}'
expect_eq "I-CLI-25 server" "$(mock "$bin" generate "capital?" --schema "$MACLANG_HOME/city.schema.json" --route server)" '{"city":"mock","population_millions":0}'
expect_eq "I-CLI-25 stream" "$(mock "$bin" generate "capital?" --schema "$MACLANG_HOME/city.schema.json" --stream --route server)" '{"city":"mock","population_millions":0}'
expect_eq "I-CLI-25 json content" "$(mock "$bin" generate "capital?" --schema "$MACLANG_HOME/city.schema.json" --format json | python3 -I -c 'import json,sys; print(json.loads(json.load(sys.stdin)["choices"][0]["message"]["content"])["city"])')" mock
for r in local server; do
  set +e; mock "$bin" generate "q" --schema "$MACLANG_HOME/bad.schema.json" --route $r >/dev/null 2>"$MACLANG_HOME/err"; rc=$?; set -e
  expect_eq "I-CLI-25 unsupported $r exit" "$rc" 64
  grep -q '^field: response_format.json_schema.schema.properties.age$' "$MACLANG_HOME/err" || fail "I-CLI-25 unsupported $r field: $(cat "$MACLANG_HOME/err")"
  grep -q '^received: minimum$' "$MACLANG_HOME/err" || fail "I-CLI-25 unsupported $r received"
done
set +e; mock "$bin" generate "q" --schema "$MACLANG_HOME/missing.json" >/dev/null 2>"$MACLANG_HOME/err"; rc=$?; set -e
expect_eq "I-CLI-25 missing exit" "$rc" 64
grep -q '^field: --schema$' "$MACLANG_HOME/err" || fail "I-CLI-25 missing field: $(cat "$MACLANG_HOME/err")"
grep -q "^received: $MACLANG_HOME/missing.json$" "$MACLANG_HOME/err" || fail "I-CLI-25 missing received"
set +e; mock "$bin" generate "q" --schema "$MACLANG_HOME/notjson.schema.json" >/dev/null 2>"$MACLANG_HOME/err"; rc=$?; set -e
expect_eq "I-CLI-25 not json exit" "$rc" 64
grep -q '^field: --schema$' "$MACLANG_HOME/err" || fail "I-CLI-25 not json field: $(cat "$MACLANG_HOME/err")"

# I-CLI-26: transcribe --format verbose_json|srt|vtt prints the HTTP body's bytes; the server route decodes the
# server's verbose_json and prints the same bytes as the local route
expect_eq "I-CLI-26 verbose" "$(mock "$bin" transcribe "$MACLANG_HOME/t.wav" --language ko --format verbose_json)" '{"task":"transcribe","language":"korean","duration":1,"text":"[mock ko-KR] 16000 frames","segments":[{"id":0,"start":0,"end":0.5,"text":"[mock ko-KR]"},{"id":1,"start":0.5,"end":1,"text":"16000 frames"}]}'
mock "$bin" transcribe "$MACLANG_HOME/t.wav" --language ko --format srt >"$MACLANG_HOME/t.srt"
printf '1\n00:00:00,000 --> 00:00:00,500\n[mock ko-KR]\n\n2\n00:00:00,500 --> 00:00:01,000\n16000 frames\n\n' >"$MACLANG_HOME/want.srt"
cmp -s "$MACLANG_HOME/t.srt" "$MACLANG_HOME/want.srt" || fail "I-CLI-26 srt: $(od -c "$MACLANG_HOME/t.srt" | head -5)"
for fmt in verbose_json srt vtt json text; do
  mock "$bin" transcribe "$MACLANG_HOME/t.wav" --language ko --format $fmt --route local >"$MACLANG_HOME/local.out"
  mock "$bin" transcribe "$MACLANG_HOME/t.wav" --language ko --format $fmt --route server >"$MACLANG_HOME/server.out"
  cmp -s "$MACLANG_HOME/local.out" "$MACLANG_HOME/server.out" || fail "I-CLI-26 $fmt local and server differ: $(cat "$MACLANG_HOME/local.out") / $(cat "$MACLANG_HOME/server.out")"
done
expect_eq "I-CLI-26 vtt stdin" "$(mock "$bin" transcribe - --language ko --format vtt <"$MACLANG_HOME/t.wav" | head -n 1)" WEBVTT

# I-CLI-7: server error codes map to exit codes
set +e; mock "$bin" translate "x" --from en --to xx --route server >/dev/null 2>"$MACLANG_HOME/err"; rc=$?; set -e
expect_eq "I-CLI-7 exit" "$rc" "69"
grep -q 'unsupported_language' "$MACLANG_HOME/err" || fail "I-CLI-7 stderr"
expect_fix "$MACLANG_HOME/err" 'maclang languages --from'   # the server's fix is printed
grep -q '^field: target$' "$MACLANG_HOME/err" || fail "I-CLI-7 server field: $(cat "$MACLANG_HOME/err")"
grep -q '^received: xx$' "$MACLANG_HOME/err" || fail "I-CLI-7 server received"
set +e; mock "$bin" languages --from fr --route server >/dev/null 2>&1; rc=$?; set -e
expect_eq "I-CLI-7 languages unknown --from" "$rc" "69"

# oversized-body: an oversized body is answered with payload_too_large (64), not a dropped connection
python3 -I -c 'import sys; sys.stdout.write("a" * (3 * 1024 * 1024))' | mock "$bin" translate --from en --to ko --route server >/dev/null 2>"$MACLANG_HOME/err" && rc=0 || rc=$?
expect_eq "oversized-body exit" "$rc" "64"
grep -q payload_too_large "$MACLANG_HOME/err" || fail "oversized-body stderr: $(cat "$MACLANG_HOME/err")"

# undetected-source: undetectable text with --from auto translates as English with confidence 0 (local and server)
for route in local server; do
  expect_eq "undetected-source $route" "$(mock "$bin" translate "12345" --to ko --format json --route $route)" \
    '{"translatedText":"[mock en→ko] 12345","detectedLanguage":{"confidence":0,"language":"en"}}'
done

# version mismatch warning is not triggered for a matching server
mock "$bin" translate "x" --from en --to ko --route server 2>&1 >/dev/null | grep -q 'differs' && fail "unexpected version warning"
stop_server

# I-CLI-8: a slow server is bounded by --timeout
export MACLANG_MOCK_DELAY_MS=3000
start_server
unset MACLANG_MOCK_DELAY_MS
start=$(now_ms)
set +e; mock "$bin" translate "x" --from en --to ko --route server --timeout 1 >/dev/null 2>"$MACLANG_HOME/err"; rc=$?; set -e
elapsed=$(( $(now_ms) - start ))
expect_eq "I-CLI-8 exit" "$rc" "75"
(( elapsed < 2000 )) || fail "I-CLI-8 took ${elapsed}ms"
stop_server

# Another program on the port is "foreign": fail fast instead of trying to start a server.
holder_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
python3 -I "$holder_dir/port-holder.py" $port "$MACLANG_HOME/holder.err" &
foreign_pid=$!
trap 'kill "$foreign_pid" 2>/dev/null || true; cleanup' EXIT
for _ in $(seq 1 350); do lsof -nP -iTCP:$port -sTCP:LISTEN >/dev/null 2>&1 && break; sleep 0.1; done   # the helper retries the bind for up to 30 s
lsof -nP -iTCP:$port -sTCP:LISTEN >/dev/null 2>&1 || { cat "$MACLANG_HOME/holder.err" 2>/dev/null >&2; fail "could not occupy the port"; }
start=$(now_ms)
set +e; MACLANG_AUTOSTART=1 mock "$bin" translate "x" --from en --to ko --route server >/dev/null 2>"$MACLANG_HOME/err"; rc=$?; set -e
elapsed=$(( $(now_ms) - start ))
expect_eq "foreign exit" "$rc" "75"
(( elapsed < 2000 )) || fail "foreign took ${elapsed}ms"
grep -q "port 127.0.0.1:$port is in use by another program (not maclang)" "$MACLANG_HOME/err" || fail "foreign message: $(cat "$MACLANG_HOME/err")"
expect_fix "$MACLANG_HOME/err" 'maclang service install --port <free port>' 
doctor_state=$(mock "$bin" doctor --format json | python3 -I -c 'import json,sys; print(json.load(sys.stdin)["server"]["state"])')
expect_eq "doctor server state" "$doctor_state" foreign
kill "$foreign_pid" 2>/dev/null || true; wait "$foreign_pid" 2>/dev/null || true

# uninstall-corrupt-config: `service uninstall` works with a corrupt config.json (nothing loaded, isolated label and dirs)
uhome=$(mktemp -d); uagents="$uhome/agents"; mkdir -p "$uagents"
printf '{' >"$uhome/config.json"
printf 'dummy' >"$uagents/kim.junmo.maclang.contract-test.plist"
set +e
MACLANG_HOME="$uhome" MACLANG_LABEL=kim.junmo.maclang.contract-test MACLANG_LAUNCH_AGENTS_DIR="$uagents" "$bin" service uninstall >/dev/null 2>"$MACLANG_HOME/err"; rc=$?
set -e
expect_eq "uninstall-corrupt-config exit" "$rc" "0"
[[ ! -e "$uagents/kim.junmo.maclang.contract-test.plist" ]] || fail "uninstall-corrupt-config plist still in the agents dir"
rm -rf "$uhome"

echo "ok: cli contract"
