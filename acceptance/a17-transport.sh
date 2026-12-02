#!/bin/sh
# A17 — the transport limits an unauthenticated caller meets (2026-11-21 audit).
#
#   a17a  a caller body over 16 MiB is refused on the declared length, before any
#         byte is buffered, and the process's memory does not move
#   a17e  the 8.18 MiB body the old 8 MiB cap refused reaches the leg again
#   a17b  a half-sent request is refused at the 30 s read timeout instead of held
#   a17c  every JSON read carries no-store and nosniff
#   a17d  a HEAD answers the headers and no body
#
# The first two are what stop an anonymous caller from turning the container's
# 512M budget into an OOM kill, or from holding a connection open for ever.
set -u
ACC_DIR=$(cd "$(dirname "$0")" && pwd)
. "$ACC_DIR/lib.sh"

gw_stop; stub_kill leg-a 18091
stub leg-a 18091 ok
write_config "leg-a|http://127.0.0.1:18091/v1|key-leg-a|"
gw_start

gw_pid() { pgrep -f -- "--config $GW_CFG" | head -n 1; }
rss_kb() { ps -o rss= -p "$1" 2>/dev/null | tr -d ' '; }

echo
echo "=== A17a: a body over the cap is a 413 on the declared length"
pid=$(gw_pid)
before=$(rss_kb "$pid")
# 18 MiB: the smallest round size over the 16 MiB cap, so this is the boundary the
# framing check is proved on. What matters is that the declared Content-Length is
# checked before a byte of it is read, not the size itself.
head -c 18874368 /dev/zero | tr '\0' 'x' >"$RUN/a17-big.bin"
assert_eq "A17a an 18 MiB login body is 413" \
  "$(curl -sS -o /dev/null -w '%{http_code}' --max-time 30 -X POST \
       -H 'Content-Type: application/json' --data-binary "@$RUN/a17-big.bin" \
       "$GW_URL/session/login")" "413"
# The read never happened, so the heap never grew by the body. 60 MB of slack is
# generous against an 18 MB body and narrow against the ~270 MB buffering it costs.
after=$(rss_kb "$pid")
grew=$(( after - before ))
assert_eq "A17a the process did not buffer the refused body" \
  "$([ "$grew" -lt 60000 ] && echo held || echo grew-"$grew"-kB)" "held"
rm -f "$RUN/a17-big.bin"
# The same route still answers a legal body, so the cap is a limit, not a wall.
printf '{"token":"%s"}' "$ADMIN_TOKEN_VALUE" >"$RUN/a17-small.json"
assert_eq "A17a a legal login body still answers 204" \
  "$(curl -sS -o /dev/null -w '%{http_code}' --max-time 5 -X POST \
       -H 'Content-Type: application/json' --data-binary "@$RUN/a17-small.json" \
       "$GW_URL/session/login")" "204"

echo
echo "=== A17b: a half-sent request is refused at the read timeout"
# The request line arrives, the headers never do. Before ReadTimeoutMs this held
# the connection and its buffers for as long as the client kept the socket open.
outcome=$(python3 - "$GW_HOST" "$GW_PORT" <<'PY'
import socket, sys, time
host, port = sys.argv[1], int(sys.argv[2])
s = socket.create_connection((host, port), timeout=5)
s.sendall(b"GET /healthz HTTP/1.1\r\nHost: forged\r\n")
s.settimeout(45)
start = time.time()
try:
    data = s.recv(4096)
except socket.timeout:
    print("held"); sys.exit(0)
elapsed = int(time.time() - start)
print("answered-%d" % elapsed if data else "closed-%d" % elapsed)
PY
)
case "$outcome" in
  answered-*|closed-*)
    pass "A17b the socket did not stay held"
    secs=$(printf '%s' "$outcome" | cut -d- -f2)
    assert_eq "A17b it was released inside the 30 s read timeout" \
      "$([ "$secs" -le 40 ] && echo in-time || echo late)" "in-time"
    ;;
  held) fail "A17b the socket did not stay held" "still held after 45 s" ;;
  *)    fail "A17b the socket did not stay held" "unusable probe [$outcome]" ;;
esac

echo
echo "=== A17c: every JSON read is no-store and nosniff"
for path in /healthz /admin/state /admin/config /admin/log /v1/models /metrics; do
  gate_gen "$RUN/a17-h.body" "$path" -H "$(admin_token_header)" >/dev/null
  assert_eq "A17c $path carries Cache-Control: no-store" \
    "$(gate_header "$RUN/a17-h.body.head" cache-control)" "no-store"
  assert_eq "A17c $path carries X-Content-Type-Options: nosniff" \
    "$(gate_header "$RUN/a17-h.body.head" x-content-type-options)" "nosniff"
done

echo
echo "=== A17d: a HEAD answers the headers and no body"
# curl --head writes the response headers into -o, so `wc -c` on that file
# measures headers, not body. Read the wire instead: one request, then count the
# bytes after the blank line. `Connection: close` makes the read end.
raw_probe() { # raw_probe <method> <path> [extra header line] -> raw response on stdout
  python3 - "$GW_HOST" "$GW_PORT" "$1" "$2" "${3:-}" <<'PY'
import socket, sys
host, port, method, path, extra = sys.argv[1], int(sys.argv[2]), sys.argv[3], sys.argv[4], sys.argv[5]
s = socket.create_connection((host, port), timeout=5)
req = "%s %s HTTP/1.1\r\nHost: probe\r\nConnection: close\r\n" % (method, path)
if extra:
    req += extra + "\r\n"
s.sendall((req + "\r\n").encode())
s.settimeout(5)
chunks = []
try:
    while True:
        data = s.recv(65536)
        if not data:
            break
        chunks.append(data)
except socket.timeout:
    pass
s.close()
sys.stdout.buffer.write(b"".join(chunks))
PY
}
raw_clen() { tr -d '\r' <"$1" | awk 'tolower($1)=="content-length:"{print $2; exit}'; }
raw_body_bytes() {
  python3 - "$1" <<'PY'
import sys
raw = open(sys.argv[1], "rb").read()
head, sep, body = raw.partition(b"\r\n\r\n")
print(len(body) if sep else -1)
PY
}

raw_probe GET /healthz >"$RUN/a17-get.raw"
raw_probe HEAD /healthz >"$RUN/a17-head.raw"
get_len=$(raw_clen "$RUN/a17-get.raw")
head_len=$(raw_clen "$RUN/a17-head.raw")
assert_ne "A17d the GET declares its own length" "$get_len" ""
assert_eq "A17d HEAD reports the length a GET would answer" "$head_len" "$get_len"
assert_eq "A17d HEAD /healthz returns no body" "$(raw_body_bytes "$RUN/a17-head.raw")" "0"
raw_probe HEAD /v1/models "$(admin_token_header)" >"$RUN/a17-models.raw"
assert_eq "A17d HEAD /v1/models returns no body" "$(raw_body_bytes "$RUN/a17-models.raw")" "0"
assert_ne "A17d HEAD /v1/models still declares its length" "$(raw_clen "$RUN/a17-models.raw")" ""

echo
echo "=== A17e: the body the old 8 MiB cap refused is served"
# The regression this case exists for: opencode grew a chat body to 8,581,130 bytes
# (8.18 MiB) and the 8 MiB cap answered a bare 413, so the caller saw "Provider
# request failed with HTTP 413" with no route and no log line (measured 2026-12-01,
# two of them in the Caddy access log). The same body has to reach the leg now.
python3 - "$RUN/a17-agent.json" <<'PY'
import json, sys
# 8,581,130 is the exact Content-Length the caller was refused on, so the case is
# the measurement and not an approximation of it. The content string is grown
# until the serialized body lands on that length; padding after the JSON would
# make it invalid, and padding anywhere else changes a different field.
target = 8_581_130
base = {"model": "leg-a", "stream": False,
        "messages": [{"role": "user", "content": ""}]}
fixed = len(json.dumps(base))
body = {"model": "leg-a", "stream": False,
        "messages": [{"role": "user", "content": "x" * (target - fixed)}]}
raw = json.dumps(body)
assert len(raw) == target, (len(raw), target)
with open(sys.argv[1], "w") as f:
    f.write(raw)
PY
assert_eq "A17e the case body is the length the caller was refused on" \
  "$(wc -c <"$RUN/a17-agent.json" | tr -d ' ')" "8581130"
# Written on the wire, not through curl: curl offers `100-continue` on a body this
# large and then reports the informational status as the answer, and it also hides
# a body that never got written as a bare `000` (main, 2026-12-02, two runs). The
# two facts this case is for are the status and the bytes the leg received, so the
# client here only writes the request and reports what came back.
post_out=$(python3 - "$GW_HOST" "$GW_PORT" "$RUN/a17-agent.json" <<'PY'
import socket, sys, time
host, port, path = sys.argv[1], int(sys.argv[2]), sys.argv[3]
body = open(path, "rb").read()
s = socket.create_connection((host, port), timeout=10)
req = ("POST /v1/chat/completions HTTP/1.1\r\n"
       "Host: probe\r\n"
       "Content-Type: application/json\r\n"
       "Content-Length: %d\r\n"
       "Connection: close\r\n\r\n" % len(body)).encode()
start = time.time()
s.sendall(req)
s.sendall(body)
s.settimeout(90)
chunks = []
try:
    while True:
        data = s.recv(65536)
        if not data:
            break
        chunks.append(data)
except socket.timeout:
    pass
s.close()
raw = b"".join(chunks)
head, sep, answer = raw.partition(b"\r\n\r\n")
code = head.split(b" ")[1].decode() if sep and head else "000"
open(sys.argv[3] + ".out", "wb").write(answer if sep else b"")
print("code=%s bytes=%d t=%.2f" % (code, len(answer) if sep else 0, time.time() - start))
PY
)
post_code=$(printf '%s' "$post_out" | sed -n 's/^code=\([0-9]*\).*/\1/p')
assert_eq "A17e an 8.18 MiB chat body reaches the leg" "$post_code" "200"
# The status alone passed while the answer never arrived, so the bytes the leg was
# handed are the assertion: an under-read here is the difference between "the body
# was forwarded" and "the stub answered before the gateway finished writing it".
assert_eq "A17e the leg received every byte of it" \
  "$(raw_body_bytes "$RUN/leg-a.req")" "8581130"
# A 413 here would have come from the transport, which is what has to be gone: the
# leg was dialled, so the body was read, parsed and forwarded.
assert_present "A17e the leg answered it" "$RUN/a17-agent.json.out" "choices"
[ "$post_code" = "200" ] || note "A17e probe: $post_out"
rm -f "$RUN/a17-agent.json" "$RUN/a17-agent.json.out"

kill_stubs
finish
