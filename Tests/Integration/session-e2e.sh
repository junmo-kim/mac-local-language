#!/usr/bin/env bash
# Real-engine end-to-end test through the login-session server. LOCAL ONLY (needs a GUI login
# session on this Mac; excluded from CI). Usage: session-e2e.sh <maclang-binary>
#
# The CLI here may run outside the GUI session (e.g. over SSH or an agent shell); the server it
# auto-starts runs inside the session via LaunchServices. Nothing here calls the Apple engine
# in-process. Everything is isolated: temp home, label kim.junmo.maclang.e2e, port 19091.
set -euo pipefail

bin=$(cd "$(dirname "${1:?usage: session-e2e.sh <binary>}")" && pwd)/$(basename "$1")
uid=$(id -u)
port=19091
base="http://127.0.0.1:$port"
export MACLANG_HOME MACLANG_LABEL=kim.junmo.maclang.e2e MACLANG_LAUNCH_AGENTS_DIR
MACLANG_HOME=$(mktemp -d)
MACLANG_LAUNCH_AGENTS_DIR="$MACLANG_HOME/agents"
unset MACLANG_ENGINE MACLANG_AUTOSTART MACLANG_MOCK_DELAY_MS
label=$MACLANG_LABEL
helper_pids=()

fail() { echo "FAIL: $*" >&2; exit 1; }
note() { echo "note: $*"; }
now_ms() { perl -MTime::HiRes=time -e 'printf "%d\n", time()*1000'; }
expect_eq() { [[ "$2" == "$3" ]] || fail "$1: expected [$3], got [$2]"; }
health() { curl -s --max-time 2 "$base/health"; }
health_field() { health | python3 -I -c 'import json,sys; print(json.load(sys.stdin)[sys.argv[1]])' "$1"; }
has_hangul() { python3 -I -c 'import re,sys; sys.exit(0 if re.search("[가-힣]", sys.stdin.read()) else 1)'; }
loaded() { launchctl print "gui/$uid/$label" >/dev/null 2>&1; }
wait_health() { for _ in $(seq 1 "${1:-150}"); do health >/dev/null 2>&1 && return 0; sleep 0.1; done; return 1; }
wait_port_free() { for _ in $(seq 1 100); do lsof -nP -iTCP:$port -sTCP:LISTEN >/dev/null 2>&1 || return 0; sleep 0.1; done; return 1; }

cleanup() {
  set +e
  for p in "${helper_pids[@]:-}"; do [[ -n "$p" ]] && kill "$p" 2>/dev/null; done
  "$bin" service uninstall >/dev/null 2>&1
  # Any server still running out of this test's bundle (e.g. started by auto-start).
  for p in $(pgrep -f "$MACLANG_HOME/MacLang.app" 2>/dev/null); do kill -TERM "$p" 2>/dev/null; done
  sleep 0.5
  [[ -d "$MACLANG_HOME" ]] && trash "$MACLANG_HOME" 2>/dev/null
}
trap cleanup EXIT

# --- preconditions ---------------------------------------------------------------------------
[[ "$(launchctl print "gui/$uid" 2>/dev/null | grep -c "$label")" == 0 ]] || fail "the e2e service $label is already loaded"
lsof -nP -iTCP:$port -sTCP:LISTEN >/dev/null 2>&1 && fail "port $port is busy"
# A previous test's connections can leave the port in TIME_WAIT (~30s); the server binds without
# SO_REUSEADDR, so wait until a plain bind works.
python3 -I - "$port" <<'PY' || fail "port $port cannot be bound"
import socket, sys, time
for _ in range(60):
    s = socket.socket()
    try:
        s.bind(("127.0.0.1", int(sys.argv[1]))); s.close(); sys.exit(0)
    except OSError:
        s.close(); time.sleep(1)
sys.exit(1)
PY
printf '{"host":"127.0.0.1","port":%d}' "$port" >"$MACLANG_HOME/config.json"
echo "session of this shell: $(launchctl managername)"

# --- speech checks (R-13..R-15), run against the auto-started server and again against the LaunchAgent one ---
wav_seconds() { python3 -I -c 'import sys,wave; w=wave.open(sys.argv[1]); print("%.3f" % (w.getnframes()/w.getframerate()))' "$1"; }
at_least() { python3 -I -c 'import sys; sys.exit(0 if float(sys.argv[1]) >= float(sys.argv[2]) else 1)' "$1" "$2"; }
speech_checks() {
  local tag=$1 start ms sec st
  # R-13: CLI speak. From a shell outside the GUI session this is the server route (auto-start).
  start=$(now_ms)
  set +e; "$bin" speak "오늘 저녁 일곱 시에 거실 불을 켜 드릴게요." --voice yuna --out "$MACLANG_HOME/r13.wav" 2>"$MACLANG_HOME/err"; rc=$?; set -e
  [[ $rc == 0 ]] || fail "R-13 ($tag) exit $rc: $(cat "$MACLANG_HOME/err")"
  ms=$(( $(now_ms) - start ))
  sec=$(wav_seconds "$MACLANG_HOME/r13.wav")
  at_least "$sec" 0.5 || fail "R-13 ($tag) audio only ${sec}s"
  (( ms < 10000 )) || fail "R-13 ($tag) took ${ms}ms (>= 10000ms)"
  [[ -n "${E2E_SAMPLE_DIR:-}" ]] && cp "$MACLANG_HOME/r13.wav" "$E2E_SAMPLE_DIR/sample-maclang.wav"
  echo "R-13 ok ($tag): ${sec}s of audio in ${ms}ms"
  r13_ms=$ms

  # R-14: xiaozhi-shaped request straight to the server.
  st=$(curl -s --max-time 15 -D "$MACLANG_HOME/hdr" -o "$MACLANG_HOME/r14.wav" -w '%{http_code}' -H 'Content-Type: application/json' -H 'Authorization: Bearer x' \
    -d '{"model":"yuna","input":"오늘 저녁 일곱 시에 거실 불을 켜 드릴게요.","voice":"yuna","response_format":"wav","speed":1.0}' "$base/v1/audio/speech")
  expect_eq "R-14 ($tag) status" "$st" 200
  tr -d '\r' <"$MACLANG_HOME/hdr" | grep -qi '^content-type: audio/wav$' || fail "R-14 ($tag) content-type: $(cat "$MACLANG_HOME/hdr")"
  sec=$(wav_seconds "$MACLANG_HOME/r14.wav")
  at_least "$sec" 0.5 || fail "R-14 ($tag) audio only ${sec}s"
  echo "R-14 ok ($tag): ${sec}s"
  # Observation only: how the real engine treats punctuation-only text after blanks.
  st=$(curl -s --max-time 15 -o "$MACLANG_HOME/r14p.out" -w '%{http_code}' -H 'Content-Type: application/json' -d '{"input":"   .","voice":"yuna"}' "$base/v1/audio/speech")
  if [[ $st == 200 ]]; then note "R-14 ($tag) '   .' -> 200, $(wav_seconds "$MACLANG_HOME/r14p.out")s of audio"
  else note "R-14 ($tag) '   .' -> $st $(tr -d '\n' <"$MACLANG_HOME/r14p.out" | head -c 200)"; fi

  # R-15: the Korean premium voice is installed and listed (locally and through the server).
  "$bin" voices --language ko --format json >"$MACLANG_HOME/r15.json"
  if grep -q 'com.apple.voice.premium.ko-KR.Yuna' "$MACLANG_HOME/r15.json"; then
    curl -s --max-time 5 "$base/voices?language=ko" | grep -q 'com.apple.voice.premium.ko-KR.Yuna' || fail "R-15 ($tag) GET /voices lacks the Yuna premium voice"
    echo "R-15 ok ($tag)"
  else
    note "R-15 ($tag) skipped: com.apple.voice.premium.ko-KR.Yuna is not installed ($(python3 -I -c 'import json,sys; print([v["id"] for v in json.load(sys.stdin)])' <"$MACLANG_HOME/r15.json"))"
  fi
}

# --- Phase 5: auto-started server ------------------------------------------------------------
# R-1: first call builds+signs the bundle, opens it in the GUI session and forwards the request.
# No --strategy: the engine must resolve the system's preferred strategy itself (E-STR).
strat=()
start=$(now_ms)
set +e; out=$("$bin" translate "The quick brown fox jumps over the lazy dog." --to ko 2>"$MACLANG_HOME/err"); rc=$?; set -e
[[ $rc == 0 ]] || fail "R-1 exit $rc: $(cat "$MACLANG_HOME/err")"
r1_ms=$(( $(now_ms) - start ))
echo "$out" | has_hangul || fail "R-1 no Hangul in output: $out"
codesign --verify --strict "$MACLANG_HOME/MacLang.app" || fail "R-1 bundle signature"
pid1=$(health_field pid)
expect_eq "R-1 session" "$(health_field session)" Aqua
expect_eq "R-1 label" "$(health_field label)" "$label"
# The catalog warm-up (~16 s) must not delay the first translation (it once took 18.5 s).
(( r1_ms < 10000 )) || fail "R-1 took ${r1_ms}ms (>= 10000ms): first translation waited on something"
echo "R-1 ok: ${r1_ms}ms -> $out"

# R-2: second call reuses the same server and is faster.
start=$(now_ms)
out2=$("$bin" translate "The quick brown fox jumps over the lazy dog." --to ko ${strat[@]+"${strat[@]}"})
r2_ms=$(( $(now_ms) - start ))
expect_eq "R-2 same pid" "$(health_field pid)" "$pid1"
echo "$out2" | has_hangul || fail "R-2 no Hangul"
(( r2_ms < r1_ms )) || fail "R-2 (${r2_ms}ms) not faster than R-1 (${r1_ms}ms)"
echo "R-2 ok: ${r2_ms}ms (pid $pid1 reused)"

# R-3: auto detection (ja, zh-Hans, and zh-Hant for the zh-TW question)
for pair in "今日はとても良い天気ですね。散歩に行きましょう。:ja" "我今天去商店买了一些苹果和香蕉，天气很好。:zh"; do
  text=${pair%:*}; want=${pair##*:}
  j=$("$bin" translate "$text" --from auto --to ko ${strat[@]+"${strat[@]}"} --format json)
  got=$(python3 -I -c 'import json,sys; print(json.load(sys.stdin)["detectedLanguage"]["language"])' <<<"$j")
  expect_eq "R-3 detected ($want)" "$got" "$want"
  python3 -I -c 'import json,sys; print(json.load(sys.stdin)["translatedText"])' <<<"$j" | has_hangul || fail "R-3 no Hangul for $want: $j"
done
trad="我今天去商店買了一些蘋果和香蕉，天氣很好。"
set +e; j=$("$bin" translate "$trad" --from auto --to ko ${strat[@]+"${strat[@]}"} --format json 2>"$MACLANG_HOME/err"); rc=$?; set -e
note "R-3 zh-TW (Traditional Chinese, --from auto --to ko): exit $rc; $( [[ $rc == 0 ]] && echo "$j" || tr '\n' ' ' <"$MACLANG_HOME/err")"
set +e; j=$("$bin" translate "$trad" --from zh-TW --to en ${strat[@]+"${strat[@]}"} --format json 2>"$MACLANG_HOME/err"); rc=$?; set -e
note "R-3 zh-TW explicit (--from zh-TW --to en): exit $rc; $( [[ $rc == 0 ]] && echo "$j" || tr '\n' ' ' <"$MACLANG_HOME/err")"
echo "R-3 ok"

# R-4: unsupported target
set +e; "$bin" translate "hello" --from en --to xx >/dev/null 2>"$MACLANG_HOME/err"; rc=$?; set -e
expect_eq "R-4 exit" "$rc" 69
echo "R-4 ok: $(tr '\n' ' ' <"$MACLANG_HOME/err")"

# R-5: language catalog for en
"$bin" languages --from en ${strat[@]+"${strat[@]}"} --format json | python3 -I -c 'import json,sys; d=json.load(sys.stdin); sys.exit(0 if d[0]["code"]=="en" and "ko" in d[0]["targets"] else 1)' \
  || fail "R-5 ko missing from en targets"
echo "R-5 ok"

transcribe_checks() {
  local tag=$1 start ms out st
  # R-16: speak a sentence, then recognize it. From a shell outside the GUI session both calls take the
  # server route, so this proves SpeechAnalyzer works inside the login-session server (B-3).
  "$bin" speak "오늘 저녁 일곱 시에 거실 불을 켜 드릴게요." --voice yuna --out "$MACLANG_HOME/r16.wav" 2>"$MACLANG_HOME/err" || fail "R-16 ($tag) speak: $(cat "$MACLANG_HOME/err")"
  start=$(now_ms)
  set +e; out=$("$bin" transcribe "$MACLANG_HOME/r16.wav" --language ko 2>"$MACLANG_HOME/err"); rc=$?; set -e
  [[ $rc == 0 ]] || fail "R-16 ($tag) exit $rc: $(cat "$MACLANG_HOME/err")"
  ms=$(( $(now_ms) - start ))
  [[ "$out" == *거실* && "$out" == *켜* ]] || fail "R-16 ($tag) transcript lacks 거실/켜: [$out]"
  (( ms < 10000 )) || fail "R-16 ($tag) took ${ms}ms (>= 10000ms)"
  echo "R-16 ok ($tag): [$out] in ${ms}ms"
  r16_ms=$ms
  # The OpenAI-style upload to the server gives the same words, and the json body is {"text": ...}.
  st=$(curl -s --max-time 15 -o "$MACLANG_HOME/r16.json" -w '%{http_code}' -F file=@"$MACLANG_HOME/r16.wav" -F model=whisper-1 -F language=ko "$base/v1/audio/transcriptions")
  expect_eq "R-16 ($tag) multipart status" "$st" 200
  python3 -I -c 'import json,sys; t=json.load(open(sys.argv[1]))["text"]; sys.exit(0 if "거실" in t and "켜" in t else 1)' "$MACLANG_HOME/r16.json" || fail "R-16 ($tag) multipart text: $(cat "$MACLANG_HOME/r16.json")"
  # The server unlinks an upload as soon as the decoder has opened it, so a compressed upload proves the real
  # decoder keeps reading from the open handle (AAC in m4a is decoded lazily, unlike wav).
  /usr/bin/afconvert -f m4af -d aac "$MACLANG_HOME/r16.wav" "$MACLANG_HOME/r16.m4a" 2>"$MACLANG_HOME/err" || fail "R-16 ($tag) afconvert: $(cat "$MACLANG_HOME/err")"
  st=$(curl -s --max-time 15 -o "$MACLANG_HOME/r16-m4a.json" -w '%{http_code}' -F file=@"$MACLANG_HOME/r16.m4a" -F model=whisper-1 -F language=ko "$base/v1/audio/transcriptions")
  expect_eq "R-16 ($tag) m4a multipart status" "$st" 200
  python3 -I -c 'import json,sys; t=json.load(open(sys.argv[1]))["text"]; sys.exit(0 if "거실" in t and "켜" in t else 1)' "$MACLANG_HOME/r16-m4a.json" || fail "R-16 ($tag) m4a text: $(cat "$MACLANG_HOME/r16-m4a.json")"
  echo "R-16 ok ($tag): m4a upload (unlinked after open) -> $(cat "$MACLANG_HOME/r16-m4a.json")"
  "$bin" transcribe --list-languages --format json >"$MACLANG_HOME/r16-langs.json" 2>"$MACLANG_HOME/err" || fail "R-16 ($tag) --list-languages: $(cat "$MACLANG_HOME/err")"
  grep -q '"ko-KR"' "$MACLANG_HOME/r16-langs.json" || fail "R-16 ($tag) ko-KR is not installed: $(cat "$MACLANG_HOME/r16-langs.json")"
  # Uploads leave nothing behind in the per-user temp directory the server writes to.
  local tmpdir; tmpdir=$(getconf DARWIN_USER_TEMP_DIR 2>/dev/null || true)
  if [[ -n "$tmpdir" && -d "$tmpdir" ]]; then
    [[ -z "$(find "$tmpdir" -maxdepth 1 -name 'maclang-*' 2>/dev/null)" ]] || fail "R-16 ($tag) uploads left in $tmpdir: $(ls "$tmpdir" | grep '^maclang-')"
  fi

  # R-17: a language whose model is not installed is not_installed (69) with a pointer, never the framework's
  # misleading "Audio format is not supported".
  if grep -q '"ja-JP"' <(python3 -I -c 'import json,sys; print(json.dumps(json.load(sys.stdin)["installed"]))' <"$MACLANG_HOME/r16-langs.json"); then
    note "R-17 ($tag) skipped: ja-JP is installed on this Mac"
  else
    set +e; "$bin" transcribe "$MACLANG_HOME/r16.wav" --language ja >/dev/null 2>"$MACLANG_HOME/err"; rc=$?; set -e
    expect_eq "R-17 ($tag) exit" "$rc" 69
    grep -q '(not_installed)' "$MACLANG_HOME/err" || fail "R-17 ($tag) stderr: $(cat "$MACLANG_HOME/err")"
    grep -q 'transcribe --list-languages' "$MACLANG_HOME/err" || fail "R-17 ($tag) fix: $(cat "$MACLANG_HOME/err")"
    grep -qi 'not supported' "$MACLANG_HOME/err" && fail "R-17 ($tag) leaked the framework's misleading text"
    echo "R-17 ok ($tag)"
  fi
}

generate_checks() {
  local tag=$1 start ms out st rc
  # R-18: a real on-device completion through the login-session server. The first generation after a cold
  # start loads the model (measured 44.9 s), so the budget is the CLI default of 120 s; the elapsed time is
  # recorded so a cold start can be told from a warm one.
  start=$(now_ms)
  set +e; out=$("$bin" generate "대한민국의 수도는 어디인가요? 한 단어로." --timeout 120 2>"$MACLANG_HOME/err"); rc=$?; set -e
  ms=$(( $(now_ms) - start ))
  [[ $rc == 0 ]] || fail "R-18 ($tag) exit $rc after ${ms}ms: $(cat "$MACLANG_HOME/err")"
  [[ "$out" == *서울* ]] || fail "R-18 ($tag) answer lacks 서울: [$out]"
  (( ms < 120000 )) || fail "R-18 ($tag) took ${ms}ms (>= 120000ms)"
  if (( ms >= 10000 )); then note "R-18 ($tag) cold start suspected: ${ms}ms"; else note "R-18 ($tag) warm: ${ms}ms"; fi
  echo "R-18 ok ($tag): [$out] in ${ms}ms"
  r18_ms="${r18_ms:-} ${ms}"

  # R-19: an OpenAI-shaped request (system + user) gets a 200 completion with text in it.
  start=$(now_ms)
  st=$(curl -s --max-time 120 -o "$MACLANG_HOME/r19.json" -w '%{http_code}' -H 'Content-Type: application/json' \
    -d '{"model":"gpt-4o","messages":[{"role":"system","content":"Answer in Korean in one short sentence."},{"role":"user","content":"What is the capital of South Korea?"}],"temperature":0.2,"max_tokens":100}' \
    "$base/v1/chat/completions")
  ms=$(( $(now_ms) - start ))
  expect_eq "R-19 ($tag) status" "$st" 200
  python3 -I -c 'import json,sys; d=json.load(open(sys.argv[1])); c=d["choices"][0]["message"]["content"]; sys.exit(0 if d["object"]=="chat.completion" and d["model"]=="apple-on-device" and d["choices"][0]["finish_reason"]=="stop" and c.strip() else 1)' "$MACLANG_HOME/r19.json" \
    || fail "R-19 ($tag) body: $(cat "$MACLANG_HOME/r19.json")"
  echo "R-19 ok ($tag) in ${ms}ms: $(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["choices"][0]["message"]["content"])' "$MACLANG_HOME/r19.json")"
  [[ "$(curl -s --max-time 5 "$base/v1/models")" == '{"object":"list","data":[{"id":"apple-on-device","object":"model","created":0,"owned_by":"apple"}]}' ]] || fail "R-19 ($tag) /v1/models"
}

# Server-sent events: the data of each event with the milliseconds since reading began (curl -N output on stdin).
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
# Milliseconds between the first and the last byte on stdin, after copying stdin to the file in $1.
byte_spread() { perl -MTime::HiRes=time -e 'open(my $o, ">", $ARGV[0]) or die; my $first; while (sysread(STDIN, my $b, 4096)) { $first //= time; print $o $b } printf "%d\n", defined $first ? (time-$first)*1000 : -1' "$1"; }

v03_checks() {
  local tag=$1 st spread rc
  # R-20: "stream": true through the real model. Deltas must arrive while the model is still writing: at
  # least three content events, Hangul text, and the first one at least 200 ms before [DONE] (three
  # sentences take about 1 s from the first snapshot to the last on a Mac mini M4).
  curl -sN --max-time 120 -D "$MACLANG_HOME/r20.hdr" -H 'Content-Type: application/json' \
    -d '{"model":"gpt-4o","messages":[{"role":"system","content":"Answer in Korean."},{"role":"user","content":"서울에 대해 세 문장으로 설명해 주세요."}],"stream":true,"temperature":0.2,"max_tokens":300}' \
    "$base/v1/chat/completions" | sse_events >"$MACLANG_HOME/r20.json"
  st=$(head -n 1 "$MACLANG_HOME/r20.hdr" | tr -d '\r')
  [[ "$st" == "HTTP/1.1 200 OK" ]] || fail "R-20 ($tag) status: $st $(cat "$MACLANG_HOME/r20.json")"
  grep -qi '^content-type: text/event-stream' "$MACLANG_HOME/r20.hdr" || fail "R-20 ($tag) content-type: $(cat "$MACLANG_HOME/r20.hdr")"
  python3 -I - "$MACLANG_HOME/r20.json" <<'PY' || fail "R-20 ($tag) stream: $(cat "$MACLANG_HOME/r20.json")"
import json, re, sys
events = json.load(open(sys.argv[1]))
assert events and events[-1]["data"] == "[DONE]", "no [DONE]"
chunks = [(e["ms"], json.loads(e["data"])) for e in events[:-1]]
content = [(ms, c["choices"][0]["delta"]["content"]) for ms, c in chunks if c["choices"] and c["choices"][0]["delta"].get("content")]
assert len(content) >= 3, f"only {len(content)} content events"
text = "".join(t for _, t in content)
assert re.search("[가-힣]", text), "no Hangul"
spread = events[-1]["ms"] - content[0][0]
assert spread >= 200, f"first delta only {spread} ms before [DONE]"
print(f"R-20 stream: {len(content)} deltas, first {spread} ms before [DONE]: {text[:60]}")
PY
  spread=$({ "$bin" generate "부산에 대해 세 문장으로 설명해 주세요." --stream --timeout 120 2>"$MACLANG_HOME/err"; echo $? >"$MACLANG_HOME/rc"; } | byte_spread "$MACLANG_HOME/r20-cli.txt")
  rc=$(cat "$MACLANG_HOME/rc")
  [[ $rc == 0 ]] || fail "R-20 ($tag) CLI --stream exit $rc: $(cat "$MACLANG_HOME/err")"
  has_hangul <"$MACLANG_HOME/r20-cli.txt" || fail "R-20 ($tag) CLI --stream output: $(cat "$MACLANG_HOME/r20-cli.txt")"
  (( spread >= 200 )) || fail "R-20 ($tag) CLI --stream printed everything at once (${spread}ms between first and last byte)"
  echo "R-20 ok ($tag): CLI --stream over ${spread}ms"

  # R-21: a json_schema answer parses and has the declared types; the CLI's --schema gives the same shape.
  st=$(curl -s --max-time 120 -o "$MACLANG_HOME/r21.json" -w '%{http_code}' -H 'Content-Type: application/json' \
    -d '{"messages":[{"role":"user","content":"What is the capital of South Korea and its population in millions?"}],"response_format":{"type":"json_schema","json_schema":{"name":"capital","strict":true,"schema":{"type":"object","properties":{"city":{"type":"string"},"population_millions":{"type":"number"}},"required":["city","population_millions"],"additionalProperties":false}}}}' \
    "$base/v1/chat/completions")
  expect_eq "R-21 ($tag) status" "$st" 200
  python3 -I -c 'import json,sys; c=json.loads(json.load(open(sys.argv[1]))["choices"][0]["message"]["content"]); ok=isinstance(c["city"], str) and c["city"].strip() and isinstance(c["population_millions"], (int, float)) and not isinstance(c["population_millions"], bool); print("R-21 content:", json.dumps(c, ensure_ascii=False)); sys.exit(0 if ok else 1)' "$MACLANG_HOME/r21.json" \
    || fail "R-21 ($tag) content: $(cat "$MACLANG_HOME/r21.json")"
  printf '%s' '{"type":"object","properties":{"city":{"type":"string"},"country":{"type":"string"}},"required":["city","country"]}' >"$MACLANG_HOME/r21.schema.json"
  "$bin" generate "Name the capital of Japan." --schema "$MACLANG_HOME/r21.schema.json" --timeout 120 >"$MACLANG_HOME/r21-cli.json" 2>"$MACLANG_HOME/err" || fail "R-21 ($tag) CLI --schema: $(cat "$MACLANG_HOME/err")"
  python3 -I -c 'import json,sys; c=json.load(open(sys.argv[1])); sys.exit(0 if isinstance(c["city"], str) and isinstance(c["country"], str) else 1)' "$MACLANG_HOME/r21-cli.json" \
    || fail "R-21 ($tag) CLI --schema output: $(cat "$MACLANG_HOME/r21-cli.json")"
  echo "R-21 ok ($tag): CLI --schema -> $(cat "$MACLANG_HOME/r21-cli.json")"

  # R-22: timestamps from the real recognizer: three spoken sentences give at least two segments whose
  # starts never go back, whose ends follow their starts and stay within the audio, and whose duration
  # matches the wav; srt and vtt come out of the same segments.
  "$bin" speak "오늘 저녁 일곱 시에 거실 불을 켜 드릴게요. 내일 아침 날씨는 맑고 기온은 영하 삼 도입니다. 다른 도움이 필요하면 말씀해 주세요." \
    --voice yuna --out "$MACLANG_HOME/r22.wav" 2>"$MACLANG_HOME/err" || fail "R-22 ($tag) speak: $(cat "$MACLANG_HOME/err")"
  "$bin" transcribe "$MACLANG_HOME/r22.wav" --language ko --format verbose_json >"$MACLANG_HOME/r22.json" 2>"$MACLANG_HOME/err" || fail "R-22 ($tag) verbose_json: $(cat "$MACLANG_HOME/err")"
  python3 -I - "$MACLANG_HOME/r22.json" "$(wav_seconds "$MACLANG_HOME/r22.wav")" <<'PY' || fail "R-22 ($tag) timestamps: $(cat "$MACLANG_HOME/r22.json")"
import json, sys
d = json.load(open(sys.argv[1])); wav = float(sys.argv[2]); seg = d["segments"]
assert list(d) == ["task", "language", "duration", "text", "segments"], list(d)
assert d["task"] == "transcribe" and d["language"] == "korean", (d["task"], d["language"])
assert abs(d["duration"] - wav) < 0.05, f"duration {d['duration']} vs wav {wav}"
assert len(seg) >= 2, f"{len(seg)} segment(s)"
assert [s["id"] for s in seg] == list(range(len(seg)))
for a, b in zip(seg, seg[1:]):
    assert b["start"] >= a["start"] and b["start"] >= a["end"] - 1e-9, (a, b)
for s in seg:
    assert 0 <= s["start"] <= s["end"] <= d["duration"] + 0.001, s
    assert s["text"].strip(), s
assert "거실" in d["text"], d["text"]
print("R-22 segments:", [(s["start"], s["end"], s["text"]) for s in seg])
PY
  st=$(curl -s --max-time 30 -o "$MACLANG_HOME/r22.srt" -w '%{http_code}' -F file=@"$MACLANG_HOME/r22.wav" -F model=whisper-1 -F language=ko -F response_format=srt "$base/v1/audio/transcriptions")
  expect_eq "R-22 ($tag) srt status" "$st" 200
  python3 -I -c 'import re,sys; t=open(sys.argv[1]).read(); sys.exit(0 if re.match(r"1\n\d\d:\d\d:\d\d,\d{3} --> \d\d:\d\d:\d\d,\d{3}\n.+\n\n2\n", t) else 1)' "$MACLANG_HOME/r22.srt" \
    || fail "R-22 ($tag) srt: $(head -6 "$MACLANG_HOME/r22.srt")"
  st=$(curl -s --max-time 30 -o "$MACLANG_HOME/r22.vtt" -w '%{http_code}' -F file=@"$MACLANG_HOME/r22.wav" -F language=ko -F response_format=vtt "$base/v1/audio/transcriptions")
  expect_eq "R-22 ($tag) vtt status" "$st" 200
  expect_eq "R-22 ($tag) vtt header" "$(head -n 1 "$MACLANG_HOME/r22.vtt")" WEBVTT
  echo "R-22 ok ($tag): $(grep -c -- '-->' "$MACLANG_HOME/r22.srt") srt cues"
}

speech_checks "auto-started server"
transcribe_checks "auto-started server"
generate_checks "auto-started server"
v03_checks "auto-started server"

# R-6: strategy (expected: low-latency not installed -> 69 not_installed; record what the OS does)
set +e; "$bin" translate "hello" --from en --to ko --strategy low-latency >"$MACLANG_HOME/r6.out" 2>"$MACLANG_HOME/err"; rc=$?; set -e
if [[ $rc == 69 ]] && grep -q 'not_installed' "$MACLANG_HOME/err"; then
  echo "R-6 ok: exit 69 not_installed ($(tr '\n' ' ' <"$MACLANG_HOME/err"))"
elif [[ $rc == 0 ]]; then
  echo "R-6 observed: exit 0 (low-latency IS installed): $(cat "$MACLANG_HOME/r6.out")"
else
  fail "R-6 unexpected exit $rc: $(cat "$MACLANG_HOME/err")"
fi

# install-over-running: `service install` with an auto-started (non-agent) server running and a changed executable.
# The server must be stopped BEFORE the bundle is rebuilt, and /health must then show the new bundle.
cp -p "$bin" "$MACLANG_HOME/maclang-copy"
touch "$MACLANG_HOME/maclang-copy"
copy_mtime=$(stat -f %m "$MACLANG_HOME/maclang-copy")
health >/dev/null 2>&1 || fail "install-over-running precondition: auto-started server not running"
"$MACLANG_HOME/maclang-copy" service install --port $port >/dev/null 2>"$MACLANG_HOME/install.err" \
  || fail "install-over-running install over a running auto-started server failed: $(cat "$MACLANG_HOME/install.err")"
wait_health 50 || fail "install-over-running health after install"
real() { python3 -I -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$1"; }
expect_eq "install-over-running executable" "$(real "$(health_field executable)")" "$(real "$MACLANG_HOME/MacLang.app/Contents/MacOS/maclang")"
python3 -I -c 'import json,sys; d=json.load(open(sys.argv[1])); sys.exit(0 if d["mtime"]==int(sys.argv[2]) else 1)' "$MACLANG_HOME/bundle-stamp" "$copy_mtime" \
  || fail "install-over-running bundle was not rebuilt from the changed executable"
grep -q 'launchd-managed' "$MACLANG_HOME/logs/server.log" || fail "install-over-running agent-run server does not see XPC_SERVICE_NAME == label"
"$bin" service uninstall >/dev/null || fail "install-over-running uninstall"
wait_port_free || fail "install-over-running port after uninstall"
echo "install-over-running ok"

# R-11: detect needs no server (and no autostart)
"$bin" service stop >/dev/null || fail "stop before R-11"
wait_port_free || fail "R-11 server still up"
expect_eq "R-11 detect" "$(MACLANG_AUTOSTART=0 "$bin" detect "안녕하세요")" ko
echo "R-11 ok"

# --- Phase 6: LaunchAgent service ------------------------------------------------------------
# R-7: install from a non-GUI shell goes through the bootstrap-request handshake with the app.
"$bin" service install --port $port >"$MACLANG_HOME/install.out" 2>"$MACLANG_HOME/install.err" \
  || fail "R-7 install failed: $(cat "$MACLANG_HOME/install.err")"
print_out=$(launchctl print "gui/$uid/$label")
grep -q 'state = running' <<<"$print_out" || fail "R-7 agent not running"
wait_health 50 || fail "R-7 health"
expect_eq "R-7 session" "$(health_field session)" Aqua
"$bin" service status --format json | python3 -I -c 'import json,sys; d=json.load(sys.stdin); sys.exit(0 if d["loaded"] is True and d["installed"] is True and d["server"]["reachable"] is True else 1)' \
  || fail "R-7 status"
[[ -f "$MACLANG_LAUNCH_AGENTS_DIR/$label.plist" ]] || fail "R-7 plist missing"
[[ ! -e "$MACLANG_HOME/bootstrap-request" && ! -e "$MACLANG_HOME/bootstrap-result" ]] || fail "R-7 handshake files left behind"
echo "R-7 ok (pid $(health_field pid))"

# R-13..R-22 again, now against the server launchd started itself.
speech_checks "LaunchAgent server"
transcribe_checks "LaunchAgent server"
generate_checks "LaunchAgent server"
v03_checks "LaunchAgent server"

# install-validation: an install that fails validation (new port held by another program) changes nothing.
pid_before=$(health_field pid)
python3 -I -m http.server 19092 --bind 127.0.0.1 >/dev/null 2>&1 &
py2=$!; helper_pids+=("$py2")
for _ in $(seq 1 50); do lsof -nP -iTCP:19092 -sTCP:LISTEN >/dev/null 2>&1 && break; sleep 0.1; done
set +e; "$bin" service install --port 19092 >/dev/null 2>"$MACLANG_HOME/err"; rc=$?; set -e
expect_eq "install-validation exit" "$rc" 75
grep -q 'in use by another program' "$MACLANG_HOME/err" || fail "install-validation message: $(cat "$MACLANG_HOME/err")"
loaded || fail "install-validation the original agent is no longer loaded"
expect_eq "install-validation same pid on 19091" "$(health_field pid)" "$pid_before"
grep -q '"port":19091' "$MACLANG_HOME/config.json" || grep -q '"port" *: *19091' "$MACLANG_HOME/config.json" || fail "install-validation config changed: $(cat "$MACLANG_HOME/config.json")"
kill "$py2" 2>/dev/null || true; wait "$py2" 2>/dev/null || true
echo "install-validation ok (agent untouched, pid $pid_before)"

# R-8: stop is a clean exit, so KeepAlive(SuccessfulExit=false) must not restart it; start kickstarts.
"$bin" service stop >/dev/null || fail "R-8 stop"
wait_port_free || fail "R-8 port still bound"
sleep 12
launchctl print "gui/$uid/$label" >"$MACLANG_HOME/print.out" 2>&1
grep -q 'state = not running' "$MACLANG_HOME/print.out" || fail "R-8 restarted after stop: $(grep 'state =' "$MACLANG_HOME/print.out" | head -1)"
grep -q 'last exit code = 0' "$MACLANG_HOME/print.out" || fail "R-8 last exit code: $(grep 'last exit code' "$MACLANG_HOME/print.out")"
health >/dev/null 2>&1 && fail "R-8 server came back"
# autostart-under-launchd: with the agent loaded, a CLI call that finds no server restarts it UNDER launchd.
out=$("$bin" translate "hello" --from en --to ko) || fail "autostart-under-launchd translate after stop"
launchctl print "gui/$uid/$label" >"$MACLANG_HOME/print.out" 2>&1
grep -q 'state = running' "$MACLANG_HOME/print.out" || fail "autostart-under-launchd agent not running after CLI auto-start"
launchd_pid=$(grep -E '^\s+pid = ' "$MACLANG_HOME/print.out" | head -1 | sed 's/.*= //')
expect_eq "autostart-under-launchd health pid == launchd pid" "$(health_field pid)" "$launchd_pid"
echo "autostart-under-launchd ok (pid $launchd_pid under launchd)"
"$bin" service start >/dev/null || fail "R-8 start"
wait_health 150 || fail "R-8 health after start"
echo "R-8 ok"

# R-9: a crash is restarted by launchd (ThrottleInterval 10s)
old=$(health_field pid)
kill -9 "$old"
new=""
for _ in $(seq 1 200); do
  new=$(health_field pid 2>/dev/null || true)
  [[ -n "$new" && "$new" != "$old" ]] && break
  sleep 0.1
done
[[ -n "$new" && "$new" != "$old" ]] || fail "R-9 no restart within 20s"
echo "R-9 ok ($old -> $new)"

# R-10: uninstall unloads, moves the plist to the Trash and frees the port
"$bin" service uninstall >/dev/null || fail "R-10 uninstall"
if launchctl print "gui/$uid/$label" >"$MACLANG_HOME/print.out" 2>&1; then fail "R-10 still loaded"; fi
grep -q 'Could not find service' "$MACLANG_HOME/print.out" || fail "R-10 print: $(head -1 "$MACLANG_HOME/print.out")"
[[ ! -e "$MACLANG_LAUNCH_AGENTS_DIR/$label.plist" ]] || fail "R-10 plist still in place"
wait_port_free || fail "R-10 port still bound"
echo "R-10 ok (trash holds: $(ls "$HOME/.Trash" 2>/dev/null | grep -c "$label") item(s) matching the label)"

# R-12: stop refuses to kill anything that is not this install's own server
cat >"$MACLANG_HOME/fake.py" <<PY
import http.server, json, os, sys
claimed = sys.argv[1]
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        body = json.dumps({"status": "ok", "version": "0.1.0", "pid": os.getpid(), "session": "Aqua",
                           "engine": "fake", "label": "fake", "executable": claimed}).encode()
        self.send_response(200); self.send_header("Content-Length", str(len(body))); self.end_headers(); self.wfile.write(body)
    def log_message(self, *a): pass
http.server.HTTPServer(("127.0.0.1", $port), H).serve_forever()
PY
bundle_exe="$MACLANG_HOME/MacLang.app/Contents/MacOS/maclang"
for claimed in /usr/bin/python3 "$bundle_exe"; do
  python3 -I "$MACLANG_HOME/fake.py" "$claimed" >/dev/null 2>&1 &
  fake=$!; helper_pids+=("$fake")
  wait_health 50 || fail "R-12 fake server did not start"
  set +e; "$bin" service stop >/dev/null 2>"$MACLANG_HOME/err"; rc=$?; set -e
  expect_eq "R-12 exit (claims $claimed)" "$rc" 1
  kill -0 "$fake" 2>/dev/null || fail "R-12 the fake server was killed (claims $claimed)"
  kill "$fake"; wait "$fake" 2>/dev/null || true
  wait_port_free || fail "R-12 port"
done
echo "R-12 ok"

cleanup
set +e
[[ "$(launchctl print "gui/$uid" 2>/dev/null | grep -c 'maclang.e2e')" == 0 ]] || fail "launchd still lists maclang.e2e"
[[ -z "$(pgrep -f 'maclang.e2e')" ]] || fail "maclang.e2e process still running"
set -e
echo "timings: R-1 ${r1_ms}ms, R-2 ${r2_ms}ms, last R-13 ${r13_ms}ms, last R-16 ${r16_ms}ms, R-18 (first, second)${r18_ms}ms"
echo "ok: session e2e"
