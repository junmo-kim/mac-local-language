#!/usr/bin/env bash
# HTTP server contract test. Usage: serve-contract.sh <maclang-binary>
# Uses the mock engine on 127.0.0.1:19091. Every process started here is killed on exit.
set -euo pipefail

bin=${1:?usage: serve-contract.sh <binary>}
port=19091
base="http://127.0.0.1:$port"
work=$(mktemp -d)
export MACLANG_HOME="$work/home"
pids=()

cleanup() {
  for p in "${pids[@]:-}"; do
    [[ -n "$p" ]] && kill "$p" 2>/dev/null || true
  done
  for p in "${pids[@]:-}"; do
    [[ -n "$p" ]] && wait "$p" 2>/dev/null || true
  done
  rm -rf "$work"
}
trap cleanup EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }
now_ms() { perl -MTime::HiRes=time -e 'printf "%d\n", time()*1000'; }
expect_eq() { [[ "$2" == "$3" ]] || fail "$1: expected [$3], got [$2]"; }
listening() { lsof -nP -iTCP:$port -sTCP:LISTEN >/dev/null 2>&1; }
json_get() { python3 -I -c 'import json,sys; d=json.load(sys.stdin); print(eval(sys.argv[1]))' "$1"; }

# curl wrapper: prints "<status>\n<body>"
req() { curl -s --max-time 10 -w '\n%{http_code}' "$@"; }
body_of() { sed '$d' <<<"$1"; }
status_of() { tail -n 1 <<<"$1"; }

listening && fail "port $port is already in use"

wait_health() {
  for _ in $(seq 1 30); do
    curl -s --max-time 1 "$base/health" >/dev/null 2>&1 && return 0
    sleep 0.1
  done
  return 1
}

# Start a mock server on $port; sets $started_pid. A previous run's connections can leave the
# port in TIME_WAIT for up to ~30s (Network.framework binds without SO_REUSEADDR here), so a
# failed bind with nobody listening is retried.
started_pid=""
start_server() {
  local log=$1
  for _ in $(seq 1 40); do
    MACLANG_ENGINE=mock "$bin" serve --port $port ${server_args:-} 2>"$log" &
    started_pid=$!
    pids+=("$started_pid")
    if wait_health; then return 0; fi
    kill "$started_pid" 2>/dev/null || true
    wait "$started_pid" 2>/dev/null || true
    sleep 1
  done
  cat "$log" >&2
  fail "server did not become healthy"
}

start_server "$work/server.log"
server_pid=$started_pid

# I-SRV-1: health fields
h=$(curl -s "$base/health")
expect_eq "I-SRV-1 status" "$(json_get 'd["status"]' <<<"$h")" ok
expect_eq "I-SRV-1 version" "$(json_get 'd["version"]' <<<"$h")" 0.1.0
expect_eq "I-SRV-1 pid" "$(json_get 'd["pid"]' <<<"$h")" "$server_pid"
expect_eq "I-SRV-1 engine" "$(json_get 'd["engine"]' <<<"$h")" mock
expect_eq "I-SRV-1 label" "$(json_get 'd["label"]' <<<"$h")" kim.junmo.maclang
expect_eq "I-SRV-1 keys" "$(json_get 'sorted(d)' <<<"$h")" "['engine', 'executable', 'label', 'pid', 'session', 'status', 'version']"
expect_eq "I-SRV-1 session" "$(json_get 'd["session"]' <<<"$h")" "$(/bin/launchctl managername 2>/dev/null || echo unknown)"
case "$(json_get 'd["executable"]' <<<"$h")" in /*maclang) ;; *) fail "I-SRV-1 executable: $h" ;; esac
grep -q 'listening on 127.0.0.1:19091' "$work/server.log" || fail "I-SRV-1 listening log"

# I-SRV-2: JSON translate (explicit source: no detectedLanguage; auto: detectedLanguage)
r=$(req -H 'Content-Type: application/json' -d '{"q":"hello","source":"en","target":"ko"}' "$base/translate")
expect_eq "I-SRV-2 status" "$(status_of "$r")" 200
expect_eq "I-SRV-2 body" "$(body_of "$r")" '{"translatedText":"[mock en→ko] hello"}'
r=$(req -H 'Content-Type: application/json' -d '{"q":"Bonjour tout le monde","source":"auto","target":"ko","alternatives":1}' "$base/translate")
b=$(body_of "$r")
expect_eq "I-SRV-2 auto text" "$(json_get 'd["translatedText"]' <<<"$b")" "[mock fr→ko] Bonjour tout le monde"
expect_eq "I-SRV-2 auto lang" "$(json_get 'd["detectedLanguage"]["language"]' <<<"$b")" fr
expect_eq "I-SRV-2 alternatives" "$(json_get 'd["alternatives"]' <<<"$b")" "[]"
# CLI --format json is byte-identical to the HTTP body
cli=$(MACLANG_ENGINE=mock "$bin" translate "hello" --from en --to ko --format json)
expect_eq "I-SRV-2 cli==http" "$cli" '{"translatedText":"[mock en→ko] hello"}'
r=$(req -H 'Content-Type: application/json' -d '{"q":"hello","source":"en","target":"ko"}' "$base/translate")
expect_eq "I-SRV-2 cli==http bytes" "$(body_of "$r")" "$cli"

# I-SRV-3: form body
r=$(req -d 'q=hello+world&source=en&target=ko' "$base/translate")
expect_eq "I-SRV-3 status" "$(status_of "$r")" 200
expect_eq "I-SRV-3 body" "$(body_of "$r")" '{"translatedText":"[mock en→ko] hello world"}'

# I-SRV-4: batch of 3
r=$(req -H 'Content-Type: application/json' -d '{"q":["a","b","c"],"source":"en","target":"ko"}' "$base/translate")
expect_eq "I-SRV-4 body" "$(body_of "$r")" '{"translatedText":["[mock en→ko] a","[mock en→ko] b","[mock en→ko] c"]}'

# I-SRV-5: detect
r=$(req -H 'Content-Type: application/json' -d '{"q":"Bonjour tout le monde"}' "$base/detect")
expect_eq "I-SRV-5 status" "$(status_of "$r")" 200
b=$(body_of "$r")
expect_eq "I-SRV-5 top" "$(json_get 'd[0]["language"]' <<<"$b")" fr
expect_eq "I-SRV-5 max 3" "$(json_get 'len(d) <= 3' <<<"$b")" True

# I-SRV-6: languages
r=$(req "$base/languages")
expect_eq "I-SRV-6 status" "$(status_of "$r")" 200
expect_eq "I-SRV-6 body" "$(body_of "$r")" '[{"code":"en","name":"English","targets":["ja","ko"]},{"code":"ko","name":"Korean","targets":["en"]}]'
r=$(req "$base/languages?strategy=low-latency")
expect_eq "I-SRV-6 strategy" "$(status_of "$r")" 200
r=$(req "$base/languages?strategy=bogus")
expect_eq "I-SRV-6 bad strategy" "$(status_of "$r")" 400

# I-SRV-7: errors
r=$(req -H 'Content-Type: application/json' -d '{"source":"en","target":"ko"}' "$base/translate")
expect_eq "I-SRV-7 q missing status" "$(status_of "$r")" 400
expect_eq "I-SRV-7 q missing code" "$(json_get 'd["code"]' <<<"$(body_of "$r")")" invalid_request
expect_eq "I-SRV-7 q missing key order" "$(json_get 'list(d)' <<<"$(body_of "$r")")" "['error', 'code', 'fix', 'field']"
json_get '"source" in d["fix"] and d["field"] == "q"' <<<"$(body_of "$r")" | grep -q True || fail "I-SRV-7 q missing fix/field: $(body_of "$r")"
json_get '"error" in d' <<<"$(body_of "$r")" | grep -q True || fail "I-SRV-7 error field"
r=$(req -d 'q=hello&source=en&target=xx' "$base/translate")
expect_eq "I-SRV-7 xx status" "$(status_of "$r")" 400
expect_eq "I-SRV-7 xx code" "$(json_get 'd["code"]' <<<"$(body_of "$r")")" unsupported_language
expect_eq "I-SRV-7 xx echo" "$(json_get '[d["field"], d["received"], "languages" in d["fix"]]' <<<"$(body_of "$r")")" "['target', 'xx', True]"
r=$(req -H 'Content-Type: application/json' -d '{"q":"x","source":"en","target":"ko","format":"html"}' "$base/translate")
expect_eq "I-SRV-7 html" "$(status_of "$r")" 400
r=$(req -H 'Content-Type: application/json' -d 'not json' "$base/translate")
expect_eq "I-SRV-7 bad json" "$(status_of "$r")" 400
r=$(req "$base/nope")
expect_eq "I-SRV-7 404 status" "$(status_of "$r")" 404
expect_eq "I-SRV-7 404 code" "$(json_get 'd["code"]' <<<"$(body_of "$r")")" not_found
expect_eq "I-SRV-7 404 fix" "$(json_get '[d["fix"], d["field"], d["received"]]' <<<"$(body_of "$r")")" "['use GET /health, POST /translate, POST /detect, GET /languages, POST /v1/audio/speech or GET /voices', 'path', '/nope']"
r=$(req "$base/translate")
expect_eq "I-SRV-7 405 status" "$(status_of "$r")" 405
expect_eq "I-SRV-7 405 code" "$(json_get 'd["code"]' <<<"$(body_of "$r")")" method_not_allowed
expect_eq "I-SRV-7 405 fix" "$(json_get '[d["fix"], d["received"]]' <<<"$(body_of "$r")")" "['use POST /translate', 'GET']"
r=$(req -X POST "$base/health")
expect_eq "I-SRV-7 405 health" "$(status_of "$r")" 405
big="$work/big.json"
python3 -I -c 'import sys; sys.stdout.write("{\"q\":\"" + "a"*(1100*1024) + "\",\"source\":\"en\",\"target\":\"ko\"}")' >"$big"
r=$(req -H 'Content-Type: application/json' --data-binary "@$big" "$base/translate")
expect_eq "I-SRV-7 413 status" "$(status_of "$r")" 413
expect_eq "I-SRV-7 413 code" "$(json_get 'd["code"]' <<<"$(body_of "$r")")" payload_too_large
json_get '"1024 KiB" in d["fix"] and "--max-body-kib" in d["fix"]' <<<"$(body_of "$r")" | grep -q True || fail "I-SRV-7 413 fix: $(body_of "$r")"
# form-decoding: chunked bodies and POSTs without Content-Length are rejected with a clear 400
r=$(printf '{"q":"x","source":"en","target":"ko"}' | req -H 'Content-Type: application/json' -H 'Transfer-Encoding: chunked' --data-binary @- "$base/translate")
expect_eq "I-SRV-7 chunked status" "$(status_of "$r")" 400
expect_eq "I-SRV-7 chunked code" "$(json_get 'd["code"]' <<<"$(body_of "$r")")" invalid_request
json_get '"Content-Length" in d["error"]' <<<"$(body_of "$r")" | grep -q True || fail "I-SRV-7 chunked message: $r"
raw=$(python3 -I - $port <<'PY'
import socket, sys
s = socket.create_connection(("127.0.0.1", int(sys.argv[1])))
s.sendall(b"POST /translate HTTP/1.1\r\nHost: x\r\nContent-Type: application/json\r\n\r\n")
data = b""
while True:
    chunk = s.recv(4096)
    if not chunk: break
    data += chunk
print(data.decode().split("\r\n")[0])
PY
)
expect_eq "I-SRV-7 no Content-Length" "$raw" "HTTP/1.1 400 Bad Request"
raw=$(python3 -I - $port <<'PY'
import socket, sys
s = socket.create_connection(("127.0.0.1", int(sys.argv[1])))
s.sendall(b"POST /translate HTTP/1.1\r\nHost: x\r\nContent-Type: application/json\r\n\r\n{\"q\":\"x\",\"source\":\"en\",\"target\":\"ko\"}")
data = b""
while True:
    chunk = s.recv(4096)
    if not chunk: break
    data += chunk
print(data.decode().split("\r\n\r\n", 1)[1])
PY
)
json_get '"Content-Length" in d["error"]' <<<"$raw" | grep -q True || fail "I-SRV-7 body without Content-Length: $raw"
# form-decoding: a malformed percent escape in a form body keeps the text
r=$(req -d 'q=100%+off&source=en&target=ko' "$base/translate")
expect_eq "I-SRV-3 bad escape" "$(body_of "$r")" '{"translatedText":"[mock en→ko] 100% off"}'
# undetected-source: undetectable text with source=auto is English with confidence 0 (LibreTranslate parity), per item in batches
r=$(req -H 'Content-Type: application/json' -d '{"q":"12345","source":"auto","target":"ko"}' "$base/translate")
expect_eq "undetected-source status" "$(status_of "$r")" 200
expect_eq "undetected-source body" "$(body_of "$r")" '{"translatedText":"[mock en→ko] 12345","detectedLanguage":{"confidence":0,"language":"en"}}'
r=$(req -H 'Content-Type: application/json' -d '{"q":["Bonjour tout le monde","12345"],"source":"auto","target":"ko"}' "$base/translate")
expect_eq "undetected-source batch langs" "$(json_get '[x["language"] for x in d["detectedLanguage"]]' <<<"$(body_of "$r")")" "['fr', 'en']"
expect_eq "undetected-source batch conf0" "$(json_get 'd["detectedLanguage"][1]["confidence"]' <<<"$(body_of "$r")")" "0"
# /detect keeps unable_to_detect
r=$(req -H 'Content-Type: application/json' -d '{"q":"12345"}' "$base/detect")
expect_eq "undetected-source detect status" "$(status_of "$r")" 400
expect_eq "undetected-source detect code" "$(json_get 'd["code"]' <<<"$(body_of "$r")")" unable_to_detect
# the server survives all of that
expect_eq "I-SRV-7 alive" "$(json_get 'd["status"]' <<<"$(curl -s "$base/health")")" ok

# Speech: helpers
wav_info() { python3 -I -c 'import sys,wave; w=wave.open(sys.argv[1]); print(w.getnchannels(), w.getsampwidth()*8, w.getframerate(), w.getnframes())' "$1"; }
header_of() { tr -d '\r' <"$1" | awk -v k="$2" 'tolower($0) ~ "^" tolower(k) ":" { sub(/^[^:]*: */, ""); print; exit }'; }
speech() { # speech <outfile> <json>  -> prints status; headers in $work/hdr
  curl -s --max-time 10 -D "$work/hdr" -o "$1" -w '%{http_code}' -H 'Content-Type: application/json' -H 'Authorization: Bearer x' -d "$2" "$base/v1/audio/speech"
}

# I-SRV-12: xiaozhi-shaped request -> 200 audio/wav, 16-bit mono 24 kHz
st=$(speech "$work/s12.wav" '{"model":"yuna","input":"안녕하세요","voice":"Mocka","response_format":"wav","speed":1.0}')
expect_eq "I-SRV-12 status" "$st" 200
expect_eq "I-SRV-12 content-type" "$(header_of "$work/hdr" Content-Type)" "audio/wav"
expect_eq "I-SRV-12 content-length" "$(header_of "$work/hdr" Content-Length)" "$(wc -c <"$work/s12.wav" | tr -d ' ')"
expect_eq "I-SRV-12 connection" "$(header_of "$work/hdr" Connection)" "close"
[[ "$(head -c 4 "$work/s12.wav")" == "RIFF" && "$(dd if="$work/s12.wav" bs=1 skip=8 count=4 2>/dev/null)" == "WAVE" ]] || fail "I-SRV-12 RIFF/WAVE header"
read -r ch bits rate frames <<<"$(wav_info "$work/s12.wav")"
expect_eq "I-SRV-12 channels" "$ch" 1
expect_eq "I-SRV-12 bits" "$bits" 16
expect_eq "I-SRV-12 rate" "$rate" 24000
(( frames > 0 )) || fail "I-SRV-12 no frames"
# form body works too
st=$(curl -s --max-time 10 -o "$work/s12f.wav" -w '%{http_code}' -d 'input=hello+world&voice=Mockb' "$base/v1/audio/speech")
expect_eq "I-SRV-12 form status" "$st" 200

# I-SRV-13: pcm is headerless s16le; an omitted voice picks the language's voice
st=$(speech "$work/s13.pcm" '{"input":"안녕하세요","response_format":"pcm"}')
expect_eq "I-SRV-13 status" "$st" 200
expect_eq "I-SRV-13 content-type" "$(header_of "$work/hdr" Content-Type)" "audio/pcm"
pcm_bytes=$(wc -c <"$work/s13.pcm" | tr -d ' ')
(( pcm_bytes % 2 == 0 )) || fail "I-SRV-13 odd byte count $pcm_bytes"
# mock: 5 characters x 0.05 s x 24000 Hz x 2 bytes = 12000 (resampling may add or drop one sample)
(( pcm_bytes >= 11998 && pcm_bytes <= 12002 )) || fail "I-SRV-13 pcm length $pcm_bytes"
st=$(speech "$work/s13b.wav" '{"input":"안녕하세요","voice":"mock.ko.premium"}')
expect_eq "I-SRV-13 explicit id status" "$st" 200
expect_eq "I-SRV-13 wav = header + pcm" "$(wc -c <"$work/s13b.wav" | tr -d ' ')" "$((pcm_bytes + 44))"

# I-SRV-14: errors are JSON with the standard shape
r=$(req -H 'Content-Type: application/json' -d '{"input":"hi","response_format":"mp3"}' "$base/v1/audio/speech")
expect_eq "I-SRV-14 mp3 status" "$(status_of "$r")" 400
expect_eq "I-SRV-14 mp3 body" "$(json_get '[d["code"], d["field"], d["received"]]' <<<"$(body_of "$r")")" "['invalid_request', 'response_format', 'mp3']"
json_get '"pcm" in d["fix"] and "wav" in d["fix"]' <<<"$(body_of "$r")" | grep -q True || fail "I-SRV-14 mp3 fix: $(body_of "$r")"
r=$(req -H 'Content-Type: application/json' -d '{"input":"안녕하세요","voice":"nope"}' "$base/v1/audio/speech")
expect_eq "I-SRV-14 voice status" "$(status_of "$r")" 400
expect_eq "I-SRV-14 voice body" "$(json_get '[d["code"], d["field"], d["received"]]' <<<"$(body_of "$r")")" "['unsupported_voice', 'voice', 'nope']"
long=$(python3 -I -c 'import json; print(json.dumps({"input": "가"*4097}))')
r=$(req -H 'Content-Type: application/json' -d "$long" "$base/v1/audio/speech")
expect_eq "I-SRV-14 4097 status" "$(status_of "$r")" 400
expect_eq "I-SRV-14 4097 body" "$(json_get '[d["code"], d["field"]]' <<<"$(body_of "$r")")" "['invalid_request', 'input']"
long=$(python3 -I -c 'import json; print(json.dumps({"input": "가"*4096}))')
r=$(req -H 'Content-Type: application/json' -d "$long" "$base/v1/audio/speech")
expect_eq "I-SRV-14 4096 ok" "$(status_of "$r" | head -c 3)" 200
r=$(req -H 'Content-Type: application/json' -d '{"voice":"x"}' "$base/v1/audio/speech")
expect_eq "I-SRV-14 missing input" "$(json_get '[d["code"], d["field"]]' <<<"$(body_of "$r")")" "['invalid_request', 'input']"
r=$(req -H 'Content-Type: application/json' -d '{"input":"hi","speed":9}' "$base/v1/audio/speech")
expect_eq "I-SRV-14 speed" "$(json_get 'd["field"]' <<<"$(body_of "$r")")" speed
r=$(req -H 'Content-Type: application/json' -d '{"input":"hi","stream_format":"sse"}' "$base/v1/audio/speech")
expect_eq "I-SRV-14 sse" "$(json_get '[d["code"], d["field"]]' <<<"$(body_of "$r")")" "['invalid_request', 'stream_format']"
r=$(req "$base/v1/audio/speech")
expect_eq "I-SRV-14 405 status" "$(status_of "$r")" 405
expect_eq "I-SRV-14 405 body" "$(json_get '[d["code"], d["fix"], d["received"]]' <<<"$(body_of "$r")")" "['method_not_allowed', 'use POST /v1/audio/speech', 'GET']"
r=$(req -X POST "$base/voices")
expect_eq "I-SRV-14 405 voices" "$(json_get 'd["fix"]' <<<"$(body_of "$r")")" "use GET /voices"
r=$(req "$base/voices?language=xx-INVALID")
expect_eq "I-SRV-14 voices bad language status" "$(status_of "$r")" 400
expect_eq "I-SRV-14 voices bad language body" "$(json_get '[d["code"], d["field"], d["received"]]' <<<"$(body_of "$r")")" "['invalid_request', 'language', 'xx-INVALID']"

# I-SRV-15: nothing audible is an error, never a silent 200
r=$(req -H 'Content-Type: application/json' -d '{"input":"[[silent]]","voice":"Mocka"}' "$base/v1/audio/speech")
expect_eq "I-SRV-15 status" "$(status_of "$r")" 422
expect_eq "I-SRV-15 code" "$(json_get 'd["code"]' <<<"$(body_of "$r")")" no_audio
json_get '"maclang doctor" in d["fix"]' <<<"$(body_of "$r")" | grep -q True || fail "I-SRV-15 fix: $(body_of "$r")"

# I-SRV-18: voices
r=$(req "$base/voices")
expect_eq "I-SRV-18 status" "$(status_of "$r")" 200
expect_eq "I-SRV-18 body" "$(body_of "$r")" '[{"id":"mock.en","name":"Mockb","language":"en-US","quality":"default"},{"id":"mock.ko.premium","name":"Mocka (Premium)","language":"ko-KR","quality":"premium"},{"id":"mock.ko.compact","name":"Mocka","language":"ko-KR","quality":"default"}]'
r=$(req "$base/voices?language=ko")
expect_eq "I-SRV-18 ko ids" "$(json_get '[v["id"] for v in d]' <<<"$(body_of "$r")")" "['mock.ko.premium', 'mock.ko.compact']"
r=$(req "$base/voices?language=ja")
expect_eq "I-SRV-18 ja empty" "$(body_of "$r")" "[]"

# Privacy: the speech path logs the request line only
curl -s -H 'Content-Type: application/json' -d '{"input":"sekrit-speech-xyz","voice":"Mockb"}' "$base/v1/audio/speech" -o /dev/null
if grep -q 'sekrit-speech-xyz' "$work/server.log"; then fail "log leaked speech input"; fi
if grep -q 'Mockb' "$work/server.log"; then fail "log leaked the voice"; fi
grep -q 'POST /v1/audio/speech -> 200' "$work/server.log" || fail "speech request log line missing"
grep -q 'POST /v1/audio/speech -> 422 no_audio' "$work/server.log" || fail "speech error log line missing"

# Privacy: logs never contain request text or translations
curl -s -H 'Content-Type: application/json' -d '{"q":"sekrit-text-xyz","source":"en","target":"ko"}' "$base/translate" >/dev/null
if grep -q 'sekrit-text-xyz' "$work/server.log"; then fail "log leaked request text"; fi
grep -q 'POST /translate' "$work/server.log" || fail "request log line missing"

# I-SRV-9: a second serve on the same port exits 0 immediately (already running)
start=$(now_ms)
set +e; MACLANG_ENGINE=mock "$bin" serve --port $port 2>"$work/second.log"; rc=$?; set -e
elapsed=$(( $(now_ms) - start ))
expect_eq "I-SRV-9 exit" "$rc" 0
(( elapsed < 3000 )) || fail "I-SRV-9 took ${elapsed}ms"
grep -q 'already running' "$work/second.log" || fail "I-SRV-9 log"
kill -0 "$server_pid" 2>/dev/null || fail "I-SRV-9 original server died"

# I-SRV-8: SIGTERM -> exit 0 and the port is released
kill -TERM "$server_pid"
set +e; wait "$server_pid"; rc=$?; set -e
expect_eq "I-SRV-8 exit" "$rc" 0
for _ in $(seq 1 30); do listening || break; sleep 0.1; done
listening && fail "I-SRV-8 port still bound"

# SIGINT behaves the same
start_server "$work/int.log"
int_pid=$started_pid
kill -INT "$int_pid"
set +e; wait "$int_pid"; rc=$?; set -e
expect_eq "I-SRV-8 SIGINT exit" "$rc" 0

# Engine calls are serialized (3 concurrent 400ms calls take >= 1.2s) and bounded by --engine-timeout
export MACLANG_MOCK_DELAY_MS=400
start_server "$work/slow.log"
slow_pid=$started_pid
start=$(now_ms)
for i in 1 2 3; do
  curl -s -o /dev/null -H 'Content-Type: application/json' -d '{"q":"x","source":"en","target":"ko"}' "$base/translate" &
done
wait_jobs=$(jobs -p | grep -v "^$slow_pid$" || true)
for j in $wait_jobs; do wait "$j" 2>/dev/null || true; done
elapsed=$(( $(now_ms) - start ))
(( elapsed >= 1150 )) || fail "engine calls were not serialized (${elapsed}ms)"
kill -TERM "$slow_pid"; wait "$slow_pid" 2>/dev/null || true
unset MACLANG_MOCK_DELAY_MS

export MACLANG_MOCK_DELAY_MS=3000
server_args="--engine-timeout 1"
start_server "$work/timeout.log"
to_pid=$started_pid
server_args=""
start=$(now_ms)
r=$(req -H 'Content-Type: application/json' -d '{"q":"x","source":"en","target":"ko"}' "$base/translate")
elapsed=$(( $(now_ms) - start ))
expect_eq "engine-timeout status" "$(status_of "$r")" 504
expect_eq "engine-timeout code" "$(json_get 'd["code"]' <<<"$(body_of "$r")")" timeout
(( elapsed < 2500 )) || fail "engine-timeout took ${elapsed}ms"
kill -TERM "$to_pid"; wait "$to_pid" 2>/dev/null || true
unset MACLANG_MOCK_DELAY_MS

# I-SRV-16: a stuck synthesis is bounded by --engine-timeout
export MACLANG_MOCK_DELAY_MS=3000
server_args="--engine-timeout 1"
start_server "$work/speech-timeout.log"
sto_pid=$started_pid
server_args=""
start=$(now_ms)
r=$(req -H 'Content-Type: application/json' -d '{"input":"안녕하세요"}' "$base/v1/audio/speech")
elapsed=$(( $(now_ms) - start ))
expect_eq "I-SRV-16 status" "$(status_of "$r")" 504
expect_eq "I-SRV-16 code" "$(json_get 'd["code"]' <<<"$(body_of "$r")")" timeout
(( elapsed < 2500 )) || fail "I-SRV-16 took ${elapsed}ms"
kill -TERM "$sto_pid"; wait "$sto_pid" 2>/dev/null || true
unset MACLANG_MOCK_DELAY_MS

# I-SRV-17: speech and translation run on separate queues (1500 ms each, concurrently < 2800 ms)
export MACLANG_MOCK_DELAY_MS=1500
start_server "$work/queues.log"
q_pid=$started_pid
start=$(now_ms)
curl -s --max-time 10 -o "$work/q-speech.wav" -w '%{http_code}' -H 'Content-Type: application/json' -d '{"input":"안녕하세요"}' "$base/v1/audio/speech" >"$work/q-speech.status" &
speech_job=$!
curl -s --max-time 10 -o /dev/null -w '%{http_code}' -H 'Content-Type: application/json' -d '{"q":"x","source":"en","target":"ko"}' "$base/translate" >"$work/q-translate.status" &
translate_job=$!
wait "$speech_job" "$translate_job"
elapsed=$(( $(now_ms) - start ))
expect_eq "I-SRV-17 speech status" "$(cat "$work/q-speech.status")" 200
expect_eq "I-SRV-17 translate status" "$(cat "$work/q-translate.status")" 200
(( elapsed < 2800 )) || fail "I-SRV-17 queues are not separate (${elapsed}ms)"
(( elapsed >= 1400 )) || fail "I-SRV-17 mock delay not applied (${elapsed}ms)"
kill -TERM "$q_pid"; wait "$q_pid" 2>/dev/null || true
unset MACLANG_MOCK_DELAY_MS

# I-SRV-10: another program holds the port -> exit 1
holder_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
python3 -I "$holder_dir/port-holder.py" $port "$work/holder.err" &
py_pid=$!; pids+=("$py_pid")
for _ in $(seq 1 350); do listening && break; sleep 0.1; done   # the helper retries the bind for up to 30 s
listening || { cat "$work/holder.err" 2>/dev/null >&2; fail "I-SRV-10 could not occupy the port"; }
set +e; MACLANG_ENGINE=mock "$bin" serve --port $port 2>"$work/occupied.log"; rc=$?; set -e
expect_eq "I-SRV-10 exit" "$rc" 1
kill "$py_pid" 2>/dev/null || true; wait "$py_pid" 2>/dev/null || true
for _ in $(seq 1 30); do listening || break; sleep 0.1; done

# I-SRV-11: real engine outside a GUI session is refused before binding
if [[ "$(/bin/launchctl managername 2>/dev/null || echo unknown)" != "Aqua" ]]; then
  set +e; env -u MACLANG_ENGINE "$bin" serve --port $port 2>"$work/refuse.log"; rc=$?; set -e
  expect_eq "I-SRV-11 exit" "$rc" 75
  grep -q session_unavailable "$work/refuse.log" || fail "I-SRV-11 stderr"
  listening && fail "I-SRV-11 bound the port"
else
  echo "note: I-SRV-11 skipped (running inside an Aqua session)"
fi

# Invalid flags fail fast
set +e; MACLANG_ENGINE=mock "$bin" serve --port abc 2>/dev/null; rc=$?; set -e
expect_eq "bad --port exit" "$rc" 64

listening && fail "port still bound at the end"
echo "ok: serve contract"
