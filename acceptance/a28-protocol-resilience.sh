#!/bin/sh
# A28 — protocol resilience & runtime bounds (UP-01, UP-03, UP-05, UP-07, TR-03).
#
#   a28a  UP-01: timeouts.max_stream_bytes caps a runaway SSE stream cleanly
#   a28b  UP-05: 100 Continue + 200 OK succeeds; negative Content-Length fails
#         over cleanly; invalid hex chunk terminates cleanly; slow-body 401
#         fails over immediately without stalling on body
#   a28c  UP-07: SSE usage JSON & [DONE] split across TCP chunks parse cleanly
#   a28d  UP-03: keep-alive connection pool reuses 1 TCP socket across 2 requests
#   a28e  TR-03: SIGTERM with a hung upstream drains within ShutdownDrainMs and
#         exits 75 without hanging
set -u
ACC_DIR=$(cd "$(dirname "$0")" && pwd)
. "$ACC_DIR/lib.sh"

cat >"$RUN/proto_stub.py" <<'PY'
#!/usr/bin/env python3
import argparse
import json
import socket
import threading
import time

OK_JSON = json.dumps({
    "id": "chatcmpl-proto",
    "object": "chat.completion",
    "created": 1763136000,
    "model": "proto-model",
    "choices": [{
        "index": 0,
        "message": {"role": "assistant", "content": "PROTO-OK"},
        "finish_reason": "stop",
    }],
    "usage": {"prompt_tokens": 11, "completion_tokens": 7, "total_tokens": 18},
}).encode()


def append_line(path, text):
    if not path:
        return
    with open(path, "a") as fh:
        fh.write(text + "\n")


def read_request(conn, buf=b""):
    while b"\r\n\r\n" not in buf:
        chunk = conn.recv(65536)
        if not chunk:
            return None, None, b""
        buf += chunk
    head, _, rest = buf.partition(b"\r\n\r\n")
    cl = 0
    for line in head.split(b"\r\n")[1:]:
        if b":" in line:
            k, v = line.split(b":", 1)
            if k.strip().lower() == b"content-length":
                try:
                    cl = int(v.strip())
                except ValueError:
                    cl = 0
    while len(rest) < cl:
        chunk = conn.recv(65536)
        if not chunk:
            break
        rest += chunk
    return head, rest[:cl], rest[cl:]


def handle(conn, addr, opts):
    try:
        conn.settimeout(15.0)
        mode = opts.mode

        if mode == "keepalive-ok":
            buf = b""
            logged_conn = False
            while True:
                head, _, buf = read_request(conn, buf)
                if head is None:
                    break
                if not logged_conn:
                    append_line(opts.conn_file, "%s:%d" % addr[:2])
                    logged_conn = True
                append_line(opts.req_file, "req")
                resp = (
                    b"HTTP/1.1 200 OK\r\n"
                    b"Content-Type: application/json\r\n"
                    b"Content-Length: " + str(len(OK_JSON)).encode() + b"\r\n"
                    b"Connection: keep-alive\r\n\r\n" + OK_JSON
                )
                conn.sendall(resp)
            return

        head, _, _ = read_request(conn)
        if head is None:
            return
        append_line(opts.conn_file, "%s:%d" % addr[:2])
        append_line(opts.req_file, "req")

        if mode == "runaway-sse":
            conn.sendall(
                b"HTTP/1.1 200 OK\r\n"
                b"Content-Type: text/event-stream\r\n"
                b"Cache-Control: no-cache\r\n"
                b"Connection: close\r\n\r\n"
            )
            chunk = (
                'data: {"id":"run","object":"chat.completion.chunk",'
                '"choices":[{"index":0,"delta":{"content":"' + ("x" * 4000) + '"}}]}\n\n'
            ).encode()
            for _ in range(30):
                conn.sendall(chunk)
                time.sleep(0.005)
        elif mode == "100-continue":
            conn.sendall(b"HTTP/1.1 100 Continue\r\n\r\n")
            time.sleep(0.02)
            conn.sendall(
                b"HTTP/1.1 200 OK\r\n"
                b"Content-Type: application/json\r\n"
                b"Content-Length: " + str(len(OK_JSON)).encode() + b"\r\n"
                b"Connection: close\r\n\r\n" + OK_JSON
            )
        elif mode == "neg-cl":
            conn.sendall(
                b"HTTP/1.1 200 OK\r\n"
                b"Content-Type: application/json\r\n"
                b"Content-Length: -5\r\n"
                b"Connection: close\r\n\r\nhello"
            )
        elif mode == "bad-chunk":
            conn.sendall(
                b"HTTP/1.1 200 OK\r\n"
                b"Content-Type: application/json\r\n"
                b"Transfer-Encoding: chunked\r\n"
                b"Connection: close\r\n\r\n"
                b"-4\r\nhello\r\n0\r\n\r\n"
            )
        elif mode == "slow-401":
            conn.sendall(
                b"HTTP/1.1 401 Unauthorized\r\n"
                b"Content-Type: application/json\r\n"
                b"Content-Length: 4096\r\n"
                b"Connection: close\r\n\r\n"
            )
            time.sleep(15.0)
        elif mode == "split-sse-usage":
            conn.sendall(
                b"HTTP/1.1 200 OK\r\n"
                b"Content-Type: text/event-stream\r\n"
                b"Cache-Control: no-cache\r\n"
                b"Connection: close\r\n\r\n"
                b'data: {"id":"sp","object":"chat.completion.chunk","choices":[{"index":0,"delta":{"role":"assistant","content":"hi"}}]}\n\n'
                b'data: {"id":"sp","object":"chat.completion.chunk","choices":[],"usage":{"prompt_'
            )
            time.sleep(0.05)
            conn.sendall(
                b'tokens":123,"completion_tokens":45,"total_tokens":168}}\n\n'
                b'data: [DO'
            )
            time.sleep(0.05)
            conn.sendall(b"NE]\n\n")
    except (OSError, BrokenPipeError, ConnectionResetError):
        pass
    finally:
        try:
            conn.close()
        except OSError:
            pass


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", type=int, required=True)
    ap.add_argument("--mode", required=True)
    ap.add_argument("--conn-file", default="")
    ap.add_argument("--req-file", default="")
    opts = ap.parse_args()
    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind(("127.0.0.1", opts.port))
    srv.listen(64)
    while True:
        conn, addr = srv.accept()
        t = threading.Thread(target=handle, args=(conn, addr, opts))
        t.daemon = True
        t.start()


if __name__ == "__main__":
    main()
PY

pstub() { # pstub <label> <port-alias> <mode>
  _ps_label=$1; _ps_port=$(port_of "$2"); _ps_mode=$3
  : >"$RUN/$_ps_label.conns"
  : >"$RUN/$_ps_label.reqs"
  ( python3 "$RUN/proto_stub.py" --port "$_ps_port" --mode "$_ps_mode" \
      --conn-file "$RUN/$_ps_label.conns" --req-file "$RUN/$_ps_label.reqs" \
      >>"$RUN/pstub-$_ps_label.log" 2>&1 &
    echo "$!" >>"$RUN/pids"
    echo "$!" >"$RUN/$_ps_label.pid" )
  wait_tcp "$_ps_port" 200 || { fail "pstub $_ps_label" "did not listen on $_ps_port"; return 1; }
  note "pstub $_ps_label mode=$_ps_mode port=$_ps_port"
}

jq -c --arg p "$SENTINEL_PROMPT" '.messages[0].content = $p | .stream = false' \
   "$ACC_DIR/fixtures/request-basic.json" >"$RUN/req-nonstream.json"
jq -c --arg p "$SENTINEL_PROMPT" '.messages[0].content = $p | .stream = true' \
   "$ACC_DIR/fixtures/request-basic.json" >"$RUN/req-stream.json"

echo
echo "=== A28a: UP-01 timeouts.max_stream_bytes caps a runaway SSE stream"
gw_stop; stub_kill runaway 18081
pstub runaway 18081 runaway-sse
write_config "leg-a|http://127.0.0.1:18081/v1|key-a|"
python3 - "$GW_CFG" <<'PY'
import json, sys
path = sys.argv[1]
cfg = json.load(open(path))
cfg["timeouts"] = {"max_stream_bytes": 65536}
json.dump(cfg, open(path, "w"), indent=2)
PY
chmod 600 "$GW_CFG"
gw_start
req a28-runaway "$RUN/req-stream.json"
assert_eq "A28a runaway SSE returns initial 200 before abort" "$(http_code a28-runaway)" "200"
assert_eq "A28a emits exactly one SSE error event" "$(sse_error_events "$RUN/a28-runaway.body")" "1"
assert_present "A28a SSE error event names mid_stream_abort" "$RUN/a28-runaway.body" "mid_stream_abort"
assert_present "A28a SSE error event names byte limit" "$RUN/a28-runaway.body" "exceeded byte limit"
assert_eq "A28a stream bytes delivered stayed capped" \
  "$([ "$(wc -c <"$RUN/a28-runaway.body" | tr -d ' ')" -lt 80000 ] && echo capped || echo over)" "capped"
assert_log "A28a request log records mid_stream_abort" '.failover_reason' 'mid_stream_abort'

echo
echo "=== A28b: UP-05 100 Continue, negative Content-Length, bad hex chunk, slow-body 401"
gw_stop; stub_kill p100 18081; stub_kill pneg 18082; stub_kill pbad 18083; stub_kill p401 18084; stub_kill pok 18085
pstub p100 18081 100-continue
write_config "leg-100|http://127.0.0.1:18081/v1|key-a|"
gw_start
req a28-100 "$RUN/req-nonstream.json"
assert_eq "A28b 100 Continue followed by 200 OK succeeds" "$(http_code a28-100)" "200"
assert_present "A28b 100 Continue delivers final JSON body" "$RUN/a28-100.body" "PROTO-OK"
assert_log "A28b 100 Continue records clean request" '.failover_reason' ''

gw_stop; stub_kill pneg 18082; stub_kill pok 18085
pstub pneg 18082 neg-cl
stub pok 18085 ok
write_config "leg-neg|http://127.0.0.1:18082/v1|key-a|" \
             "leg-ok|http://127.0.0.1:18085/v1|key-b|"
gw_start
req a28-neg-fo "$RUN/req-nonstream.json"
assert_eq "A28b negative Content-Length fails over to next leg (200)" "$(http_code a28-neg-fo)" "200"
assert_log "A28b negative Content-Length served by leg-ok" '.route' 'leg-ok'
assert_log "A28b negative Content-Length failover_from is leg-neg" '.failover_from' 'leg-neg'
assert_log "A28b negative Content-Length reason is upstream_5xx" '.failover_reason' 'upstream_5xx'

gw_stop; stub_kill pneg 18082
pstub pneg 18082 neg-cl
write_config "leg-neg|http://127.0.0.1:18082/v1|key-a|"
gw_start
req a28-neg-502 "$RUN/req-nonstream.json"
assert_eq "A28b negative Content-Length alone returns 502" "$(http_code a28-neg-502)" "502"
assert_log "A28b negative Content-Length alone logs upstream_5xx" '.failover_reason' 'upstream_5xx'

gw_stop; stub_kill pbad 18083
pstub pbad 18083 bad-chunk
write_config "leg-chunk|http://127.0.0.1:18083/v1|key-a|"
gw_start
req a28-badchunk "$RUN/req-nonstream.json"
assert_eq "A28b invalid hex chunk does not answer 200 (clean 504)" "$(http_code a28-badchunk)" "504"
assert_eq "A28b gateway remains healthy after invalid hex chunk" "$(open_code /healthz)" "200"

gw_stop; stub_kill p401 18084; stub_kill pok 18085
pstub p401 18084 slow-401
stub pok 18085 ok
write_config "leg-401|http://127.0.0.1:18084/v1|key-a|" \
             "leg-ok|http://127.0.0.1:18085/v1|key-b|"
gw_start
req a28-slow401 "$RUN/req-nonstream.json"
assert_eq "A28b slow-body 401 fails over cleanly (200)" "$(http_code a28-slow401)" "200"
assert_log "A28b slow-body 401 served by leg-ok" '.route' 'leg-ok'
assert_log "A28b slow-body 401 failover_reason is auth_401" '.failover_reason' 'auth_401'
assert_between "A28b slow-body 401 failed over immediately without stalling" "$(http_time a28-slow401)" 0 3

echo
echo "=== A28c: UP-07 split-packet SSE usage JSON and [DONE] parse accurately"
gw_stop; stub_kill psplit 18086
pstub psplit 18086 split-sse-usage
write_config "leg-split|http://127.0.0.1:18086/v1|key-a|"
gw_start
req a28-split "$RUN/req-stream.json"
assert_eq "A28c split-packet SSE returns 200" "$(http_code a28-split)" "200"
assert_eq "A28c split [DONE] emits zero SSE error events" "$(sse_error_events "$RUN/a28-split.body")" "0"
assert_eq "A28c split [DONE] reaches caller cleanly" "$(sse_done_count "$RUN/a28-split.body")" "1"
assert_log "A28c tokens_in parsed across mid-JSON TCP split" '.tokens_in' '123'
assert_log "A28c tokens_out parsed across mid-JSON TCP split" '.tokens_out' '45'
assert_log "A28c clean split stream has empty failover_reason" '.failover_reason' ''

echo
echo "=== A28d: UP-03 keep-alive connection reuse (2 requests -> 1 TCP connection)"
gw_stop; stub_kill pka 18087
pstub pka 18087 keepalive-ok
write_config "leg-ka|http://127.0.0.1:18087/v1|key-a|"
gw_start
req a28-ka1 "$RUN/req-nonstream.json"
req a28-ka2 "$RUN/req-nonstream.json"
assert_eq "A28d 1st keep-alive request is 200" "$(http_code a28-ka1)" "200"
assert_eq "A28d 2nd keep-alive request is 200" "$(http_code a28-ka2)" "200"
assert_eq "A28d stub handled 2 HTTP requests" "$(wc -l <"$RUN/pka.reqs" | tr -d ' ')" "2"
assert_eq "A28d gateway reused 1 TCP connection for both requests" "$(wc -l <"$RUN/pka.conns" | tr -d ' ')" "1"

echo
echo "=== A28e: TR-03 SIGTERM with hung upstream drains inside ShutdownDrainMs and exits 75"
gw_stop; stub_kill phung 18088
stub phung 18088 never --ttl 30
write_config "leg-hung|http://127.0.0.1:18088/v1|key-a|"
drain_port=$(free_port)
admin_token_write
admin_write_token_write
drain_out=$(python3 - "$GW_BIN" "$GW_CFG" "$drain_port" "$RUN/req-nonstream.json" \
    "$RUN/phung.count" "$RUN/a28-drain.stderr" "$(admin_token_path)" "$(admin_write_token_path)" <<'PY'
import os, signal, socket, subprocess, sys, threading, time

gw_bin, cfg_path, port_s, body_path, count_path, err_path, tok_path, wtok_path = sys.argv[1:9]
port = int(port_s)
env = dict(os.environ)
env["KORI_ADMIN_TOKEN_FILE"] = tok_path
env["KORI_ADMIN_WRITE_TOKEN_FILE"] = wtok_path

err_fh = open(err_path, "wb")
proc = subprocess.Popen(
    [gw_bin, "--config", cfg_path, "--port", port_s],
    stdout=err_fh, stderr=err_fh, env=env,
)
try:
    ready = False
    for _ in range(100):
        try:
            s = socket.create_connection(("127.0.0.1", port), timeout=0.3)
            s.sendall(b"GET /healthz HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n")
            if b"200" in s.recv(1024):
                s.close()
                ready = True
                break
            s.close()
        except OSError:
            time.sleep(0.05)
    if not ready:
        print("rc=-1 ms=0")
        sys.exit(0)

    body = open(body_path, "rb").read()
    def send_inflight():
        try:
            s = socket.create_connection(("127.0.0.1", port), timeout=15)
            req = (
                "POST /v1/chat/completions HTTP/1.1\r\n"
                "Host: 127.0.0.1\r\n"
                "Content-Type: application/json\r\n"
                "Content-Length: %d\r\n"
                "Connection: close\r\n\r\n" % len(body)
            ).encode()
            s.sendall(req + body)
            s.settimeout(12)
            while s.recv(4096):
                pass
            s.close()
        except OSError:
            pass

    t = threading.Thread(target=send_inflight)
    t.daemon = True
    t.start()

    dialled = False
    for _ in range(100):
        try:
            if os.path.getsize(count_path) > 0:
                dialled = True
                break
        except OSError:
            pass
        time.sleep(0.05)
    if not dialled:
        print("rc=-2 ms=0")
        sys.exit(0)

    t0 = time.monotonic()
    proc.send_signal(signal.SIGTERM)
    try:
        rc = proc.wait(timeout=12)
    except subprocess.TimeoutExpired:
        proc.kill()
        proc.wait()
        rc = -99
    elapsed_ms = int((time.monotonic() - t0) * 1000)
    print("rc=%d ms=%d" % (rc, elapsed_ms))
finally:
    if proc.poll() is None:
        proc.kill()
        proc.wait()
    err_fh.close()
PY
)
drain_rc=$(printf '%s' "$drain_out" | sed -n 's/^rc=\([-0-9]*\) .*/\1/p')
drain_ms=$(printf '%s' "$drain_out" | sed -n 's/.* ms=\([0-9]*\)$/\1/p')
assert_eq "A28e SIGTERM with hung upstream exits 75" "$drain_rc" "75"
assert_between "A28e SIGTERM drain completes inside ShutdownDrainMs ceiling" "$drain_ms" 4500 9000
assert_present "A28e stderr reports ShutdownDrainMs ceiling" \
  "$RUN/a28-drain.stderr" "still in flight at the 5000 ms ceiling"

kill_stubs
finish
