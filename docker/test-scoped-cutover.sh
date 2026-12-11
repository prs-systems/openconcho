#!/usr/bin/env bash
# Real Honcho and OpenConcho on a disposable, internal network; nothing is published.
# Usage: bash docker/test-scoped-cutover.sh <locally-built-candidate-image>
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
candidate=${1:?pass the locally built OpenConcho candidate image}
stock=ghcr.io/offendingcommit/openconcho-web@sha256:62dc58ba22e533bb795021c80cfcc101c3a260c670accdb8e27bdc46a176fd2c
honcho=ghcr.io/plastic-labs/honcho@sha256:c504f51e124ee225634251b3c99cdb324667d0e7355982dad0cc7a9fb75d8b81
postgres=pgvector/pgvector@sha256:63e9cea029fb69c2afb405eadc3e39e40d0619028d7745d203c04fd3352d3f2d
curl_image=docker.io/nginxinc/nginx-unprivileged@sha256:f5116ed4606f3eb015dd4a8e28cb9b351476dc0ad4bc6e9f93b19cec130cdf03
fixture=python@sha256:f78d4aeebc7903c6a445e7480e2d765dc0f67e6d235564e66f1f556172e60612
host=honcho-logical.example.test
dial=honcho-egress.example.test
base=http://candidate:8080/api/v3/workspaces
hint="X-Honcho-Upstream: https://$host"
dir=$(mktemp -d "${TMPDIR:-/tmp}/openconcho-cutover.XXXXXX")
net=$(basename "$dir")
cleanup() {
  for role in candidate stock honcho db tls; do docker rm -f "$net-$role" >/dev/null 2>&1 || :; done
  docker network rm "$net" >/dev/null 2>&1 || :
  rm -rf "$dir"
}
trap cleanup EXIT
chmod 755 "$dir"
# Honcho loads these public tokenizer assets on startup. Preload the exact
# checksums pinned by the image's tiktoken dependency; containers have no egress.
mkdir -m 755 "$dir/tokenizer"
for spec in o200k_base:446a9538cb6c348e3516120d7c08b09f57c36495e2acfffe59a5bf8b0cfb1a2d cl100k_base:223921b76ee99bde995b7ff738513eef100fb51d18c93597a113bcffe865b2a7; do
  url="https://openaipublic.blob.core.windows.net/encodings/${spec%:*}.tiktoken"
  key=$(printf '%s' "$url" | openssl dgst -sha1 | awk '{print $NF}')
  curl -fsS --max-time 25 "$url" -o "$dir/tokenizer/$key"
  [[ $(openssl dgst -sha256 "$dir/tokenizer/$key" | awk '{print $NF}') == "${spec#*:}" ]]
done
run() { docker run --pull never --network "$net" "$@"; }
probe() { run --rm --entrypoint curl "$curl_image" -sS --max-time 8 "$@"; }
check() {
  local desc=$1 want=$2 got
  shift 2
  got=$(probe -o /dev/null -w '%{http_code}' "$@")
  printf '%-40s actual=%s expected=%s\n' "$desc" "$got" "$want"
  [[ $got == "$want" ]]
}
readiness() {
  probe --retry 30 --retry-connrefused --retry-max-time 75 -f -o /dev/null "$@"
}
new_app() {
  local role=$1; shift
  run -d --read-only --tmpfs /tmp --tmpfs /etc/nginx/conf.d:uid=101,gid=101,mode=0755 \
    --name "$net-$role" --network-alias "$role" "$@" >/dev/null
}
for image in "$stock" "$candidate" "$honcho" "$postgres" "$curl_image" "$fixture"; do
  docker image inspect "$image" --format '{{.Id}} {{.Architecture}} {{index .RepoDigests 0}}' 2>/dev/null ||
    docker image inspect "$image" --format '{{.Id}} {{.Architecture}}'
done
docker network create --internal "$net" >/dev/null
secret=$(openssl rand -hex 32)
run -d --name "$net-db" --network-alias db -e POSTGRES_PASSWORD=fixture "$postgres" >/dev/null
for ((attempt=0; attempt<30; attempt++)); do
  docker exec "$net-db" pg_isready -h 127.0.0.1 >/dev/null 2>&1 && break
  sleep 1
done
docker exec "$net-db" pg_isready -h 127.0.0.1 >/dev/null
run -d --name "$net-honcho" --network-alias honcho \
  -e DB_CONNECTION_URI=postgresql+psycopg://postgres:fixture@db:5432/postgres \
  -e AUTH_USE_AUTH=true -e AUTH_JWT_SECRET="$secret" -e LLM_OPENAI_API_KEY=fixture \
  -e TIKTOKEN_CACHE_DIR=/fixture-tokenizer -v "$dir/tokenizer:/fixture-tokenizer:ro" \
  "$honcho" sh -ec '/app/.venv/bin/python scripts/provision_db.py && exec /app/.venv/bin/fastapi run --host 0.0.0.0 src/main.py' >/dev/null
readiness http://honcho:8000/health || { docker logs "$net-honcho"; exit 1; }

# Issue only non-admin test tokens, using the ephemeral fixture signer.
tokens=$(FIXTURE_SECRET="$secret" python3 - <<'PY'
import base64, hashlib, hmac, json, os, time

def b64(data):
    return base64.urlsafe_b64encode(data).rstrip(b"=")

def token(workspace, expires, key):
    header = b64(b'{"alg":"HS256","typ":"JWT"}')
    claims = b64(json.dumps({"w":workspace, "exp":expires}).encode())
    message = header + b"." + claims
    return (message + b"." + b64(hmac.new(key, message, hashlib.sha256).digest())).decode()

now = int(time.time())
key = os.environ["FIXTURE_SECRET"].encode()
print(token("one", now+600, key), token("two", now+600, key), token("one", now-60, key), token("one", now+600, b"other-synthetic-signing-key-not-trusted"))
PY
)
read -r own other expired wrong <<< "$tokens"
# Prime an ordinary test workspace and peers using its own token. The scoped
# checks below are separate and do not send get-or-create requests.
probe -f -H "Authorization: Bearer $own" -H 'Content-Type: application/json' --data '{"id":"one"}' http://honcho:8000/v3/workspaces >/dev/null
probe -f -H "Authorization: Bearer $own" -H 'Content-Type: application/json' --data '{"id":"one-peer"}' http://honcho:8000/v3/workspaces/one/peers >/dev/null
new_app stock -e OPENCONCHO_UPSTREAM_ALLOWLIST=honcho "$stock"
readiness http://stock:8080/healthz
check stock-admin-discovery-denies-workspace-jwt 401 -H 'X-Honcho-Upstream: http://honcho:8000' \
  -H "Authorization: Bearer $own" -H 'Content-Type: application/json' --data '{}' http://stock:8080/api/v3/workspaces/list

for ca in trust other; do
  openssl req -x509 -nodes -newkey rsa:2048 -days 1 -subj "/CN=$ca" -addext 'basicConstraints=critical,CA:TRUE' -keyout "$dir/$ca.key" -out "$dir/$ca.crt" 2>/dev/null
done
for cert in valid untrusted wrong expired; do
  san=$host; ca=trust
  case $cert in untrusted) ca=other;; wrong) san=$dial;; esac
  days=1; [[ $cert != expired ]] || days=0
  openssl req -nodes -newkey rsa:2048 -subj "/CN=$san" -keyout "$dir/$cert.key" -out "$dir/$cert.req" 2>/dev/null
  printf 'subjectAltName=DNS:%s\nextendedKeyUsage=serverAuth\n' "$san" > "$dir/ext"
  openssl x509 -req -in "$dir/$cert.req" -CA "$dir/$ca.crt" -CAkey "$dir/$ca.key" -set_serial "$RANDOM" -days "$days" -extfile "$dir/ext" -out "$dir/$cert.crt" 2>/dev/null
done
cat > "$dir/tls.py" <<'PY'
import http.client, http.server, os, ssl

host = os.environ["LOGICAL_HOST"]
class Relay(http.server.BaseHTTPRequestHandler):
    def log_message(self, *_): pass
    def do_GET(self): self.send_error(404)
    def do_POST(self):
        data = self.rfile.read(int(self.headers.get("Content-Length", 0)))
        if self.headers.get("Host") != host or self.headers.get("X-Honcho-Upstream") or self.headers.get("Cookie") or data != b"{}" or not self.path.endswith("/peers/list?page=1&size=20"):
            self.send_error(412)
            return
        if self.headers.get("Authorization") == "Bearer fixture-redirect":
            self.send_response(302)
            self.send_header("Location", "https://elsewhere.invalid/")
            self.end_headers()
            return
        upstream = http.client.HTTPConnection("honcho", 8000, timeout=5)
        upstream.request("POST", self.path, data, {"Content-Type":"application/json", "Authorization":self.headers.get("Authorization", "")})
        res = upstream.getresponse()
        self.send_response(res.status)
        self.send_header("Content-Type", "application/json")
        self.end_headers()
        self.wfile.write(res.read())
        upstream.close()

srv = http.server.ThreadingHTTPServer(("0.0.0.0", 443), Relay)
ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
cert = os.environ["FIXTURE_CERT"]
ctx.load_cert_chain(f"/fixture/{cert}.crt", f"/fixture/{cert}.key")
ctx.sni_callback = lambda sock, name, ctx: None if name == host else ssl.ALERT_DESCRIPTION_UNRECOGNIZED_NAME
srv.socket = ctx.wrap_socket(srv.socket, server_side=True)
srv.serve_forever()
PY

for cert in valid untrusted wrong expired; do
  run -d --name "$net-tls" --network-alias "$dial" -e "FIXTURE_CERT=$cert" -e "LOGICAL_HOST=$host" \
    -v "$dir:/fixture:ro" "$fixture" python /fixture/tls.py >/dev/null
  new_app candidate -e "OPENCONCHO_SCOPED_HONCHO_HOST=$host" -e "OPENCONCHO_SCOPED_HONCHO_DIAL_HOST=$dial" \
    -v "$dir/trust.crt:/etc/ssl/certs/ca-certificates.crt:ro" "$candidate"
  readiness http://candidate:8080/healthz || { docker logs "$net-candidate"; exit 1; }
  # The HTTPS listener is ready only after the relay is running. Use the actual SNI alias for this check.
  for ((attempt=0; attempt<10; attempt++)); do
    docker exec "$net-tls" python -c 'import socket; socket.create_connection(("127.0.0.1", 443), 1).close()' 2>/dev/null && break
    sleep 1
  done
  want=502; [[ $cert != valid ]] || want=200
  check "verified-tls-$cert" "$want" -H "$hint" -H "Authorization: Bearer $own" --data '{}' "$base/one/peers/list"
  if [[ $cert == valid ]]; then
    probe -f -H "$hint" -H "Authorization: Bearer $own" -H 'Cookie: not-forwarded=1' --data '{"discarded":true}' "$base/one/peers/list?size=99" |
      python3 -c 'import json,sys; assert [p["id"] for p in json.load(sys.stdin)["items"]]==["one-peer"]; print("verified scoped read returned one-peer; client cookie, body and query were not forwarded")'
    check expired-token 401 -H "$hint" -H "Authorization: Bearer $expired" --data '{}' "$base/one/peers/list"
    check wrong-signature-token 401 -H "$hint" -H "Authorization: Bearer $wrong" --data '{}' "$base/one/peers/list"
    check other-workspace-token 401 -H "$hint" -H "Authorization: Bearer $other" --data '{}' "$base/one/peers/list"
    check absent-token 401 -H "$hint" --data '{}' "$base/one/peers/list"
    check blocked-redirect 502 -H "$hint" -H 'Authorization: Bearer fixture-redirect' --data '{}' "$base/one/peers/list"
    check wrong-method 405 -H "$hint" -H "Authorization: Bearer $own" "$base/one/peers/list"
    check stale-upstream-refused 421 -H 'X-Honcho-Upstream: http://honcho:8000' -H "Authorization: Bearer $own" --data '{}' "$base/one/peers/list"
    check missing-upstream-refused 421 -H "Authorization: Bearer $own" --data '{}' "$base/one/peers/list"
    check discovery-blocked 403 -H "$hint" -H "Authorization: Bearer $own" --data '{}' "$base/list"
    check get-or-create-blocked 403 -H "$hint" -H "Authorization: Bearer $own" --data '{}' "$base"
    check chat-blocked 403 -H "$hint" -H "Authorization: Bearer $own" --data '{}' "$base/one/chat"
    probe -f http://candidate:8080/config.js | python3 -c 'import sys; assert "__OPENCONCHO_SCOPED_HONCHO_ORIGIN__" in sys.stdin.read()'
    if [[ ${SCOPED_BROWSER_TEST:-0} == 1 ]]; then
      FIXTURE_WORKSPACE_TOKEN="$own" node "$root/packages/web/scripts/test-scoped-browser.mjs" "$net-candidate"
    fi
  fi
  docker rm -f "$net-candidate" "$net-tls" >/dev/null
done
printf '%s\n' 'PASS: stock/JWT and fixed-origin transport contract; local fixtures only.'
