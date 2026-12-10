#!/usr/bin/env bash
# HTTP server contract test. Usage: serve-contract.sh <maclang-binary>
# Uses the mock engine on 127.0.0.1:19091. Every process started here is killed on exit.
set -euo pipefail

bin=${1:?usage: serve-contract.sh <binary>}
port=19091
base="http://127.0.0.1:$port"
work=$(mktemp -d)
export MACLANG_HOME="$work/home"
mkdir -p "$work/tmp"
export TMPDIR="$work/tmp"   # transcription uploads must not leave files here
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
expect_eq "I-SRV-1 version" "$(json_get 'd["version"]' <<<"$h")" 0.2.0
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
expect_eq "I-SRV-7 404 fix" "$(json_get '[d["fix"], d["field"], d["received"]]' <<<"$(body_of "$r")")" "['use GET /health, POST /translate, POST /detect, GET /languages, POST /v1/audio/speech, POST /v1/audio/transcriptions, GET /voices, POST /v1/chat/completions or GET /v1/models', 'path', '/nope']"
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

# --- chat completions (mock engine) ---
chat="$base/v1/chat/completions"
chatreq() { curl -s --max-time 20 -w '\n%{http_code}' -H 'Content-Type: application/json' "$@"; }

# I-SRV-25: OpenAI-shaped request -> 200 completion; the model list
r=$(chatreq -D "$work/hdr" -H 'Authorization: Bearer x' -d '{"model":"gpt-4o","messages":[{"role":"system","content":"be brief"},{"role":"user","content":"hi"}],"temperature":0.2,"max_tokens":50,"stream":false,"user":"u"}' "$chat")
expect_eq "I-SRV-25 status" "$(status_of "$r")" 200
expect_eq "I-SRV-25 content-type" "$(header_of "$work/hdr" Content-Type)" "application/json; charset=utf-8"
expect_eq "I-SRV-25 keys" "$(json_get 'list(d)' <<<"$(body_of "$r")")" "['id', 'object', 'created', 'model', 'choices', 'usage']"
expect_eq "I-SRV-25 content" "$(json_get 'd["choices"][0]["message"]["content"]' <<<"$(body_of "$r")")" "[mock] (be brief) hi"
expect_eq "I-SRV-25 shape" "$(json_get '[d["object"], d["model"], d["choices"][0]["index"], d["choices"][0]["message"]["role"], d["choices"][0]["finish_reason"], d["usage"]]' <<<"$(body_of "$r")")" "['chat.completion', 'apple-on-device', 0, 'assistant', 'stop', {'prompt_tokens': 0, 'completion_tokens': 0, 'total_tokens': 0}]"
expect_eq "I-SRV-25 id" "$(json_get '__import__("re").fullmatch(r"chatcmpl-[0-9a-f]{32}", d["id"]) is not None' <<<"$(body_of "$r")")" True
expect_eq "I-SRV-25 created" "$(json_get 'abs(d["created"] - __import__("time").time()) < 60' <<<"$(body_of "$r")")" True
r=$(chatreq -d '{"messages":[{"role":"user","content":[{"type":"text","text":"a"},{"type":"text","text":"b"}]}]}' "$chat")
expect_eq "I-SRV-25 parts" "$(json_get 'd["choices"][0]["message"]["content"]' <<<"$(body_of "$r")")" "[mock] a
b"
r=$(chatreq -d '{"messages":[{"role":"user","content":"a"},{"role":"assistant","content":"b"},{"role":"user","content":"c"}]}' "$chat")
expect_eq "I-SRV-25 history" "$(json_get 'd["choices"][0]["message"]["content"]' <<<"$(body_of "$r")")" "[mock] Conversation so far:
User: a
Assistant: b

User: c"
r=$(req -D "$work/hdr" "$base/v1/models")
expect_eq "I-SRV-25 models status" "$(status_of "$r")" 200
expect_eq "I-SRV-25 models body" "$(body_of "$r")" '{"object":"list","data":[{"id":"apple-on-device","object":"model","created":0,"owned_by":"apple"}]}'

# I-SRV-26: errors are JSON with the standard shape
# (v0.3 streams "stream": true, see I-SRV-30; a non-boolean stream is still a 400)
r=$(chatreq -d '{"messages":[{"role":"user","content":"hi"}],"stream":"yes"}' "$chat")
expect_eq "I-SRV-26 stream status" "$(status_of "$r")" 400
expect_eq "I-SRV-26 stream body" "$(json_get '[d["code"], d["field"], d["received"]]' <<<"$(body_of "$r")")" "['invalid_request', 'stream', 'yes']"
r=$(chatreq -d '{"messages":[{"role":"user","content":[{"type":"image_url","image_url":{"url":"x"}}]}]}' "$chat")
expect_eq "I-SRV-26 image" "$(json_get '[d["code"], d["field"], "macvis ask" in d["fix"]]' <<<"$(body_of "$r")")" "['invalid_request', 'messages[0].content', True]"
r=$(chatreq -d '{"messages":[{"role":"user","content":"x [[blocked]]"}]}' "$chat")
expect_eq "I-SRV-26 blocked status" "$(status_of "$r")" 422
expect_eq "I-SRV-26 blocked code" "$(json_get 'd["code"]' <<<"$(body_of "$r")")" content_blocked
r=$(chatreq -D "$work/hdr" -d '{"messages":[{"role":"user","content":"[[unavailable]]"}]}' "$chat")
expect_eq "I-SRV-26 unavailable status line" "$(head -n 1 "$work/hdr" | tr -d '\r')" "HTTP/1.1 503 Service Unavailable"
expect_eq "I-SRV-26 unavailable status" "$(status_of "$r")" 503
expect_eq "I-SRV-26 unavailable body" "$(json_get '[d["code"], "1013" in d["error"], "maclang doctor" in d["fix"]]' <<<"$(body_of "$r")")" "['model_unavailable', True, True]"
r=$(chatreq -d '{"messages":[{"role":"assistant","content":"x"}]}' "$chat")
expect_eq "I-SRV-26 last role" "$(json_get '[d["code"], d["field"], d["received"]]' <<<"$(body_of "$r")")" "['invalid_request', 'messages', 'assistant']"
r=$(chatreq -d '{"messages":[{"role":"user","content":"x"}],"temperature":3}' "$chat")
expect_eq "I-SRV-26 temperature" "$(json_get '[d["field"], d["received"]]' <<<"$(body_of "$r")")" "['temperature', '3']"
r=$(chatreq -d '{"messages":[{"role":"user","content":"x"}],"tools":[]}' "$chat")
expect_eq "I-SRV-26 tools" "$(json_get 'd["field"]' <<<"$(body_of "$r")")" tools
r=$(req "$chat")
expect_eq "I-SRV-26 405 status" "$(status_of "$r")" 405
expect_eq "I-SRV-26 405 body" "$(json_get '[d["code"], d["fix"], d["received"]]' <<<"$(body_of "$r")")" "['method_not_allowed', 'use POST /v1/chat/completions', 'GET']"
r=$(req -X POST "$base/v1/models")
expect_eq "I-SRV-26 405 models" "$(json_get 'd["fix"]' <<<"$(body_of "$r")")" "use GET /v1/models"
grep -q 'POST /v1/chat/completions -> 200' "$work/server.log" || fail "I-SRV-26 chat request log line missing"
grep -q 'POST /v1/chat/completions -> 422 content_blocked' "$work/server.log" || fail "I-SRV-26 blocked log line missing"
grep -q 'POST /v1/chat/completions -> 503 model_unavailable' "$work/server.log" || fail "I-SRV-26 unavailable log line missing"
grep -q 'GET /v1/models -> 200' "$work/server.log" || fail "I-SRV-26 models log line missing"
if grep -q -e 'be brief' -e 'Conversation so far' -e 'mock\]' "$work/server.log"; then fail "I-SRV-26 the server log contains prompt or completion text"; fi

# Server-sent events: the data of each event with the milliseconds since the stream began (curl -N output on stdin).
sse_events() {
  python3 -I -c '
import json, sys, time
t0 = time.monotonic(); events = []; lines = []
for raw in sys.stdin.buffer:
    line = raw.decode().rstrip("\r\n")
    if line == "":
        if lines:
            events.append({"data": "\n".join(lines), "ms": round((time.monotonic() - t0) * 1000)})
        lines = []
    elif line.startswith("data:"):
        v = line[5:]
        lines.append(v[1:] if v.startswith(" ") else v)
print(json.dumps(events, ensure_ascii=False))'
}
chunks() { python3 -I -c 'import json,sys; print(json.dumps([json.loads(e["data"]) for e in json.load(sys.stdin) if e["data"] != "[DONE]"], ensure_ascii=False))'; }
streamreq() { curl -sN --max-time 20 -H 'Content-Type: application/json' "$@"; }

# I-SRV-30: "stream": true answers with chat.completion.chunk events and data: [DONE]; the deltas join to the
# non-streamed content; include_usage adds a usage chunk; stream_options must be well formed
streamreq -D "$work/hdr" -d '{"model":"gpt-4o","messages":[{"role":"system","content":"be brief"},{"role":"user","content":"hi there"}],"stream":true}' "$chat" | sse_events >"$work/s30.json"
expect_eq "I-SRV-30 status line" "$(head -n 1 "$work/hdr" | tr -d '\r')" "HTTP/1.1 200 OK"
expect_eq "I-SRV-30 content-type" "$(header_of "$work/hdr" Content-Type)" "text/event-stream; charset=utf-8"
expect_eq "I-SRV-30 cache-control" "$(header_of "$work/hdr" Cache-Control)" "no-cache"
expect_eq "I-SRV-30 no content-length" "$(grep -ci '^content-length:' "$work/hdr" || true)" 0
expect_eq "I-SRV-30 done last" "$(json_get 'd[-1]["data"]' <"$work/s30.json")" "[DONE]"
chunks <"$work/s30.json" >"$work/s30.chunks"
expect_eq "I-SRV-30 role first" "$(json_get 'd[0]["choices"]' <"$work/s30.chunks")" "[{'index': 0, 'delta': {'role': 'assistant', 'content': ''}, 'finish_reason': None}]"
expect_eq "I-SRV-30 deltas join" "$(json_get '"".join(c["choices"][0]["delta"].get("content", "") for c in d)' <"$work/s30.chunks")" "[mock] (be brief) hi there"
expect_eq "I-SRV-30 delta count" "$(json_get 'sum(1 for c in d if c["choices"][0]["delta"].get("content"))' <"$work/s30.chunks")" 5
expect_eq "I-SRV-30 stop last" "$(json_get 'd[-1]["choices"]' <"$work/s30.chunks")" "[{'index': 0, 'delta': {}, 'finish_reason': 'stop'}]"
expect_eq "I-SRV-30 envelope" "$(json_get '[len({c["id"] for c in d}), len({c["created"] for c in d}), {c["object"] for c in d}, {c["model"] for c in d}, list(d[1])]' <"$work/s30.chunks")" "[1, 1, {'chat.completion.chunk'}, {'apple-on-device'}, ['id', 'object', 'created', 'model', 'choices']]"
expect_eq "I-SRV-30 id" "$(json_get '__import__("re").fullmatch(r"chatcmpl-[0-9a-f]{32}", d[0]["id"]) is not None' <"$work/s30.chunks")" True
streamreq -d '{"messages":[{"role":"user","content":"hi"}],"stream":true,"stream_options":{"include_usage":true}}' "$chat" | sse_events >"$work/s30u.json"
chunks <"$work/s30u.json" >"$work/s30u.chunks"
expect_eq "I-SRV-30 usage chunk" "$(json_get '[d[-1]["choices"], d[-1]["usage"], d[-2]["choices"][0]["finish_reason"]]' <"$work/s30u.chunks")" "[[], {'prompt_tokens': 0, 'completion_tokens': 0, 'total_tokens': 0}, 'stop']"
expect_eq "I-SRV-30 usage then done" "$(json_get 'd[-1]["data"]' <"$work/s30u.json")" "[DONE]"
r=$(chatreq -d '{"messages":[{"role":"user","content":"hi"}],"stream":true,"stream_options":{"include_usage":1}}' "$chat")
expect_eq "I-SRV-30 bad stream_options" "$(status_of "$r") $(json_get '[d["code"], d["field"]]' <<<"$(body_of "$r")")" "400 ['invalid_request', 'stream_options.include_usage']"
# the non-streamed answer is unchanged
r=$(chatreq -d '{"messages":[{"role":"system","content":"be brief"},{"role":"user","content":"hi there"}],"stream":false}' "$chat")
expect_eq "I-SRV-30 non-streamed content" "$(json_get 'd["choices"][0]["message"]["content"]' <<<"$(body_of "$r")")" "[mock] (be brief) hi there"

# I-SRV-31 (fast part): a failure before the first delta is the usual JSON error; after it, an error event and no [DONE]
r=$(chatreq -d '{"messages":[{"role":"user","content":"x [[blocked]]"}],"stream":true}' "$chat")
expect_eq "I-SRV-31 blocked before output" "$(status_of "$r") $(json_get 'd["code"]' <<<"$(body_of "$r")")" "422 content_blocked"
r=$(chatreq -d '{"messages":[{"role":"user","content":"[[unavailable]]"}],"stream":true}' "$chat")
expect_eq "I-SRV-31 unavailable before output" "$(status_of "$r") $(json_get 'd["code"]' <<<"$(body_of "$r")")" "503 model_unavailable"
streamreq -D "$work/hdr" -d '{"messages":[{"role":"user","content":"x [[midfail]]"}],"stream":true}' "$chat" | sse_events >"$work/s31.json"
expect_eq "I-SRV-31 midfail status" "$(head -n 1 "$work/hdr" | tr -d '\r')" "HTTP/1.1 200 OK"
expect_eq "I-SRV-31 midfail events" "$(json_get '[json.loads(d[1]["data"])["choices"][0]["delta"], json.loads(d[-1]["data"])["code"], "error" in json.loads(d[-1]["data"]), len(d)]' <"$work/s31.json")" "[{'content': '[mock] '}, 'content_blocked', True, 3]"
grep -q 'POST /v1/chat/completions -> 200 stream$' "$work/server.log" || fail "I-SRV-31 stream log line missing"
grep -q 'POST /v1/chat/completions -> 200 stream content_blocked' "$work/server.log" || fail "I-SRV-31 mid-stream error log line missing"
if grep -q -e 'hi there' -e 'mock\]' -e 'midfail' "$work/server.log"; then fail "I-SRV-31 the server log contains prompt or completion text"; fi

# I-SRV-32: response_format json_schema answers with JSON that follows the schema (the mock fills every
# property); unsupported keywords and json_object are 400s naming the problem; streamed, the JSON is one piece
schema='{"type":"json_schema","json_schema":{"name":"city_answer","strict":true,"schema":{"type":"object","properties":{"city":{"type":"string"},"population_millions":{"type":"number"}},"required":["city","population_millions"],"additionalProperties":false}}}'
r=$(chatreq -d "{\"messages\":[{\"role\":\"user\",\"content\":\"capital?\"}],\"response_format\":$schema}" "$chat")
expect_eq "I-SRV-32 status" "$(status_of "$r")" 200
expect_eq "I-SRV-32 content" "$(json_get 'd["choices"][0]["message"]["content"]' <<<"$(body_of "$r")")" '{"city":"mock","population_millions":0}'
expect_eq "I-SRV-32 content parses" "$(json_get 'sorted(json.loads(d["choices"][0]["message"]["content"]))' <<<"$(body_of "$r")")" "['city', 'population_millions']"
r=$(chatreq -d '{"messages":[{"role":"user","content":"x"}],"response_format":{"type":"json_schema","json_schema":{"name":"a","schema":{"type":"object","properties":{"age":{"type":"integer","minimum":0}}}}}}' "$chat")
expect_eq "I-SRV-32 unsupported keyword" "$(status_of "$r") $(json_get '[d["code"], d["field"], d["received"], d["fix"].startswith("remove \"minimum\" at .properties.age; maclang supports")]' <<<"$(body_of "$r")")" "400 ['invalid_request', 'response_format.json_schema.schema.properties.age', 'minimum', True]"
r=$(chatreq -d '{"messages":[{"role":"user","content":"x"}],"response_format":{"type":"json_object"}}' "$chat")
expect_eq "I-SRV-32 json_object" "$(status_of "$r") $(json_get '[d["field"], d["received"], "json_schema" in d["fix"]]' <<<"$(body_of "$r")")" "400 ['response_format.type', 'json_object', True]"
streamreq -d "{\"messages\":[{\"role\":\"user\",\"content\":\"capital?\"}],\"stream\":true,\"response_format\":$schema}" "$chat" | sse_events >"$work/s32.json"
chunks <"$work/s32.json" >"$work/s32.chunks"
expect_eq "I-SRV-32 streamed pieces" "$(json_get '[c["choices"][0]["delta"]["content"] for c in d if c["choices"][0]["delta"].get("content")]' <"$work/s32.chunks")" "['{\"city\":\"mock\",\"population_millions\":0}']"
expect_eq "I-SRV-32 streamed done" "$(json_get 'd[-1]["data"]' <"$work/s32.json")" "[DONE]"

# --- transcription (mock engine) ---
make_wav() { python3 -I -c 'import sys,wave,struct; w=wave.open(sys.argv[1],"wb"); w.setnchannels(1); w.setsampwidth(2); w.setframerate(16000); w.writeframes(b"".join(struct.pack("<h", (i%100)*50) for i in range(int(sys.argv[2])))); w.close()' "$1" "$2"; }
make_wav "$work/t.wav" 16000
make_wav "$work/empty.wav" 0
make_wav "$work/big.wav" 800000   # 1.6 MB: over the 1 MiB text cap, under the 25 MiB audio cap
printf 'this is not audio' >"$work/corrupt.bin"
stt="$base/v1/audio/transcriptions"
sttreq() { curl -s --max-time 20 -w '\n%{http_code}' "$@"; }

# I-SRV-19: OpenAI-style multipart (file name, content type and extra fields do not matter)
r=$(sttreq -D "$work/hdr" -F file=@"$work/t.wav" -F model=whisper-1 -F language=ko "$stt")
expect_eq "I-SRV-19 status" "$(status_of "$r")" 200
expect_eq "I-SRV-19 body" "$(body_of "$r")" '{"text":"[mock ko-KR] 16000 frames"}'
expect_eq "I-SRV-19 content-type" "$(header_of "$work/hdr" Content-Type)" "application/json; charset=utf-8"
r=$(sttreq -F "file=@$work/t.wav;filename=blob;type=application/octet-stream" -F prompt=hi -F temperature=0 -F 'timestamp_granularities[]=word' -F response_format=json -F language=en "$stt")
expect_eq "I-SRV-19 other fields" "$(body_of "$r")" '{"text":"[mock en-US] 16000 frames"}'
r=$(sttreq -F language=ko -F file=@"$work/t.wav" -F response_format=text "$stt")
expect_eq "I-SRV-19 text format" "$(body_of "$r")" '[mock ko-KR] 16000 frames'
expect_eq "I-SRV-19 big upload over the text cap" "$(status_of "$(sttreq -F file=@"$work/big.wav" -F language=ko "$stt")")" 200

# I-SRV-20: raw audio body (maclang extension), options in the query
r=$(sttreq -D "$work/hdr" -H 'Content-Type: audio/wav' --data-binary @"$work/t.wav" "$stt?language=ko&response_format=text")
expect_eq "I-SRV-20 status" "$(status_of "$r")" 200
expect_eq "I-SRV-20 content-type" "$(header_of "$work/hdr" Content-Type)" "text/plain; charset=utf-8"
expect_eq "I-SRV-20 length" "$(header_of "$work/hdr" Content-Length)" "$(printf '%s' '[mock ko-KR] 16000 frames' | wc -c | tr -d ' ')"
curl -s --max-time 10 -H 'Content-Type: audio/wav' --data-binary @"$work/t.wav" "$stt?language=ko&response_format=text" | od -An -c | grep -q '\\n' && fail "I-SRV-20 text body has a newline"
r=$(sttreq -H 'Content-Type: application/octet-stream' --data-binary @"$work/t.wav" "$stt?language=ko")
expect_eq "I-SRV-20 octet-stream json" "$(body_of "$r")" '{"text":"[mock ko-KR] 16000 frames"}'
r=$(sttreq -H 'Content-Type: audio/wav' --data-binary @"$work/t.wav" "$stt?language=%6Bo")
expect_eq "I-SRV-20 percent-encoded query" "$(body_of "$r")" '{"text":"[mock ko-KR] 16000 frames"}'

# I-SRV-33: timed formats. The mock splits the 1 s recording into two halves: verbose_json has both segments,
# srt and vtt render them with millisecond times; json and text stay as they were (I-SRV-19/20)
r=$(sttreq -D "$work/hdr" -F file=@"$work/t.wav" -F model=whisper-1 -F language=ko -F response_format=verbose_json "$stt")
expect_eq "I-SRV-33 verbose status" "$(status_of "$r")" 200
expect_eq "I-SRV-33 verbose content-type" "$(header_of "$work/hdr" Content-Type)" "application/json; charset=utf-8"
expect_eq "I-SRV-33 verbose body" "$(body_of "$r")" '{"task":"transcribe","language":"korean","duration":1,"text":"[mock ko-KR] 16000 frames","segments":[{"id":0,"start":0,"end":0.5,"text":"[mock ko-KR]"},{"id":1,"start":0.5,"end":1,"text":"16000 frames"}]}'
curl -s --max-time 20 -D "$work/hdr" -o "$work/t.srt" -F file=@"$work/t.wav" -F language=ko -F response_format=srt "$stt"
expect_eq "I-SRV-33 srt content-type" "$(header_of "$work/hdr" Content-Type)" "text/plain; charset=utf-8"
printf '1\n00:00:00,000 --> 00:00:00,500\n[mock ko-KR]\n\n2\n00:00:00,500 --> 00:00:01,000\n16000 frames\n\n' >"$work/want.srt"
cmp -s "$work/t.srt" "$work/want.srt" || fail "I-SRV-33 srt body: $(od -c "$work/t.srt" | head -5)"
curl -s --max-time 20 -D "$work/hdr" -o "$work/t.vtt" -H 'Content-Type: audio/wav' --data-binary @"$work/t.wav" "$stt?language=en&response_format=vtt"
expect_eq "I-SRV-33 vtt content-type" "$(header_of "$work/hdr" Content-Type)" "text/vtt; charset=utf-8"
printf 'WEBVTT\n\n00:00:00.000 --> 00:00:00.500\n[mock en-US]\n\n00:00:00.500 --> 00:00:01.000\n16000 frames\n\n' >"$work/want.vtt"
cmp -s "$work/t.vtt" "$work/want.vtt" || fail "I-SRV-33 vtt body: $(od -c "$work/t.vtt" | head -5)"

# I-SRV-21: errors are JSON with the standard shape
r=$(sttreq -H 'Content-Type: application/json' -d '{"file":"x"}' "$stt")
expect_eq "I-SRV-21 json status" "$(status_of "$r")" 400
expect_eq "I-SRV-21 json body" "$(json_get '[d["code"], d["field"], d["fix"]]' <<<"$(body_of "$r")")" \
  "['invalid_request', 'Content-Type', 'send multipart/form-data with a \"file\" part (curl -F file=@speech.wav -F model=whisper-1 …) or the raw audio bytes with Content-Type: audio/wav']"
r=$(sttreq -F file=@"$work/t.wav" -F language=ja "$stt")
expect_eq "I-SRV-21 not_installed status" "$(status_of "$r")" 400
expect_eq "I-SRV-21 not_installed body" "$(json_get '[d["code"], d["field"], d["received"], "en-US, ko-KR" in d["fix"], "--list-languages" in d["fix"]]' <<<"$(body_of "$r")")" "['not_installed', 'language', 'ja', True, True]"
r=$(sttreq -F file=@"$work/t.wav" -F language=xx "$stt")
expect_eq "I-SRV-21 unsupported" "$(json_get '[d["code"], d["received"]]' <<<"$(body_of "$r")")" "['unsupported_language', 'xx']"
# (v0.3 serves verbose_json, srt and vtt, see I-SRV-33; other formats are still a 400)
r=$(sttreq -F file=@"$work/t.wav" -F language=ko -F response_format=xml "$stt")
expect_eq "I-SRV-21 unknown format" "$(json_get '[d["code"], d["field"], d["received"], d["fix"]]' <<<"$(body_of "$r")")" "['invalid_request', 'response_format', 'xml', 'use \"response_format\": json (default), text, verbose_json, srt or vtt']"
r=$(sttreq -F file=@"$work/t.wav" -F language=korean "$stt")
expect_eq "I-SRV-21 malformed language" "$(status_of "$r")" 400
expect_eq "I-SRV-21 malformed language body" "$(json_get '[d["code"], d["field"], d["received"], "transcribe --list-languages" in d["fix"]]' <<<"$(body_of "$r")")" "['invalid_request', 'language', 'korean', True]"
r=$(sttreq -F file=@"$work/corrupt.bin" -F language=ko "$stt")
expect_eq "I-SRV-21 corrupt status" "$(status_of "$r")" 400
expect_eq "I-SRV-21 corrupt body" "$(json_get '[d["code"], d["field"], d["fix"]]' <<<"$(body_of "$r")")" "['invalid_request', 'file', 'send a WAV, AIFF, CAF, M4A/AAC, MP3 or FLAC file']"
r=$(sttreq -H 'Content-Type: audio/wav' --data-binary @"$work/corrupt.bin" "$stt?language=ko")
expect_eq "I-SRV-21 corrupt raw" "$(json_get 'd["field"]' <<<"$(body_of "$r")")" file
r=$(sttreq -H 'Content-Type: audio/wav' --data-binary '' "$stt?language=ko")
expect_eq "I-SRV-21 empty raw body" "$(json_get '[d["code"], d["field"]]' <<<"$(body_of "$r")")" "['invalid_request', 'file']"
r=$(sttreq -F file=@"$work/empty.wav" -F language=ko "$stt")
expect_eq "I-SRV-21 empty wav status" "$(status_of "$r")" 422
expect_eq "I-SRV-21 empty wav code" "$(json_get 'd["code"]' <<<"$(body_of "$r")")" no_audio
r=$(sttreq -F model=whisper-1 -F language=ko "$stt")
expect_eq "I-SRV-21 missing file" "$(json_get '[d["code"], d["field"]]' <<<"$(body_of "$r")")" "['invalid_request', 'file']"
r=$(sttreq -H 'Content-Type: multipart/form-data; boundary=ab' --data-binary $'--ab\r\nContent-Disposition: form-data; name="file"\r\n\r\nxx' "$stt")
expect_eq "I-SRV-21 no closing boundary" "$(json_get '[d["code"], d["field"]]' <<<"$(body_of "$r")")" "['invalid_request', 'body']"
r=$(sttreq -H 'Content-Type: multipart/form-data' --data-binary 'x' "$stt")
expect_eq "I-SRV-21 no boundary" "$(json_get '[d["code"], d["field"]]' <<<"$(body_of "$r")")" "['invalid_request', 'Content-Type']"
r=$(sttreq "$stt")
expect_eq "I-SRV-21 405 status" "$(status_of "$r")" 405
expect_eq "I-SRV-21 405 body" "$(json_get '[d["code"], d["fix"], d["received"]]' <<<"$(body_of "$r")")" "['method_not_allowed', 'use POST /v1/audio/transcriptions', 'GET']"

# I-SRV-22: audio uploads have their own size cap (25 MiB); other paths keep the 1 MiB text cap
head -c $((26 * 1024 * 1024)) /dev/zero >"$work/26m.bin"
r=$(sttreq -H 'Content-Type: audio/wav' --data-binary @"$work/26m.bin" "$stt?language=ko")
expect_eq "I-SRV-22 413 status" "$(status_of "$r")" 413
expect_eq "I-SRV-22 413 body" "$(json_get '[d["code"], d["field"], "--max-audio-mib" in d["fix"], "25 MiB" in d["error"]]' <<<"$(body_of "$r")")" "['payload_too_large', 'Content-Length', True, True]"
expect_eq "I-SRV-22 413 fix does not suggest compressing" "$(json_get '["m4a" in d["fix"], "compress" in d["fix"], "split" in d["fix"]]' <<<"$(body_of "$r")")" "[False, False, True]"
r=$(sttreq -F file=@"$work/26m.bin" -F language=ko "$stt")
expect_eq "I-SRV-22 413 multipart" "$(status_of "$r")" 413
r=$(req -H 'Content-Type: application/json' --data-binary "@$big" "$base/translate")
expect_eq "I-SRV-22 translate still capped" "$(status_of "$r")" 413
json_get '"1024 KiB" in d["fix"] and "--max-body-kib" in d["fix"]' <<<"$(body_of "$r")" | grep -q True || fail "I-SRV-22 translate 413 fix: $(body_of "$r")"
r=$(sttreq -H 'Content-Type: application/json' --data-binary "@$big" "$base/v1/audio/speech")
expect_eq "I-SRV-22 speech still capped" "$(status_of "$r")" 413
# Expect: 100-continue (curl sends it on its own for bodies over 1 MiB and waits 1 s for the answer):
# an accepted upload gets `100 Continue` at once, an oversized one the 413 at once.
start=$(now_ms)
r=$(sttreq -F file=@"$work/big.wav" -F language=ko "$stt")
elapsed=$(( $(now_ms) - start ))
expect_eq "I-SRV-22 1.6 MB multipart status" "$(status_of "$r")" 200
(( elapsed < 900 )) || fail "I-SRV-22 1.6 MB upload took ${elapsed}ms (curl waited for 100 Continue?)"
start=$(now_ms)
r=$(sttreq -H 'Expect: 100-continue' -H 'Content-Type: audio/wav' --data-binary @"$work/26m.bin" "$stt?language=ko")
elapsed=$(( $(now_ms) - start ))
expect_eq "I-SRV-22 Expect over the cap" "$(status_of "$r")" 413
(( elapsed < 900 )) || fail "I-SRV-22 oversized Expect upload took ${elapsed}ms (413 must come before the body)"
# the interim response itself, on a raw socket
expect_eq "I-SRV-22 interim response" "$(python3 -I - "$port" <<'PY'
import socket, sys
s = socket.create_connection(("127.0.0.1", int(sys.argv[1])), timeout=5)
s.sendall(b"POST /v1/audio/transcriptions?language=ko HTTP/1.1\r\nHost: x\r\nContent-Type: audio/wav\r\nContent-Length: 100\r\nExpect: 100-continue\r\n\r\n")
print(s.recv(100).split(b"\r\n")[0].decode())
s.close()
PY
)" "HTTP/1.1 100 Continue"

# the large cap is for POST only: other methods on the audio path get the normal text cap (413, not a 405 after reading 2 MiB)
head -c $((2 * 1024 * 1024)) /dev/zero >"$work/2m.bin"
for m in PUT GET DELETE; do
  r=$(sttreq -X "$m" -H 'Content-Type: audio/wav' --data-binary @"$work/2m.bin" "$stt")
  expect_eq "I-SRV-22 $m with 2 MiB status" "$(status_of "$r")" 413
  json_get '"1024 KiB" in d["fix"] and "--max-body-kib" in d["fix"]' <<<"$(body_of "$r")" | grep -q True || fail "I-SRV-22 $m 413 fix: $(body_of "$r")"
done
r=$(sttreq -X PUT -H 'Content-Type: audio/wav' --data-binary 'small' "$stt")
expect_eq "I-SRV-22 PUT small still 405" "$(status_of "$r")" 405
expect_eq "I-SRV-22 server alive" "$(json_get 'd["status"]' <<<"$(curl -s "$base/health")")" ok

# Privacy: the transcription path logs the request line only, and leaves no upload behind
curl -s -o /dev/null -F "file=@$work/t.wav;filename=sekrit-name-xyz.wav" -F language=ko "$stt"
if grep -q 'sekrit-name-xyz' "$work/server.log"; then fail "log leaked the upload name"; fi
if grep -q 'mock ko-KR' "$work/server.log"; then fail "log leaked the transcript"; fi
grep -q 'POST /v1/audio/transcriptions -> 200' "$work/server.log" || fail "transcription request log line missing"
grep -q 'POST /v1/audio/transcriptions -> 422 no_audio' "$work/server.log" || fail "transcription error log line missing"
grep -q -- '-> 413 payload_too_large' "$work/server.log" || fail "413 log line missing"
if grep -q 'language=' "$work/server.log"; then fail "log leaked the query string"; fi
[[ -z "$(ls -A "$work/tmp")" ]] || fail "I-SRV-22 uploads left in the temp dir: $(ls -A "$work/tmp")"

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

# I-SRV-23: a stuck transcription is bounded by --transcribe-timeout (not --engine-timeout) and still leaves no upload behind
# (the upload is unlinked once decoded, so nothing is left even at the instant the 504 is sent).
# `serve` also sweeps maclang-* directories older than 10 minutes from the temp dir at start.
mkdir "$work/tmp/maclang-stale-upload" "$work/tmp/maclang-fresh-upload" "$work/tmp/other-old-dir"
echo x >"$work/tmp/maclang-stale-upload/audio"
touch -t 202001010000 "$work/tmp/maclang-stale-upload" "$work/tmp/other-old-dir"
export MACLANG_MOCK_DELAY_MS=3000
server_args="--transcribe-timeout 1"
start_server "$work/stt-timeout.log"
stt_to_pid=$started_pid
server_args=""
[[ ! -e "$work/tmp/maclang-stale-upload" ]] || fail "I-SRV-23 stale upload dir survived the start-up sweep"
[[ -d "$work/tmp/maclang-fresh-upload" ]] || fail "I-SRV-23 sweep removed a fresh dir"
[[ -d "$work/tmp/other-old-dir" ]] || fail "I-SRV-23 sweep removed a foreign dir"
rmdir "$work/tmp/maclang-fresh-upload" "$work/tmp/other-old-dir"
start=$(now_ms)
r=$(sttreq -F file=@"$work/t.wav" -F language=ko "$stt")
elapsed=$(( $(now_ms) - start ))
expect_eq "I-SRV-23 status" "$(status_of "$r")" 504
expect_eq "I-SRV-23 code" "$(json_get 'd["code"]' <<<"$(body_of "$r")")" timeout
expect_eq "I-SRV-23 fix names the transcription limit" "$(json_get '["--transcribe-timeout" in d["fix"], "--engine-timeout" in d["fix"]]' <<<"$(body_of "$r")")" "[True, False]"
(( elapsed < 2500 )) || fail "I-SRV-23 took ${elapsed}ms"
[[ -z "$(ls -A "$work/tmp")" ]] || fail "I-SRV-23 upload left behind after the timeout: $(ls -A "$work/tmp")"
kill -TERM "$stt_to_pid"; wait "$stt_to_pid" 2>/dev/null || true
unset MACLANG_MOCK_DELAY_MS
# the transcription default (600 s) is independent of --engine-timeout: a 1 s engine timeout does not cut a 1.5 s transcription
export MACLANG_MOCK_DELAY_MS=1500
server_args="--engine-timeout 1"
start_server "$work/stt-independent.log"
sti_pid=$started_pid
server_args=""
r=$(sttreq -F file=@"$work/t.wav" -F language=ko "$stt")
expect_eq "I-SRV-23 independent of --engine-timeout" "$(status_of "$r")" 200
kill -TERM "$sti_pid"; wait "$sti_pid" 2>/dev/null || true
unset MACLANG_MOCK_DELAY_MS

# I-SRV-24: transcription has its own queue (1500 ms each, run together with translation and speech < 2800 ms)
export MACLANG_MOCK_DELAY_MS=1500
start_server "$work/stt-queues.log"
sq_pid=$started_pid
start=$(now_ms)
curl -s --max-time 10 -o /dev/null -w '%{http_code}' -F file=@"$work/t.wav" -F language=ko "$stt" >"$work/sq-stt.status" &
j1=$!
curl -s --max-time 10 -o /dev/null -w '%{http_code}' -H 'Content-Type: application/json' -d '{"q":"x","source":"en","target":"ko"}' "$base/translate" >"$work/sq-tr.status" &
j2=$!
curl -s --max-time 10 -o /dev/null -w '%{http_code}' -H 'Content-Type: application/json' -d '{"input":"안녕하세요"}' "$base/v1/audio/speech" >"$work/sq-sp.status" &
j3=$!
wait "$j1" "$j2" "$j3"
elapsed=$(( $(now_ms) - start ))
expect_eq "I-SRV-24 statuses" "$(cat "$work/sq-stt.status") $(cat "$work/sq-tr.status") $(cat "$work/sq-sp.status")" "200 200 200"
(( elapsed < 2800 )) || fail "I-SRV-24 queues are not separate (${elapsed}ms)"
(( elapsed >= 1400 )) || fail "I-SRV-24 mock delay not applied (${elapsed}ms)"
# two transcriptions share one queue: they run one after the other
start=$(now_ms)
for i in 1 2; do curl -s --max-time 10 -o /dev/null -F file=@"$work/t.wav" -F language=ko "$stt" & done
wait $(jobs -p | grep -v "^$sq_pid$")
elapsed=$(( $(now_ms) - start ))
(( elapsed >= 2900 )) || fail "I-SRV-24 two transcriptions were not serialized (${elapsed}ms)"
kill -TERM "$sq_pid"; wait "$sq_pid" 2>/dev/null || true
unset MACLANG_MOCK_DELAY_MS

# I-SRV-27: a stuck generation is bounded by --generate-timeout (not --engine-timeout)
export MACLANG_MOCK_DELAY_MS=3000
server_args="--generate-timeout 1"
start_server "$work/gen-timeout.log"
gto_pid=$started_pid
server_args=""
start=$(now_ms)
r=$(chatreq -d '{"messages":[{"role":"user","content":"hi"}]}' "$chat")
elapsed=$(( $(now_ms) - start ))
expect_eq "I-SRV-27 status" "$(status_of "$r")" 504
expect_eq "I-SRV-27 code" "$(json_get 'd["code"]' <<<"$(body_of "$r")")" timeout
(( elapsed < 2500 )) || fail "I-SRV-27 took ${elapsed}ms"
kill -TERM "$gto_pid"; wait "$gto_pid" 2>/dev/null || true
unset MACLANG_MOCK_DELAY_MS
# the generation default (120 s) is independent of --engine-timeout: a 1 s engine timeout does not cut a 1.5 s generation
export MACLANG_MOCK_DELAY_MS=1500
server_args="--engine-timeout 1"
start_server "$work/gen-independent.log"
gi_pid=$started_pid
server_args=""
r=$(chatreq -d '{"messages":[{"role":"user","content":"hi"}]}' "$chat")
expect_eq "I-SRV-27 independent of --engine-timeout" "$(status_of "$r")" 200
kill -TERM "$gi_pid"; wait "$gi_pid" 2>/dev/null || true
unset MACLANG_MOCK_DELAY_MS

# I-SRV-28: generation has its own queue (1500 ms each; run together with translation < 2800 ms, two generations one after the other)
export MACLANG_MOCK_DELAY_MS=1500
start_server "$work/gen-queues.log"
gq_pid=$started_pid
start=$(now_ms)
curl -s --max-time 10 -o /dev/null -w '%{http_code}' -H 'Content-Type: application/json' -d '{"messages":[{"role":"user","content":"hi"}]}' "$chat" >"$work/gq-chat.status" &
j1=$!
curl -s --max-time 10 -o /dev/null -w '%{http_code}' -H 'Content-Type: application/json' -d '{"q":"x","source":"en","target":"ko"}' "$base/translate" >"$work/gq-tr.status" &
j2=$!
wait "$j1" "$j2"
elapsed=$(( $(now_ms) - start ))
expect_eq "I-SRV-28 statuses" "$(cat "$work/gq-chat.status") $(cat "$work/gq-tr.status")" "200 200"
(( elapsed < 2800 )) || fail "I-SRV-28 queues are not separate (${elapsed}ms)"
(( elapsed >= 1400 )) || fail "I-SRV-28 mock delay not applied (${elapsed}ms)"
start=$(now_ms)
for i in 1 2; do curl -s --max-time 10 -o /dev/null -H 'Content-Type: application/json' -d '{"messages":[{"role":"user","content":"hi"}]}' "$chat" & done
wait $(jobs -p | grep -v "^$gq_pid$")
elapsed=$(( $(now_ms) - start ))
(( elapsed >= 2900 )) || fail "I-SRV-28 two generations were not serialized (${elapsed}ms)"
kill -TERM "$gq_pid"; wait "$gq_pid" 2>/dev/null || true
unset MACLANG_MOCK_DELAY_MS

# I-SRV-29: the connection watchdog is an idle timeout (reset by every received chunk), not a deadline from
# accept: a slow but steady upload survives, a silent connection is dropped and logged without request data.
# MACLANG_IDLE_TIMEOUT_MS (milliseconds) exists for this test; the default is 30000.
export MACLANG_IDLE_TIMEOUT_MS=500
start_server "$work/idle.log"
idle_pid=$started_pid
unset MACLANG_IDLE_TIMEOUT_MS
res=$(python3 -I - "$port" <<'PY'
import socket, sys, time
port = int(sys.argv[1])
# 1) a trickle: 1 byte every 70 ms for ~2 s in total (4x the idle timeout) still gets its answer
body = b'{"q":"Bonjour tout le monde, comment allez-vous aujourd hui"}'
head = b"POST /detect HTTP/1.1\r\nHost: x\r\nContent-Type: application/json\r\nContent-Length: %d\r\n\r\n" % len(body)
s = socket.create_connection(("127.0.0.1", port), timeout=10)
t0 = time.time()
for i in range(len(head + body)):
    s.sendall((head + body)[i:i + 1])
    time.sleep(0.04)
elapsed = time.time() - t0
reply = b""
while True:
    chunk = s.recv(65536)
    if not chunk:
        break
    reply += chunk
print("trickle", elapsed > 1.5, reply.split(b"\r\n")[0].decode())
s.close()
# 2) silence after a partial request line: dropped after ~0.5 s
s = socket.create_connection(("127.0.0.1", port), timeout=10)
s.sendall(b"POST /sekrit-path-xyz HTTP/1.1\r\nHost: x\r\n")
t0 = time.time()
data = s.recv(65536)
print("idle", data == b"", 0.3 < time.time() - t0 < 3)
s.close()
PY
)
expect_eq "I-SRV-29 trickle survives" "$(sed -n 1p <<<"$res")" "trickle True HTTP/1.1 200 OK"
expect_eq "I-SRV-29 idle connection dropped" "$(sed -n 2p <<<"$res")" "idle True True"
grep -q -- '? -> dropped (idle)' "$work/idle.log" || fail "I-SRV-29 drop not logged: $(cat "$work/idle.log")"
if grep -q 'sekrit-path-xyz' "$work/idle.log"; then fail "I-SRV-29 log leaked request data"; fi
expect_eq "I-SRV-29 one drop logged" "$(grep -c 'dropped (idle)' "$work/idle.log")" 1
kill -TERM "$idle_pid"; wait "$idle_pid" 2>/dev/null || true

# I-SRV-31 (timed part): with the mock spreading its delay over its pieces, the first delta arrives long before
# [DONE]; --generate-timeout bounds a stream before (504 JSON) and after its first delta (timeout event);
# a client that goes away is logged as dropped
export MACLANG_MOCK_DELAY_MS=3000   # "hi": 2 pieces, 1500 ms each; 11 pieces: 272 ms each
server_args="--generate-timeout 1"
start_server "$work/stream-timing.log"
st_pid=$started_pid
server_args=""
unset MACLANG_MOCK_DELAY_MS
r=$(chatreq -d '{"messages":[{"role":"user","content":"hi"}],"stream":true}' "$chat")
expect_eq "I-SRV-31 timeout before output" "$(status_of "$r") $(json_get 'd["code"]' <<<"$(body_of "$r")")" "504 timeout"
streamreq -d '{"messages":[{"role":"user","content":"a b c d e f g h i j"}],"stream":true}' "$chat" | sse_events >"$work/s31t.json"
expect_eq "I-SRV-31 timeout after output" "$(json_get '[json.loads(d[-1]["data"])["code"], any(e["data"] == "[DONE]" for e in d), len(d) >= 3]' <"$work/s31t.json")" "['timeout', False, True]"
grep -q 'POST /v1/chat/completions -> 200 stream timeout' "$work/stream-timing.log" || fail "I-SRV-31 timeout log line: $(cat "$work/stream-timing.log")"
kill -TERM "$st_pid"; wait "$st_pid" 2>/dev/null || true
export MACLANG_MOCK_DELAY_MS=1500
start_server "$work/stream-spread.log"
ss_pid=$started_pid
unset MACLANG_MOCK_DELAY_MS
streamreq -d '{"messages":[{"role":"user","content":"a b c d e"}],"stream":true}' "$chat" | sse_events >"$work/s31s.json"
spread=$(json_get 'd[-1]["ms"] - next(e["ms"] for e in d if e["data"] != "[DONE]" and json.loads(e["data"])["choices"] and json.loads(e["data"])["choices"][0]["delta"].get("content"))' <"$work/s31s.json")
(( spread >= 500 )) || fail "I-SRV-31 first delta only ${spread}ms before [DONE]: $(cat "$work/s31s.json")"
# a client that stops reading: curl gives up after 0.5 s of a 1.5 s stream
curl -sN --max-time 0.5 -o /dev/null -H 'Content-Type: application/json' -d '{"messages":[{"role":"user","content":"a b c d e"}],"stream":true}' "$chat" || true
for _ in $(seq 1 40); do grep -q 'POST /v1/chat/completions -> 200 stream dropped' "$work/stream-spread.log" && break; sleep 0.1; done
grep -q 'POST /v1/chat/completions -> 200 stream dropped' "$work/stream-spread.log" || fail "I-SRV-31 dropped client not logged: $(cat "$work/stream-spread.log")"
kill -TERM "$ss_pid"; wait "$ss_pid" 2>/dev/null || true
echo "I-SRV-31 first delta ${spread}ms before [DONE]"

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
set +e; MACLANG_ENGINE=mock "$bin" serve --port $port --max-audio-mib 0 2>/dev/null; rc=$?; set -e
expect_eq "bad --max-audio-mib exit" "$rc" 64
for bad in 0 -1 abc 86401; do
  set +e; MACLANG_ENGINE=mock "$bin" serve --port $port --generate-timeout "$bad" 2>/dev/null; rc=$?; set -e
  expect_eq "bad --generate-timeout $bad exit" "$rc" 64
  set +e; MACLANG_ENGINE=mock "$bin" serve --port $port --transcribe-timeout "$bad" 2>/dev/null; rc=$?; set -e
  expect_eq "bad --transcribe-timeout $bad exit" "$rc" 64
done

listening && fail "port still bound at the end"
echo "ok: serve contract"
