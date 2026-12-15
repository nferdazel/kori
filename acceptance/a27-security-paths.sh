#!/bin/sh
# A27 — security paths (TR-01 raw target validation, AU-01 internal /v1/* bearer
# gate, AU-02 per-IP bearer rate limit, AU-03 single-response guard in handleStatic,
# AU-04 logout-all & write-token-only deployment, AU-06 spend/RPM guard circuit
# breaker + /metrics transport counters, FE-01 CSP & security headers).
#
#   a27a  malformed raw request targets (%2f, //host, %00, .., \) answer 400
#   a27b  normal routes and percent-encoded queries keep working with /v1/* open
#   a27c  KORI_API_TOKEN_FILE set gates /v1/* before method checks
#   a27d  KORI_API_TOKEN_FILE pointing at a missing or empty file fails closed
#   a27e  gated static page denial answers once with no duplicate respond
#   a27f  security headers & strict CSP on /login.html, /healthz, and /v1/models (FE-01)
#   a27g  POST /session/logout-all clears all sessions & write-only opens /admin/state (AU-04)
#   a27h  per-IP bearer rate limiting blocks abusive IP before compare (AU-02)
#   a27i  guard RPM circuit breaker returns 429 budget_exceeded & /metrics counters (AU-06)
set -u
ACC_DIR=$(cd "$(dirname "$0")" && pwd)
. "$ACC_DIR/lib.sh"

raw_req() { # raw_req <method> <raw-target> <out-file> [extra header] -> http code
  python3 - "$GW_HOST" "$GW_PORT" "$1" "$2" "$3" "${4:-}" <<'PY'
import socket, sys
host, port, method, target, out_path, extra = (
    sys.argv[1], int(sys.argv[2]), sys.argv[3], sys.argv[4], sys.argv[5], sys.argv[6]
)
s = socket.create_connection((host, port), timeout=5)
req = "%s %s HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n" % (method, target)
if method == "POST":
    req += "Content-Length: 0\r\n"
if extra:
    req += extra + "\r\n"
s.sendall((req + "\r\n").encode("latin1"))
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
raw = b"".join(chunks)
head, sep, body = raw.partition(b"\r\n\r\n")
open(out_path + ".head", "wb").write(head)
open(out_path, "wb").write(body if sep else b"")
parts = head.split(b"\r\n", 1)[0].split(b" ") if head else []
print(parts[1].decode("ascii", "replace") if len(parts) >= 2 else "000")
PY
}

gw_stop; stub_kill leg-a 18091
stub leg-a 18091 ok
write_config "leg-a|http://127.0.0.1:18091/v1|key-leg-a|"
unset KORI_API_TOKEN_FILE
gw_start

echo
echo "=== A27a: malformed raw request targets answer 400 (TR-01)"
for bad in \
  "/v1%2fchat%2fcompletions" \
  "//x/v1/chat/completions" \
  "/v1%2fmodels" \
  "//x/healthz" \
  "/admin%2fstate" \
  "/v1/models%00" \
  "/../admin/state" \
  "/v1\\models"
do
  code=$(raw_req GET "$bad" "$RUN/a27-bad.body" "$(admin_token_header)")
  assert_eq "A27a GET $bad is 400" "$code" "400"
  assert_present "A27a GET $bad carries bad_request JSON" "$RUN/a27-bad.body" '"type":"bad_request"'
done
assert_eq "A27a POST /v1%2fchat%2fcompletions is 400" \
  "$(raw_req POST "/v1%2fchat%2fcompletions" "$RUN/a27-bad-post.body")" "400"

echo
echo "=== A27b: normal routes and percent-encoded query strings keep working"
assert_eq "A27b GET /healthz is 200" "$(open_code /healthz)" "200"
assert_eq "A27b GET /v1/models is 200 when KORI_API_TOKEN_FILE is unset" \
  "$(open_code /v1/models)" "200"
assert_eq "A27b GET /admin/log?route=a%20b is 200" \
  "$(admin_code '/admin/log?route=a%20b')" "200"
assert_eq "A27b GET /healthz?route=a%20b is 200" \
  "$(open_code '/healthz?route=a%20b')" "200"
jq -c --arg p "$SENTINEL_PROMPT" '.messages[0].content = $p' \
   "$ACC_DIR/fixtures/request-basic.json" >"$RUN/req-basic.json"
stub_touch leg-a
req a27-open "$RUN/req-basic.json"
assert_eq "A27b POST /v1/chat/completions is 200 when KORI_API_TOKEN_FILE is unset" \
  "$(http_code a27-open)" "200"

echo
echo "=== A27c: KORI_API_TOKEN_FILE gates /v1/* before method checks (AU-01)"
API_TOKEN="acc-TEST-api-token-SENTINEL-do-not-log"
API_TOKEN_PATH="$RUN/api.token"
printf '%s\n' "$API_TOKEN" >"$API_TOKEN_PATH"
chmod 600 "$API_TOKEN_PATH"
gw_stop; stub_kill leg-a 18091
stub leg-a 18091 ok
KORI_API_TOKEN_FILE="$API_TOKEN_PATH"
export KORI_API_TOKEN_FILE
gw_start

assert_eq "A27c GET /v1/models without bearer is 401" \
  "$(gate_gen "$RUN/a27-unauth-models.body" /v1/models)" "401"
assert_present "A27c 401 body carries api token required" \
  "$RUN/a27-unauth-models.body" '"message":"api token required"'
assert_eq "A27c 401 carries Cache-Control: no-store" \
  "$(gate_header "$RUN/a27-unauth-models.body.head" cache-control)" "no-store"
assert_eq "A27c 401 carries X-Content-Type-Options: nosniff" \
  "$(gate_header "$RUN/a27-unauth-models.body.head" x-content-type-options)" "nosniff"
assert_eq "A27c GET /v1/chat/completions without bearer is 401 (before 405)" \
  "$(open_code /v1/chat/completions)" "401"
assert_eq "A27c GET /v1/systemone without bearer is 401" \
  "$(open_code /v1/systemone)" "401"
assert_eq "A27c GET /v1/models with wrong bearer is 401" \
  "$(gate_code GET /v1/models -H 'Authorization: Bearer wrong-api-token')" "401"
assert_eq "A27c GET /v1/chat/completions with wrong bearer is 401" \
  "$(gate_code GET /v1/chat/completions -H 'Authorization: Bearer wrong-api-token')" "401"
assert_eq "A27c GET /v1/chat/completions with right bearer is 405" \
  "$(gate_gen "$RUN/a27-chat-405.body" /v1/chat/completions -H "Authorization: Bearer $API_TOKEN")" "405"
assert_present "A27c 405 body names method_not_allowed" \
  "$RUN/a27-chat-405.body" '"type":"method_not_allowed"'
assert_eq "A27c GET /v1/models with right bearer is 200" \
  "$(gate_code GET /v1/models -H "Authorization: Bearer $API_TOKEN")" "200"
assert_eq "A27c /healthz stays open without api bearer" "$(open_code /healthz)" "200"
assert_eq "A27c POST /v1/chat/completions with right bearer reaches the leg" \
  "$(curl -sS -o /dev/null -w '%{http_code}' --max-time 10 -X POST \
       -H 'Content-Type: application/json' \
       -H "Authorization: Bearer $API_TOKEN" \
       --data-binary "@$RUN/req-basic.json" "$GW_URL/v1/chat/completions")" "200"
assert_absent "A27c api token sentinel never reached request log" "$GW_LOG" "$API_TOKEN"

echo
echo "=== A27d: missing or empty KORI_API_TOKEN_FILE fails closed (AU-01)"
: >"$API_TOKEN_PATH"
assert_eq "A27d empty api token file rejects /v1/models with 401" \
  "$(gate_code GET /v1/models -H "Authorization: Bearer $API_TOKEN")" "401"
rm -f "$API_TOKEN_PATH"
assert_eq "A27d deleted api token file rejects /v1/models with 401" \
  "$(gate_code GET /v1/models -H "Authorization: Bearer $API_TOKEN")" "401"
gw_stop
KORI_API_TOKEN_FILE="$RUN/no-such-dir/api.token"
export KORI_API_TOKEN_FILE
gw_start
assert_eq "A27d missing api token file at boot rejects /v1/models with 401" \
  "$(gate_code GET /v1/models -H "Authorization: Bearer $API_TOKEN")" "401"
assert_eq "A27d missing api token file at boot rejects /v1/chat/completions with 401" \
  "$(gate_code GET /v1/chat/completions -H "Authorization: Bearer $API_TOKEN")" "401"
unset KORI_API_TOKEN_FILE

echo
echo "=== A27e: gated static page denial answers once (AU-03)"
assert_eq "A27e GET / without admin credential is 401" "$(open_code /)" "401"
assert_eq "A27e GET / as HTML without admin credential is 302" \
  "$(gate_gen "$RUN/a27-root.body" / -H 'Accept: text/html')" "302"
assert_absent "A27e no duplicate respond logged by transport" \
  "$RUN/gateway.log" "Ignoring duplicate respond"

echo
echo "=== A27f: security headers & strict CSP (FE-01)"
gw_stop; gw_start
assert_eq "A27f GET /login.html is 200" \
  "$(gate_gen "$RUN/a27-login.html" /login.html)" "200"
csp=$(gate_header "$RUN/a27-login.html.head" content-security-policy)
printf '%s\n' "$csp" >"$RUN/a27-login.csp"
assert_present "A27f /login.html CSP carries frame-ancestors 'none'" \
  "$RUN/a27-login.csp" "frame-ancestors 'none'"
assert_present "A27f /login.html CSP carries script-src 'self'" \
  "$RUN/a27-login.csp" "script-src 'self'"
assert_eq "A27f /login.html X-Frame-Options is DENY" \
  "$(gate_header "$RUN/a27-login.html.head" x-frame-options)" "DENY"
assert_eq "A27f /login.html X-Content-Type-Options is nosniff" \
  "$(gate_header "$RUN/a27-login.html.head" x-content-type-options)" "nosniff"
assert_eq "A27f /login.html Referrer-Policy is no-referrer" \
  "$(gate_header "$RUN/a27-login.html.head" referrer-policy)" "no-referrer"
assert_eq "A27f /login.html Cross-Origin-Opener-Policy is same-origin" \
  "$(gate_header "$RUN/a27-login.html.head" cross-origin-opener-policy)" "same-origin"
for path in /healthz /v1/models; do
  assert_eq "A27f GET $path is 200" \
    "$(gate_gen "$RUN/a27-sec.body" "$path")" "200"
  assert_eq "A27f $path X-Frame-Options is DENY" \
    "$(gate_header "$RUN/a27-sec.body.head" x-frame-options)" "DENY"
  assert_eq "A27f $path X-Content-Type-Options is nosniff" \
    "$(gate_header "$RUN/a27-sec.body.head" x-content-type-options)" "nosniff"
  assert_eq "A27f $path Referrer-Policy is no-referrer" \
    "$(gate_header "$RUN/a27-sec.body.head" referrer-policy)" "no-referrer"
  assert_eq "A27f $path Cross-Origin-Opener-Policy is same-origin" \
    "$(gate_header "$RUN/a27-sec.body.head" cross-origin-opener-policy)" "same-origin"
done

echo
echo "=== A27g: logout-all clears all sessions & write-token-only opens /admin/state (AU-04)"
assert_eq "A27g login cookie A (read) is 204" \
  "$(gate_login "$RUN/a27-la" "$ADMIN_TOKEN_VALUE")" "204"
cookie_a=$(gate_cookie_value "$RUN/a27-la.head")
assert_eq "A27g login cookie B (write) is 204" \
  "$(gate_login "$RUN/a27-lb" "$ADMIN_WRITE_TOKEN_VALUE")" "204"
cookie_b=$(gate_cookie_value "$RUN/a27-lb.head")
assert_eq "A27g cookie A reads /admin/state" \
  "$(gate_code GET /admin/state --cookie "$ADMIN_COOKIE_NAME=$cookie_a")" "200"
assert_eq "A27g cookie B reads /admin/state" \
  "$(gate_code GET /admin/state --cookie "$ADMIN_COOKIE_NAME=$cookie_b")" "200"
assert_eq "A27g unauthenticated POST /session/logout-all is 401" \
  "$(gate_code POST /session/logout-all)" "401"
assert_eq "A27g authenticated POST /session/logout-all is 204" \
  "$(gate_code POST /session/logout-all --cookie "$ADMIN_COOKIE_NAME=$cookie_a")" "204"
assert_eq "A27g cookie A is 401 after logout-all" \
  "$(gate_code GET /admin/state --cookie "$ADMIN_COOKIE_NAME=$cookie_a")" "401"
assert_eq "A27g cookie B is 401 after logout-all" \
  "$(gate_code GET /admin/state --cookie "$ADMIN_COOKIE_NAME=$cookie_b")" "401"

gw_stop
ADMIN_TOKEN_FILE="$RUN/no-read.token" ADMIN_TOKEN_WRITE=0 ADMIN_WRITE_TOKEN_WRITE=1 gw_start
assert_eq "A27g write-token-only /admin/state without credential is 401 (not 404)" \
  "$(open_code /admin/state)" "401"
assert_eq "A27g write-token-only /admin/state with write bearer is 200" \
  "$(gate_code GET /admin/state -H "$(admin_write_header)")" "200"

echo
echo "=== A27h: per-IP bearer rate limiting blocks abusive IP before compare (AU-02)"
BAD_BEARER="acc-WRONG-bearer-SENTINEL-do-not-log"
i=0
while [ $i -lt 5 ]; do
  i=$((i + 1))
  assert_eq "A27h bad bearer attempt $i from attacker IP is 401" \
    "$(gate_code GET /admin/state -H "CF-Connecting-IP: 203.0.113.55" -H "Authorization: Bearer $BAD_BEARER")" "401"
done
assert_eq "A27h 6th attempt from blocked IP with valid bearer is 429" \
  "$(gate_gen "$RUN/a27-brl.body" /admin/state -H "CF-Connecting-IP: 203.0.113.55" -H "$(admin_write_header)")" "429"
assert_eq "A27h 429 carries Retry-After: 60" \
  "$(gate_header "$RUN/a27-brl.body.head" retry-after)" "60"
assert_eq "A27h clean IP still accesses /admin/state with 200" \
  "$(gate_code GET /admin/state -H "CF-Connecting-IP: 198.51.100.55" -H "$(admin_write_header)")" "200"
assert_absent "A27h audit log never records rejected bearer value" \
  "$RUN/gateway.log" "$BAD_BEARER"

echo
echo "=== A27i: guard RPM circuit breaker & /metrics budget + transport counters (AU-06)"
gw_stop; stub_kill leg-a 18091
stub leg-a 18091 ok
write_config "leg-a|http://127.0.0.1:18091/v1|key-leg-a|"
python3 - "$GW_CFG" <<'PY'
import json, sys
path = sys.argv[1]
cfg = json.load(open(path))
cfg["guard"] = {"max_requests_per_minute": 2}
json.dump(cfg, open(path, "w"), indent=2)
PY
chmod 600 "$GW_CFG"
: >"$GW_LOG"
unset ADMIN_TOKEN_FILE ADMIN_TOKEN_WRITE ADMIN_WRITE_TOKEN_WRITE
gw_start
req a27-g1 "$RUN/req-basic.json"
req a27-g2 "$RUN/req-basic.json"
req a27-g3 "$RUN/req-basic.json"
assert_eq "A27i 1st request under RPM=2 is 200" "$(http_code a27-g1)" "200"
assert_eq "A27i 2nd request under RPM=2 is 200" "$(http_code a27-g2)" "200"
assert_eq "A27i 3rd request trips guard with 429" "$(http_code a27-g3)" "429"
assert_present "A27i 429 body names budget_exceeded" \
  "$RUN/a27-g3.body" '"type":"budget_exceeded"'
assert_eq "A27i 429 carries Retry-After: 60" \
  "$(gate_header "$RUN/a27-g3.head" retry-after)" "60"
assert_eq "A27i GET /metrics is 200" \
  "$(admin_get "$RUN/a27-metrics.txt" /metrics)" "200"
assert_present "A27i /metrics records kori_budget_exceeded_total 1" \
  "$RUN/a27-metrics.txt" "kori_budget_exceeded_total 1"
assert_present "A27i /metrics exposes kori_transport_ metrics" \
  "$RUN/a27-metrics.txt" "kori_transport_"

kill_stubs
finish
