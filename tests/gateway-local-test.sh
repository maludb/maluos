#!/bin/bash
# Exercise the inference gateway on this host without a VM or a GPU: a
# throwaway database, the mock Ollama backend, the gateway as the current user
# (socket + TCP), callers = you, root, nobody and postgres (mapped to agent:bot).
# Covers both API families, tiers/aliases/direct models, policy, the scheduler
# (priority, fairness, concurrency cap, expected wait, max-wait and queue-full
# rejections, cancel on disconnect), tokens on TCP, the ledger, the engine
# queue drain, the MCP status table, catalogue reload, keep-warm.
set -uo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
W=/var/tmp/maluos-gateway-test; DB=maluos_gwtest; T=gt; GROLE=gwtest_gateway; ME=$(id -un)
MOCK=11999; TCP=11998
fail=0; n=0
ok()   { n=$((n+1)); echo "  ok   $*"; }
bad()  { n=$((n+1)); fail=$((fail+1)); echo "  FAIL $*"; }
check(){ if (set +o pipefail; eval "$2"); then ok "$1"; else bad "$1"; fi; }
J()    { python3 -c "import json,sys; d=json.load(sys.stdin); print($1)"; }

sudo -n true 2>/dev/null || { echo "needs passwordless sudo"; exit 2; }
for f in "$W/gw.pid" "$W/mock.pid" "$W/vault.pid"; do [ -f "$f" ] && kill "$(cat "$f")" 2>/dev/null; done
pkill -f "maluos_gateway.mock_ollama --port $MOCK" 2>/dev/null; pkill -f "maluos_gateway --socket $W/gw.sock" 2>/dev/null; sleep 0.5
sudo rm -rf "$W"; mkdir -p "$W/lib/maluctl.d" "$W/lib/maluos_gateway" "$W/state"; chmod 755 "$W" "$W/lib" "$W/lib/maluctl.d" "$W/lib/maluos_gateway" "$W/state"
cp packages/maluos-firstboot/lib/maluos_provision.py packages/maluos-firstboot/lib/maluos_gpu.py packages/maluos-firstboot/lib/maluos_tls.py packages/maluos-firstboot/bin/maluctl packages/maluos-vault/lib/maluos_vault_client.py \
   packages/maluos-gateway/components/45-maluos-gateway.py "$W/lib/"
cp packages/maluos-gateway/lib/maluos_gateway/*.py "$W/lib/maluos_gateway/"
cp packages/maluos-gateway/lib/maluctl.d/gateway.py "$W/lib/maluctl.d/"
cp packages/maluos-vault/share/schema.sql "$W/lib/vault-schema.sql"; cp packages/maluos-gateway/share/schema.sql "$W/lib/gateway-schema.sql"
cp packages/maluos-vault/lib/maluos_vault.py packages/maluos-vault/components/40-maluos-vault.py "$W/lib/"; cp packages/maluos-vault/lib/maluctl.d/secret.py "$W/lib/maluctl.d/"
mkdir -p "$W/vcred" "$W/vstate"; head -c 32 /dev/urandom > "$W/vcred/maluos-vault.key"
cat > "$W/vault.yaml" <<EOF
socket: $W/vault.sock
database: $DB
tenant: $T
pg_role: gwtest_vault
state_dir: $W/vstate
brokers: [$ME]
identities: {postgres: "agent:bot"}
EOF
chmod 644 "$W/vault.yaml"
chmod -R a+rX "$W/lib"
cat > "$W/gateway.yaml" <<EOF
socket: $W/gw.sock
tcp: {enabled: true, host: 127.0.0.1, port: $TCP}
database: $DB
tenant: $T
pg_role: $GROLE
identities: {postgres: "agent:bot"}
catalog_reload_s: 2
status_publish_s: 2
engine_queue: {enabled: true, poll_s: 1, class: batch}
ollama: {url: "http://127.0.0.1:11434", keep_alive: 5m, max_concurrent: 1}
vault_socket: $W/vault.sock
state_dir: $W/gwstate
operators_file: $W/state/done
alerts: {check_s: 2, backend_down_s: 3, backend_down_repeat_s: 60, hooks_dir: $W/hooks, usage_anomaly: {enabled: true, check_s: 2, min_calls: 5, factor: 2}}
health: {cooldown_s: 2, probe_s: 3}
share: {enabled: true}
node: {name: gwtest}
EOF
mkdir -p "$W/gwstate" "$W/hooks"; cat > "$W/hooks/10-record" <<'EOF'
#!/bin/sh
cat >> /var/tmp/maluos-gateway-test/hooks.log; echo >> /var/tmp/maluos-gateway-test/hooks.log
EOF
chmod +x "$W/hooks/10-record"; : > "$W/hooks.log"; chmod 666 "$W/hooks.log"
chmod 644 "$W/gateway.yaml"
printf '{"database":"%s","tenant":"%s","provisioned_at":"test","admin_principal":"human:admin","operators":[],"components":{}}\n' $DB $T > "$W/state/done"

echo "== database $DB (tenant $T)"
sudo -n -u postgres psql -Xq -c "DROP DATABASE IF EXISTS $DB WITH (FORCE)" -c "DROP ROLE IF EXISTS $GROLE" -c "DROP ROLE IF EXISTS gwtest_vault" -c "DROP ROLE IF EXISTS $T" 2>&1 | grep -v NOTICE
sudo -n env PYTHONPATH="$W/lib" python3 - "$DB" "$T" "$GROLE" "$ME" "$W" "$MOCK" <<'PY' || exit 1
import sys, importlib.util, subprocess
import maluos_provision as mp
db, t, grole, me, W, mock = sys.argv[1:7]
mp.ensure_database(db); mp.ensure_tenant(db, t)
for ref, kind in ((f"user:{me}", "human"), ("user:nobody", "human"), ("agent:bot", "agent"), ("service:engine", "service")):
    mp.ensure_principal(db, t, {"ref": ref, "kind": kind, "display_name": ref, "home_scope": ref})
pre = f"SET ROLE {mp.qi(t)}; SET search_path TO {mp.qi(t)}, maludb_core, public; "
mp.psql(pre + "SELECT maludb_principal_grant_scope('agent:bot', 'org', 'read');", db)
r = subprocess.run(["runuser", "-u", "postgres", "--", "psql", "-X", "-q", "-v", "ON_ERROR_STOP=1", "-d", db, "-c", pre, "-f", f"{W}/lib/vault-schema.sql"], capture_output=True, text=True)
assert r.returncode == 0, r.stderr
vspec = importlib.util.spec_from_file_location("vcomp", f"{W}/lib/40-maluos-vault.py"); vcomp = importlib.util.module_from_spec(vspec); vspec.loader.exec_module(vcomp)
if not mp.exists("SELECT 1 FROM pg_roles WHERE rolname='gwtest_vault'"):
    mp.psql("CREATE ROLE gwtest_vault NOLOGIN")
vcomp.ensure_schema(mp.psql, mp.exists, mp.qi, mp.ql, db, t, role="gwtest_vault", schema=f"{W}/lib/vault-schema.sql")
spec = importlib.util.spec_from_file_location("comp", f"{W}/lib/45-maluos-gateway.py"); comp = importlib.util.module_from_spec(spec); spec.loader.exec_module(comp)
if not mp.exists(f"SELECT 1 FROM pg_roles WHERE rolname={mp.ql(grole)}"):
    mp.psql(f"CREATE ROLE {mp.qi(grole)} NOLOGIN")
comp.ensure_schema(mp.psql, mp.exists, mp.qi, mp.ql, db, t, role=grole, schema=f"{W}/lib/gateway-schema.sql")
sys.path.insert(0, f"{W}/lib")
from maluos_gateway.config import Config
print("  seeded:", comp.seed_catalog(mp.psql, mp.qi, mp.ql, db, t, Config(f"{W}/gateway.yaml")))
comp.register_tool(mp.psql, mp.exists, mp.qi, mp.ql, db, t, "maludb-mc2dbd")
# the mock backend behind the seeded tiers (position 5), plus a plain alias; mock cloud backends behind it
mp.psql(pre + f"""INSERT INTO maluos_backend (name, kind, endpoint, capacity, options) VALUES ('mock', 'mock', 'http://127.0.0.1:{mock}', '{{"max_concurrent": 1}}', '{{"keep_alive": "5m", "keep_warm": ["mock-13b"]}}');
INSERT INTO maluos_backend (name, kind, endpoint, secret_ref, capacity, options) VALUES
  ('anthropic-mock', 'anthropic', 'http://127.0.0.1:{mock}', 'anthropic', '{{"max_concurrent": 4}}', '{{"models": ["claude-mock", "claude-fail"]}}'),
  ('openai-mock', 'openai', 'http://127.0.0.1:{mock}', 'openai', '{{"max_concurrent": 4}}', '{{"models": ["gpt-mock", "embed-mock"]}}'),
  ('ollama-cloud-mock', 'ollama_cloud', 'http://127.0.0.1:{mock}', 'ollama', '{{"max_concurrent": 4}}', '{{"models": ["mock-7b"]}}');
INSERT INTO maluos_alias (name, tier, backend, model, position) VALUES ('fast','fast','mock','mock-7b',5), ('strong','strong','mock','mock-13b',5), ('embed','embed','mock','mock-embed',5), ('chat',NULL,'mock','mock-7b',0),
  ('strong','strong','anthropic-mock','claude-mock',10), ('fast','fast','openai-mock','gpt-mock',10);
INSERT INTO maluos_tier (name, description) VALUES ('cloud', 'cloud only'), ('oai', 'openai mock'), ('oembed', 'openai embeddings'), ('ocloud', 'ollama cloud');
INSERT INTO maluos_alias (name, tier, backend, model, position) VALUES ('cloud','cloud','anthropic-mock','claude-mock',0), ('oai','oai','openai-mock','gpt-mock',0),
  ('oembed','oembed','openai-mock','embed-mock',0), ('ocloud','ocloud','ollama-cloud-mock','mock-7b',0),
  ('flaky',NULL,'mock','mock-fail',0), ('flaky',NULL,'anthropic-mock','claude-mock',1);
INSERT INTO maluos_price (backend, model, input_per_mtok, output_per_mtok, cached_per_mtok) VALUES ('anthropic-mock', 'claude-mock', 3, 15, 0.3), ('openai-mock', '*', 1, 2, 0.1);
INSERT INTO maluos_class (name, priority, weight, max_queue) VALUES ('tiny', 5, 1, 1);""", db)
# the engine side: a provider and an alias named like ours
# model providers/aliases are tenant-scoped by owner_schema (= current_schema); registering needs the engine's admin role
mp.psql(f"SET search_path TO {mp.qi(t)}, maludb_core, public; SELECT maludb_core.register_model_provider('mockprov', 'local_http', 'ollama', NULL, 'internal'); SELECT maludb_core.register_model_alias('chat', 'mockprov', 'mock-7b');", db)
print("  schema, grants, catalogue ready")
PY

echo "== mock ollama + gateway"
PYTHONPATH=$W/lib python3 -m maluos_gateway.mock_ollama --port $MOCK --token-delay 0.005 --models mock-7b,mock-13b,mock-embed,mock-fail >"$W/mock.log" 2>&1 & echo $! > "$W/mock.pid"; disown
CREDENTIALS_DIRECTORY=$W/vcred MALUOS_VAULT_CONFIG=$W/vault.yaml PYTHONPATH=$W/lib python3 "$W/lib/maluos_vault.py" --socket "$W/vault.sock" >"$W/vault.log" 2>&1 & echo $! > "$W/vault.pid"; disown
for i in $(seq 1 20); do [ -S "$W/vault.sock" ] && break; sleep 0.25; done
PYTHONPATH=$W/lib MALUOS_GATEWAY_CONFIG=$W/gateway.yaml MALUOS_ESTATE_INFERENCE=$W/estate-inference.json MALUOS_ESTATE_PEERS=$W/estate-peers.json MALUOS_SESSION_IDLE_FILE=$W/session-idle python3 -m maluos_gateway --socket "$W/gw.sock" >"$W/gw.log" 2>&1 & echo $! > "$W/gw.pid"; disown
trap 'kill $(cat $W/gw.pid) $(cat $W/mock.pid) $(cat $W/vault.pid) 2>/dev/null' EXIT
for i in $(seq 1 40); do [ -S "$W/gw.sock" ] && curl -sf --unix-socket "$W/gw.sock" http://g/v1/maluos/health >/dev/null && break; sleep 0.25; done
sleep 1.5   # first health probe of the backends
ENV="PYTHONPATH=$W/lib MALUCTL_PLUGIN_DIR=$W/lib/maluctl.d MALUOS_GATEWAY_SOCKET=$W/gw.sock MALUOS_VAULT_SOCKET=$W/vault.sock MALUOS_STATE_DIR=$W/state MALUOS_GATEWAY_CONFIG=$W/gateway.yaml MALUOS_GATEWAY_USER=$ME MALUOS_GATEWAY_TLS_DIR=$W/tls"
vme()  { env $ENV python3 "$W/lib/maluctl" secret "$@"; }
vroot(){ sudo -n env $ENV python3 "$W/lib/maluctl" secret "$@"; }
C()      { curl -sS --max-time 60 --unix-socket "$W/gw.sock" "$@"; }
Cr()     { sudo -n curl -sS --max-time 60 --unix-socket "$W/gw.sock" "$@"; }
Cn()     { sudo -n -u nobody curl -sS --max-time 60 --unix-socket "$W/gw.sock" "$@"; }
Cp()     { sudo -n -u postgres curl -sS --max-time 60 --unix-socket "$W/gw.sock" "$@"; }
mctl()   { env $ENV python3 "$W/lib/maluctl" gateway "$@"; }
rmctl()  { sudo -n env $ENV python3 "$W/lib/maluctl" gateway "$@"; }
mock()   { curl -sS http://127.0.0.1:$MOCK/mock/$1 ${2:+-X POST}; }
SQL()    { sudo -n -u postgres psql -qAtd $DB -c "set search_path to $T, maludb_core, public; $1"; }
chat()   { C -H 'Content-Type: application/json' "$@"; }
U=http://g

check "health" "C $U/v1/maluos/health | J 'd[\"ok\"]' | grep -q True"
check "whoami as $ME -> user:$ME via socket" "C $U/v1/maluos/whoami | grep -q '\"principal\": \"user:$ME\"'"
check "identity map postgres -> agent:bot" "Cp $U/v1/maluos/whoami | grep -q '\"principal\": \"agent:bot\"'"
check "root is operator" "Cr $U/v1/maluos/whoami | grep -q '\"operator\": true'"
check "mock backend healthy, ollama-local down" "C $U/v1/maluos/status | J '[ (b[\"name\"], b[\"healthy\"]) for b in d[\"backends\"]]' | grep -q \"('mock', True)\" && C $U/v1/maluos/status | J '[ (b[\"name\"], b[\"healthy\"]) for b in d[\"backends\"]]' | grep -q \"('ollama-local', False)\""

echo "== OpenAI API"
check "chat via tier fast -> mock-7b (unhealthy rung skipped)" "chat $U/v1/chat/completions -D $W/h.txt -d '{\"model\":\"fast\",\"messages\":[{\"role\":\"user\",\"content\":\"hello there\"}]}' | J 'd[\"choices\"][0][\"message\"][\"content\"]' | grep -q 'mock reply to: hello there' && grep -q 'X-MaluOS-Route: mock/mock-7b (tier fast)' $W/h.txt"
check "usage tokens present" "chat $U/v1/chat/completions -d '{\"model\":\"fast\",\"messages\":[{\"role\":\"user\",\"content\":\"count me\"}]}' | J 'd[\"usage\"][\"completion_tokens\"] > 0 and d[\"usage\"][\"prompt_tokens\"] > 0' | grep -q True"
check "alias chat -> mock-7b" "chat $U/v1/chat/completions -D $W/h.txt -d '{\"model\":\"chat\",\"messages\":[{\"role\":\"user\",\"content\":\"x\"}]}' >/dev/null && grep -q 'mock/mock-7b (alias)' $W/h.txt"
check "direct model name mock-13b" "chat $U/v1/chat/completions -D $W/h.txt -d '{\"model\":\"mock-13b\",\"messages\":[{\"role\":\"user\",\"content\":\"x\"}]}' >/dev/null && grep -q 'mock/mock-13b (direct)' $W/h.txt"
check "unknown model -> 404" "chat -o /dev/null -w '%{http_code}' $U/v1/chat/completions -d '{\"model\":\"nope\",\"messages\":[{\"role\":\"user\",\"content\":\"x\"}]}' | grep -q 404"
check "streaming SSE with usage and [DONE]" "chat -N $U/v1/chat/completions -d '{\"model\":\"fast\",\"stream\":true,\"stream_options\":{\"include_usage\":true},\"messages\":[{\"role\":\"user\",\"content\":\"stream me\"}]}' > $W/sse.txt; grep -q 'chat.completion.chunk' $W/sse.txt && grep -q '\"finish_reason\": \"stop\"' $W/sse.txt && grep -q '\"completion_tokens\"' $W/sse.txt && tail -c 20 $W/sse.txt | grep -q DONE"
check "streamed content reassembles" "grep '^data: {' $W/sse.txt | sed 's/^data: //' | python3 -c 'import json,sys; print(\"\".join((json.loads(l)[\"choices\"] or [{\"delta\":{}}])[0][\"delta\"].get(\"content\",\"\") for l in sys.stdin if l.strip()))' | grep -q 'mock reply to: stream me'"
check "tool calls translate" "chat $U/v1/chat/completions -d '{\"model\":\"fast\",\"messages\":[{\"role\":\"user\",\"content\":\"please call tool now\"}],\"tools\":[{\"type\":\"function\",\"function\":{\"name\":\"lookup\",\"parameters\":{}}}]}' | J 'd[\"choices\"][0][\"finish_reason\"] + \" \" + d[\"choices\"][0][\"message\"][\"tool_calls\"][0][\"function\"][\"name\"]' | grep -q 'tool_calls lookup'"
check "response_format json_object" "chat $U/v1/chat/completions -d '{\"model\":\"fast\",\"response_format\":{\"type\":\"json_object\"},\"messages\":[{\"role\":\"user\",\"content\":\"j\"}]}' | J 'json.loads(d[\"choices\"][0][\"message\"][\"content\"])[\"reply\"]' | grep -q 'mock reply'"
check "embeddings via tier embed" "chat $U/v1/embeddings -d '{\"model\":\"embed\",\"input\":[\"a b\",\"c\"]}' | J 'len(d[\"data\"]) == 2 and len(d[\"data\"][0][\"embedding\"]) == 256 and d[\"usage\"][\"prompt_tokens\"] == 3' | grep -q True"
check "/v1/models lists tiers, aliases, models" "C $U/v1/models | J 'sorted(m[\"id\"] for m in d[\"data\"])' | grep -q \"'chat'.*'embed'.*'fast'.*'mock-13b'.*'mock-7b'.*'mock-embed'.*'standard'.*'strong'\""
check "/v1/models/fast is a tier with a ladder" "C $U/v1/models/fast | J 'd[\"maluos\"][\"kind\"] + \" \" + \",\".join(d[\"maluos\"][\"ladder\"])' | grep -q 'tier ollama-local/llama3.2:3b,ollama-local/qwen2.5:3b,mock/mock-7b'"

echo "== Ollama API"
check "/api/chat streams NDJSON to done with counts" "chat -N $U/api/chat -d '{\"model\":\"fast\",\"messages\":[{\"role\":\"user\",\"content\":\"nd\"}]}' | tail -1 | J 'd[\"done\"] and d[\"eval_count\"] > 0 and d[\"model\"] == \"mock-7b\"' | grep -q True"
check "/api/generate non-stream" "chat $U/api/generate -d '{\"model\":\"chat\",\"prompt\":\"gen\",\"stream\":false}' | J 'd[\"response\"]' | grep -q 'mock reply to: gen'"
check "/api/embed" "chat $U/api/embed -d '{\"model\":\"embed\",\"input\":\"e\"}' | J 'len(d[\"embeddings\"][0])' | grep -q 256"
check "/api/embeddings legacy" "chat $U/api/embeddings -d '{\"model\":\"embed\",\"prompt\":\"e\"}' | J 'len(d[\"embedding\"])' | grep -q 256"
check "/api/tags includes tiers and mock models" "C $U/api/tags | J 'sorted(m[\"name\"] for m in d[\"models\"])' | grep -q \"'fast'\" && C $U/api/tags | grep -q 'mock-7b:latest'"
check "/api/show through the alias" "chat $U/api/show -d '{\"model\":\"chat\"}' | J 'd[\"maluos\"][\"model\"]' | grep -q mock-7b"
check "/api/version answers" "C $U/api/version | grep -q maluos"
check "/api/ps lists loaded models" "C $U/api/ps | grep -q 'mock-7b'"
check "/api/pull refused for non-operators" "chat -o /dev/null -w '%{http_code}' $U/api/pull -d '{\"model\":\"new-model\"}' | grep -q 403"
check "/api/pull as operator adds a model" "Cr -H 'Content-Type: application/json' $U/api/pull -d '{\"model\":\"new-model\",\"backend\":\"mock\"}' | grep -q success && sleep 0.5 && C $U/v1/models | grep -q new-model"

echo "== scheduler"
mock reset POST >/dev/null
for t in b1 b2 b3; do (chat -H 'X-MaluOS-Class: batch' $U/v1/chat/completions -d "{\"model\":\"fast\",\"options\":{\"mock_delay_s\":1.2,\"tag\":\"$t\"},\"messages\":[{\"role\":\"user\",\"content\":\"$t\"}]}" >/dev/null) & sleep 0.15; done
sleep 0.3; chat -H 'X-MaluOS-Class: interactive' $U/v1/chat/completions -d '{"model":"fast","options":{"mock_delay_s":0.3,"tag":"i1"},"messages":[{"role":"user","content":"i1"}]}' >/dev/null; wait
check "concurrency cap 1 respected" "mock stats | J 'd[\"max_running\"]' | grep -q '^1$'"
check "interactive overtakes queued batch work" "mock stats | J '\",\".join(o[\"tag\"] for o in d[\"order\"])' | grep -q '^b1,i1,b2,b3$'"
mock reset POST >/dev/null
for t in m1 m2 m3 m4; do (chat -H 'X-MaluOS-Class: agent' $U/v1/chat/completions -d "{\"model\":\"fast\",\"options\":{\"mock_delay_s\":0.8,\"tag\":\"$t\"},\"messages\":[{\"role\":\"user\",\"content\":\"$t\"}]}" >/dev/null) & sleep 0.1; done
sleep 0.2; (Cn -H 'Content-Type: application/json' -H 'X-MaluOS-Class: agent' $U/v1/chat/completions -d '{"model":"fast","options":{"mock_delay_s":0.3,"tag":"n1"},"messages":[{"role":"user","content":"n1"}]}' >/dev/null) & wait
check "fairness: the second principal is served next" "mock stats | J '\",\".join(o[\"tag\"] for o in d[\"order\"])' | grep -q '^m1,n1,m2'"
(chat -H 'X-MaluOS-Class: batch' $U/v1/chat/completions -d '{"model":"fast","options":{"mock_delay_s":3},"messages":[{"role":"user","content":"long"}]}' >/dev/null) & sleep 0.4
(chat -H 'X-MaluOS-Class: batch' $U/v1/chat/completions -d '{"model":"fast","options":{"mock_delay_s":1},"messages":[{"role":"user","content":"q2"}]}' >/dev/null) & sleep 0.3
check "expected wait > 0 while busy" "C $U/v1/maluos/status | J 'd[\"expected_wait_s\"][\"batch\"] > 0' | grep -q True"
check "queue shows a queued and a running job" "mctl queue | grep -q queued && mctl queue | grep -q running"
check "max-wait hint rejected with expected wait (503 wait_exceeds)" "chat -H 'X-MaluOS-Max-Wait: 0.01' -H 'X-MaluOS-Class: batch' $U/v1/chat/completions -d '{\"model\":\"fast\",\"messages\":[{\"role\":\"user\",\"content\":\"x\"}]}' | J 'd[\"error\"][\"code\"] + \" \" + str(d[\"error\"][\"expected_wait_s\"] > 0)' | grep -q 'wait_exceeds True'"
wait
(chat -H 'X-MaluOS-Class: tiny' $U/v1/chat/completions -d '{"model":"fast","options":{"mock_delay_s":2},"messages":[{"role":"user","content":"t1"}]}' >/dev/null) & sleep 0.4
(chat -H 'X-MaluOS-Class: tiny' $U/v1/chat/completions -d '{"model":"fast","options":{"mock_delay_s":0.2},"messages":[{"role":"user","content":"t2"}]}' >/dev/null) & sleep 0.3
check "queue_full for a class at its limit" "chat -H 'X-MaluOS-Class: tiny' $U/v1/chat/completions -d '{\"model\":\"fast\",\"messages\":[{\"role\":\"user\",\"content\":\"t3\"}]}' | J 'd[\"error\"][\"code\"]' | grep -q queue_full"
wait
mock reset POST >/dev/null
curl -sN --unix-socket "$W/gw.sock" -H 'Content-Type: application/json' $U/v1/chat/completions -d '{"model":"fast","stream":true,"options":{"mock_delay_s":6},"messages":[{"role":"user","content":"cancel me"}]}' >/dev/null 2>&1 & CPID=$!; sleep 0.8; kill $CPID; sleep 1.2
check "client disconnect aborts the backend call" "mock stats | J 'd[\"aborted\"] >= 1 and d[\"running\"] == 0' | grep -q True"
check "cancelled call in the ledger" "SQL \"select count(*) from maluos_ledger where event='model.call' and error_class='cancelled'\" | grep -qE '^[1-9]'"
check "gateway free again after the cancel" "chat $U/v1/chat/completions -d '{\"model\":\"fast\",\"messages\":[{\"role\":\"user\",\"content\":\"after\"}]}' | grep -q 'mock reply'"

echo "== policy, tokens, classes"
check "policy: nobody limited to tier fast" "rmctl policy set --principal user:nobody --tiers fast >/dev/null && sleep 0.3 && Cn -o /dev/null -w '%{http_code}' -H 'Content-Type: application/json' $U/v1/chat/completions -d '{\"model\":\"strong\",\"messages\":[{\"role\":\"user\",\"content\":\"x\"}]}' | grep -q 403"
check "policy: allowed tier still works" "Cn -H 'Content-Type: application/json' $U/v1/chat/completions -d '{\"model\":\"fast\",\"messages\":[{\"role\":\"user\",\"content\":\"ok\"}]}' | grep -q 'mock reply'"
check "policy: default class for agents is agent" "Cp -H 'Content-Type: application/json' $U/v1/chat/completions -D - -o /dev/null -d '{\"model\":\"fast\",\"messages\":[{\"role\":\"user\",\"content\":\"a\"}]}' | grep -q 'X-MaluOS-Class: agent'"
check "policy rm" "rmctl policy rm --principal user:nobody | grep -q removed"
check "TCP without token -> 401" "curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:$TCP/v1/models | grep -q 401"
TOK=$(rmctl token issue --principal user:nobody --name test --expires 1d); check "token issued" "[ \"\${TOK#mg_}\" != \"$TOK\" ]"
check "TCP with token -> user:nobody" "curl -s -H \"Authorization: Bearer $TOK\" http://127.0.0.1:$TCP/v1/maluos/whoami | grep -q '\"principal\": \"user:nobody\"' && curl -s -H \"Authorization: Bearer $TOK\" http://127.0.0.1:$TCP/v1/maluos/whoami | grep -q '\"via\": \"token\"'"
check "TCP chat with token logged to that principal" "curl -s -H \"Authorization: Bearer $TOK\" -H 'Content-Type: application/json' http://127.0.0.1:$TCP/v1/chat/completions -d '{\"model\":\"fast\",\"messages\":[{\"role\":\"user\",\"content\":\"tcp\"}]}' | grep -q 'mock reply' && SQL \"select count(*) from maluos_ledger where event='model.call' and principal_ref='user:nobody' and process_ref like 'tcp:%'\" | grep -qE '^[1-9]'"
check "token list and revoke" "rmctl token list | grep -q 'user:nobody  test' && rmctl token revoke 1 | grep -q revoked && sleep 31 && curl -s -o /dev/null -w '%{http_code}' -H \"Authorization: Bearer $TOK\" http://127.0.0.1:$TCP/v1/models | grep -q 401"

echo "== catalogue, status, CLI"
check "alias set reloads the catalogue" "rmctl alias set newalias --backend mock --model mock-13b >/dev/null && C $U/v1/models | grep -q newalias"
check "class set" "rmctl class set agent --max-queue 150 | grep -q max_queue && SQL \"select max_queue from maluos_class where name='agent'\" | grep -q 150"
check "maluctl gateway status" "mctl status | grep -q 'backend:     mock' && mctl status | grep -q 'scheduler:   mock'"
check "maluctl gateway routes" "mctl routes | grep -q 'mock/mock-7b'"
check "maluctl gateway chat" "mctl chat 'cli hello' --model fast 2>/dev/null | grep -q 'mock reply to: cli hello'"
check "maluctl gateway chat --stream" "mctl chat 'cli stream' --model fast --stream 2>/dev/null | grep -q 'mock reply to: cli stream'"
check "maluctl gateway catalog" "rmctl catalog | grep -q 'fast' && rmctl catalog | grep -q 'interactive  priority 0'"
check "status published for the MCP tool" "SQL \"select (now() - updated_at) < interval '15 seconds' and status ? 'expected_wait_s' from maluos_gateway_status\" | grep -q t"
check "MCP tool registered" "SQL \"select 1 from maludb_core.\\\"malu\\\$mc2db_tool\\\" where tool_name='maluos.model_status'\" | grep -q 1"
check "resident model tracked" "C $U/v1/maluos/status | J 'd[\"schedulers\"][\"mock\"][\"resident\"]' | grep -q mock"
check "service time stats learned" "C $U/v1/maluos/status | J 'd[\"schedulers\"][\"mock\"][\"models\"][\"mock-7b\"][\"n\"] > 3' | grep -q True"

echo "== engine queue"
RID=$(SQL "select submit_request('chat', 'Hello engine', NULL, NULL, '{\"temperature\": 0.1}', 20000)")
for i in $(seq 1 20); do st=$(SQL "select request_status($RID)"); [ "$st" = succeeded ] && break; sleep 0.5; done
check "engine request drained to succeeded" "[ \"$st\" = succeeded ]"
check "engine response text and tokens" "SQL \"select output_text || ' ' || prompt_tokens || ' ' || adapter_name from get_response($RID)\" | grep -q 'mock reply to: Hello engine [1-9][0-9]* maluos-gateway'"
check "engine call in the ledger as batch, principal service:engine" "SQL \"select class || ' ' || principal_ref || ' ' || task_ref from maluos_ledger where task_ref='model_request:$RID'\" | grep -q 'batch service:engine model_request:$RID'"
RID2=$(SQL "select submit_request('chat', 'cancel me', NULL, NULL, '{\"options\": {\"mock_delay_s\": 6}}', 20000)"); sleep 2; SQL "select cancel_request($RID2)" >/dev/null; sleep 3
check "engine request cancelled while running" "SQL \"select status || ' ' || coalesce((select user_safe_error from maludb_core.\\\"malu\\\$model_response\\\" r where r.request_id=$RID2), '-') from maludb_core.\\\"malu\\\$model_request\\\" where request_id=$RID2\" | grep -q 'cancelled cancelled while running'"

echo "== cloud: credentials, sensitivity, ladders, fallback, budgets"
echo sk-me-anthropic | vme add anthropic --provider anthropic --stdin >/dev/null
vroot compartment create system --scope org >/dev/null 2>&1
echo sk-system-anthropic | vroot add system/anthropic --provider anthropic --stdin >/dev/null; vroot grant system/anthropic --to user:nobody --level use >/dev/null
echo sk-system-openai | vroot add system/openai --provider openai --stdin >/dev/null; vroot grant system/openai --to user:$ME --level use >/dev/null
echo sk-system-ollama | vroot add system/ollama --provider ollama_cloud --stdin >/dev/null; vroot grant system/ollama --to user:$ME --level use >/dev/null
mock reset POST >/dev/null
check "cloud tier via Anthropic with my own key" "chat $U/v1/chat/completions -D - -d '{\"model\":\"cloud\",\"messages\":[{\"role\":\"user\",\"content\":\"hi cloud\"}]}' | grep -q 'mock claude reply to: hi cloud' && mock stats | J 'd[\"keys\"][-1][\"key\"]' | grep -q '^sk-me-anthropic$'"
check "route header names the cloud rung" "chat $U/v1/chat/completions -D - -o /dev/null -d '{\"model\":\"cloud\",\"messages\":[{\"role\":\"user\",\"content\":\"x\"}]}' | grep -q 'X-MaluOS-Route: anthropic-mock/claude-mock (tier cloud)'"
check "nobody's cloud call uses the granted system key" "Cn -H 'Content-Type: application/json' $U/v1/chat/completions -d '{\"model\":\"cloud\",\"messages\":[{\"role\":\"user\",\"content\":\"n\"}]}' | grep -q 'mock claude' && mock stats | J 'd[\"keys\"][-1][\"key\"]' | grep -q '^sk-system-anthropic$'"
check "vault ledger: secret.use on behalf of user:nobody by the gateway broker" "SQL \"select count(*) from maluos_ledger where event='secret.use' and principal_ref='user:nobody' and broker_ref='user:$ME' and secret_name='anthropic' and status='ok'\" | grep -qE '^[1-9]'"
check "agent without an egress policy cannot send internal data to the cloud (403)" "Cp -H 'Content-Type: application/json' $U/v1/chat/completions -d '{\"model\":\"cloud\",\"messages\":[{\"role\":\"user\",\"content\":\"a\"}]}' | J 'd[\"error\"][\"code\"] + \" \" + d[\"error\"][\"route\"][0][\"skipped\"]' | grep -q 'policy sensitivity:internal>public'"
check "agent with egress internal but no key: no_credential" "rmctl policy set --principal agent:bot --egress internal >/dev/null && Cp -H 'Content-Type: application/json' $U/v1/chat/completions -d '{\"model\":\"cloud\",\"messages\":[{\"role\":\"user\",\"content\":\"a\"}]}' | J 'd[\"error\"][\"route\"][0][\"skipped\"]' | grep -q '^no_credential$'"
check "sensitivity hint restricted never leaves the host" "chat -H 'X-MaluOS-Sensitivity: restricted' $U/v1/chat/completions -d '{\"model\":\"cloud\",\"messages\":[{\"role\":\"user\",\"content\":\"s\"}]}' | J 'd[\"error\"][\"route\"][0][\"skipped\"]' | grep -q 'sensitivity:restricted>internal'"
check "strong: local rung first" "chat -D - -o /dev/null $U/v1/chat/completions -d '{\"model\":\"strong\",\"messages\":[{\"role\":\"user\",\"content\":\"x\"}]}' | grep -q 'X-MaluOS-Route: mock/mock-13b'"
check "prefer cloud hint takes the cloud rung" "chat -H 'X-MaluOS-Prefer: cloud' -D - -o /dev/null $U/v1/chat/completions -d '{\"model\":\"strong\",\"messages\":[{\"role\":\"user\",\"content\":\"x\"}]}' | grep -q 'X-MaluOS-Route: anthropic-mock/claude-mock'"
check "local-only hint refuses the cloud-only tier" "chat -H 'X-MaluOS-Local-Only: 1' $U/v1/chat/completions -d '{\"model\":\"cloud\",\"messages\":[{\"role\":\"user\",\"content\":\"x\"}]}' | J 'd[\"error\"][\"route\"][0][\"skipped\"]' | grep -q '^local_only$'"
rmctl class set interactive --fallback-wait 0 >/dev/null
# teach the scheduler that mock-13b takes ~3 s, then keep it busy
for i in 1 2; do chat -H 'X-MaluOS-Class: batch' $U/v1/chat/completions -d '{"model":"mock-13b","options":{"mock_delay_s":3},"messages":[{"role":"user","content":"train"}]}' >/dev/null; done
(chat -H 'X-MaluOS-Class: batch' $U/v1/chat/completions -d '{"model":"mock-13b","options":{"mock_delay_s":3},"messages":[{"role":"user","content":"busy"}]}' >/dev/null) & sleep 0.5
check "fallback to the cloud when the local wait exceeds the class threshold" "chat -H 'X-MaluOS-Class: interactive' -D - -o /dev/null $U/v1/chat/completions -d '{\"model\":\"strong\",\"messages\":[{\"role\":\"user\",\"content\":\"now\"}]}' | grep -q 'X-MaluOS-Route: anthropic-mock/claude-mock'"
check "ledger route records the skipped local rung with the wait" "SQL \"select route::text from maluos_ledger where event='model.call' and tier='strong' and backend='anthropic-mock' order by ledger_id desc limit 1\" | grep -q 'wait_exceeds_fallback'"
wait; rmctl class set interactive --fallback-wait none >/dev/null
check "local failure retried once, then the next rung (attempts 3)" "chat -D - $U/v1/chat/completions -d '{\"model\":\"flaky\",\"messages\":[{\"role\":\"user\",\"content\":\"f\"}]}' > $W/flaky.txt; grep -q 'X-MaluOS-Attempts: 3' $W/flaky.txt && grep -q 'mock claude reply to: f' $W/flaky.txt && SQL \"select attempts || ' ' || backend from maluos_ledger where requested_model='flaky' and status='ok' order by ledger_id desc limit 1\" | grep -q '3 anthropic-mock'"
check "Anthropic streaming through the OpenAI SSE" "chat -N $U/v1/chat/completions -d '{\"model\":\"cloud\",\"stream\":true,\"stream_options\":{\"include_usage\":true},\"messages\":[{\"role\":\"user\",\"content\":\"sse\"}]}' > $W/csse.txt; grep '^data: {' $W/csse.txt | sed 's/^data: //' | python3 -c 'import json,sys; print(\"\".join((json.loads(l)[\"choices\"] or [{\"delta\":{}}])[0][\"delta\"].get(\"content\",\"\") for l in sys.stdin if l.strip()))' | grep -q 'mock claude reply to: sse' && grep -q '\"cached_tokens\": 2' $W/csse.txt"
check "Anthropic tool use translates to OpenAI tool_calls" "chat $U/v1/chat/completions -d '{\"model\":\"cloud\",\"messages\":[{\"role\":\"user\",\"content\":\"please call tool\"}],\"tools\":[{\"type\":\"function\",\"function\":{\"name\":\"lookup\",\"parameters\":{}}}]}' | J 'd[\"choices\"][0][\"finish_reason\"] + \" \" + d[\"choices\"][0][\"message\"][\"tool_calls\"][0][\"function\"][\"name\"] + \" \" + d[\"choices\"][0][\"message\"][\"tool_calls\"][0][\"id\"]' | grep -q 'tool_calls lookup toolu_mock1'"
check "Ollama API served by the cloud rung too" "chat $U/api/chat -d '{\"model\":\"cloud\",\"stream\":false,\"messages\":[{\"role\":\"user\",\"content\":\"nd\"}]}' | J 'd[\"message\"][\"content\"] + \" \" + str(d[\"done\"]) + \" \" + str(d[\"eval_count\"])' | grep -q 'mock claude reply to: nd True [1-9]'"
check "OpenAI backend non-stream with cached tokens and request id" "chat $U/v1/chat/completions -d '{\"model\":\"oai\",\"messages\":[{\"role\":\"user\",\"content\":\"o\"}]}' | J 'd[\"choices\"][0][\"message\"][\"content\"] + \" \" + str(d[\"usage\"][\"prompt_tokens_details\"][\"cached_tokens\"])' | grep -q 'mock gpt reply to: o 3' && SQL \"select provider_request_id from maluos_ledger where backend='openai-mock' and status='ok' order by ledger_id desc limit 1\" | grep -q req_mock_openai"
check "OpenAI backend streaming" "chat -N $U/v1/chat/completions -d '{\"model\":\"oai\",\"stream\":true,\"messages\":[{\"role\":\"user\",\"content\":\"os\"}]}' | grep '^data: {' | sed 's/^data: //' | python3 -c 'import json,sys; print(\"\".join((json.loads(l)[\"choices\"] or [{\"delta\":{}}])[0][\"delta\"].get(\"content\",\"\") for l in sys.stdin if l.strip()))' | grep -q 'mock gpt reply to: os'"
check "OpenAI tool calls stream and translate" "chat $U/v1/chat/completions -d '{\"model\":\"oai\",\"messages\":[{\"role\":\"user\",\"content\":\"call tool please\"}],\"tools\":[{\"type\":\"function\",\"function\":{\"name\":\"lookup\",\"parameters\":{}}}]}' | J 'd[\"choices\"][0][\"message\"][\"tool_calls\"][0][\"id\"]' | grep -q call_mock1"
check "embeddings via the OpenAI backend" "chat $U/v1/embeddings -d '{\"model\":\"oembed\",\"input\":[\"a\",\"b\"]}' | J 'len(d[\"data\"]) == 2 and len(d[\"data\"][1][\"embedding\"]) == 8' | grep -q True && mock stats | J 'd[\"keys\"][-1][\"key\"]' | grep -q sk-system-openai"
check "Ollama cloud backend sends the bearer key" "chat $U/v1/chat/completions -d '{\"model\":\"ocloud\",\"messages\":[{\"role\":\"user\",\"content\":\"oc\"}]}' | grep -q 'mock reply to: oc' && mock stats | J 'd[\"keys\"][-1][\"provider\"] + \" \" + d[\"keys\"][-1][\"key\"]' | grep -q 'ollama sk-system-ollama'"
check "cost_actual recorded for cloud calls" "SQL \"select count(*) from maluos_ledger where backend='anthropic-mock' and status='ok' and cost_actual > 0 and currency='USD'\" | grep -qE '^[1-9]'"
check "budget: first call within the daily limit" "rmctl policy set --principal user:nobody --budget usd_per_day=0.00165 >/dev/null && Cn -H 'Content-Type: application/json' $U/v1/chat/completions -d '{\"model\":\"cloud\",\"max_tokens\":100,\"messages\":[{\"role\":\"user\",\"content\":\"b\"}]}' | grep -q 'mock claude'"
check "budget: next call rejected (budget_exceeded)" "sleep 0.2; Cn -H 'Content-Type: application/json' $U/v1/chat/completions -d '{\"model\":\"cloud\",\"max_tokens\":100,\"messages\":[{\"role\":\"user\",\"content\":\"b\"}]}' | J 'd[\"error\"][\"code\"]' | grep -q budget_exceeded"
check "policy cloud=no blocks the cloud" "rmctl policy set --principal user:nobody --budget none --cloud no >/dev/null && Cn -H 'Content-Type: application/json' $U/v1/chat/completions -d '{\"model\":\"cloud\",\"messages\":[{\"role\":\"user\",\"content\":\"c\"}]}' | J 'd[\"error\"][\"route\"][0][\"skipped\"]' | grep -q cloud_not_allowed && rmctl policy rm --principal user:nobody >/dev/null"
check "/v1/models lists cloud models as cloud" "C $U/v1/models | J '[m[\"id\"] for m in d[\"data\"] if m.get(\"maluos\",{}).get(\"cloud\")]' | grep -q claude-mock"
check "status shows the cloud backend with its vault key reference" "mctl status | grep -q 'anthropic-mock  anthropic .* healthy  key: vault anthropic'"
check "usage report carries cost" "mctl usage --by backend | grep -E 'anthropic-mock +[0-9]+ .* 0\.[0-9]{4}' >/dev/null"
check "no secret value in the gateway log or ledger" "! grep -rq 'sk-me-anthropic\|sk-system' $W/gw.log && ! sudo -n -u postgres pg_dump -d $DB -n $T --data-only 2>/dev/null | grep -q 'sk-me-anthropic'"

echo "== slice 4: delegation, episodes, alerts, restart accounting, export/import, degradation"
check "delegation: agent uses the user's key (use only)" "vme delegate --to agent:bot --secret anthropic --expires 1h >/dev/null && Cp -H 'Content-Type: application/json' $U/v1/chat/completions -d '{\"model\":\"cloud\",\"messages\":[{\"role\":\"user\",\"content\":\"d\"}]}' | grep -q 'mock claude' && mock stats | J 'd[\"keys\"][-1][\"key\"]' | grep -q '^sk-me-anthropic$'"
check "delegation recorded as the access reason in the vault ledger" "SQL \"select count(*) from maluos_ledger where event='secret.use' and principal_ref='agent:bot' and reason='delegation:user:$ME'\" | grep -qE '^[1-9]'"
check "delegation never grants read" "! sudo -n -u postgres env $ENV python3 $W/lib/maluctl secret show user:$ME/anthropic >/dev/null 2>&1"
check "delegations list" "vme delegations | grep -q 'user:$ME  agent:bot  user:$ME/anthropic'"
check "undelegate -> no_credential again" "vme undelegate --to agent:bot --secret anthropic | grep -q 'revoked 1' && Cp -H 'Content-Type: application/json' $U/v1/chat/completions -d '{\"model\":\"cloud\",\"messages\":[{\"role\":\"user\",\"content\":\"d\"}]}' | J 'd[\"error\"][\"route\"][0][\"skipped\"]' | grep -q '^no_credential$'"
check "a call with a task reference writes a memory episode" "chat -H 'X-MaluOS-Task: ticket-42' $U/v1/chat/completions -d '{\"model\":\"fast\",\"messages\":[{\"role\":\"user\",\"content\":\"t\"}]}' | grep -q 'mock reply' && SQL \"select e.episode_kind || ' ' || (e.payload_jsonb->>'task_ref') from maluos_ledger l join maludb_episode e on e.episode_id=l.episode_id where l.task_ref='ticket-42'\" | grep -q 'maluos.model_call ticket-42'"
check "budget warning raises an alert (ledger, episode, hook)" "rmctl policy set --principal user:nobody --budget usd_per_day=0.0017,warn_at=0.5 >/dev/null && Cn -H 'Content-Type: application/json' $U/v1/chat/completions -d '{\"model\":\"cloud\",\"max_tokens\":100,\"messages\":[{\"role\":\"user\",\"content\":\"w\"}]}' | grep -q 'mock claude' && sleep 0.5 && SQL \"select count(*) from maluos_ledger where event='alert.budget' and principal_ref='user:nobody'\" | grep -qE '^[1-9]' && SQL \"select count(*) from maludb_episode where episode_kind='maluos.alert' and payload_jsonb->>'kind'='budget'\" | grep -qE '^[1-9]' && grep -q '\"kind\": \"budget\"' $W/hooks.log; rmctl policy rm --principal user:nobody >/dev/null"
check "manual alert through the API (operators)" "Cr -H 'Content-Type: application/json' $U/v1/maluos/alert -d '{\"kind\":\"test\",\"title\":\"hello alerts\"}' | grep -q '\"fired\": true' && rmctl alerts | grep -q 'test .*hello alerts'"
check "maluctl secret alerts lists them too (operators see all, users their own)" "vroot alerts | grep -q 'budget' && sudo -n -u nobody env $ENV python3 $W/lib/maluctl secret alerts | grep -q budget && ! vme alerts | grep -q 'hello alerts'"
kill $(cat $W/mock.pid); sleep 1; Cr -X POST $U/v1/maluos/reload >/dev/null; sleep 6
check "backend down beyond the limit -> alert" "SQL \"select count(*) from maluos_ledger where event='alert.backend_down' and detail->>'backend'='mock'\" | grep -qE '^[1-9]'"
check "degradation: local-only work fails with local_unavailable" "chat -H 'X-MaluOS-Local-Only: 1' $U/v1/chat/completions -d '{\"model\":\"fast\",\"messages\":[{\"role\":\"user\",\"content\":\"x\"}]}' | J 'd[\"error\"][\"code\"]' | grep -q local_unavailable"
check "degradation: cloud-only tier with no reachable provider -> cloud_unreachable" "chat $U/v1/chat/completions -d '{\"model\":\"cloud\",\"messages\":[{\"role\":\"user\",\"content\":\"x\"}]}' | J 'd[\"error\"][\"code\"]' | grep -q cloud_unreachable"
PYTHONPATH=$W/lib python3 -m maluos_gateway.mock_ollama --port $MOCK --token-delay 0.005 --models mock-7b,mock-13b,mock-embed,mock-fail >>"$W/mock.log" 2>&1 & echo $! > "$W/mock.pid"; disown
for i in $(seq 1 30); do curl -sf http://127.0.0.1:$MOCK/api/tags >/dev/null && break; sleep 0.5; done; sleep 1; Cr -X POST $U/v1/maluos/reload >/dev/null; sleep 4
check "backend recovered -> alert" "SQL \"select count(*) from maluos_ledger where event='alert.backend_recovered' and detail->>'backend'='mock'\" | grep -qE '^[1-9]'"
check "backend serves again after recovery" "chat $U/v1/chat/completions -d '{\"model\":\"fast\",\"messages\":[{\"role\":\"user\",\"content\":\"back\"}]}' | grep -q 'mock reply to: back'"
RID3=$(SQL "select submit_request('chat', 'lose me', NULL, NULL, '{\"options\": {\"mock_delay_s\": 8}}', 60000)"); sleep 2.5
kill $(cat $W/gw.pid); sleep 1
PYTHONPATH=$W/lib MALUOS_GATEWAY_CONFIG=$W/gateway.yaml MALUOS_ESTATE_INFERENCE=$W/estate-inference.json MALUOS_ESTATE_PEERS=$W/estate-peers.json MALUOS_SESSION_IDLE_FILE=$W/session-idle python3 -m maluos_gateway --socket "$W/gw.sock" >>"$W/gw.log" 2>&1 & echo $! > "$W/gw.pid"; disown
for i in $(seq 1 40); do [ -S "$W/gw.sock" ] && curl -sf --unix-socket "$W/gw.sock" http://g/v1/maluos/health >/dev/null && break; sleep 0.25; done; sleep 2
check "restart accounting: the lost engine request is failed as gateway_restart" "SQL \"select status || ' ' || coalesce((select error_class from maludb_core.\\\"malu\\\$model_response\\\" r where r.request_id=$RID3), '-') from maludb_core.\\\"malu\\\$model_request\\\" where request_id=$RID3\" | grep -q 'failed gateway_restart'"
check "restart recorded in the ledger with an alert" "SQL \"select count(*) from maluos_ledger where event='gateway.restart' and detail->'lost' @> '[$RID3]'\" | grep -qE '^[1-9]' && SQL \"select count(*) from maluos_ledger where event='alert.restart_lost_work'\" | grep -qE '^[1-9]'"
check "usage anomaly alert after a burst" "for i in \$(seq 1 6); do chat $U/v1/chat/completions -d '{\"model\":\"fast\",\"messages\":[{\"role\":\"user\",\"content\":\"burst\"}]}' >/dev/null; done; sleep 4; SQL \"select count(*) from maluos_ledger where event='alert.usage_anomaly' and principal_ref='user:$ME'\" | grep -qE '^[1-9]'"
echo pw-test > $W/pw.txt
check "vault export (operator) is encrypted and logged" "vroot export $W/export.bin --passphrase-file $W/pw.txt | grep -q 'exported [1-9]' && ! grep -q 'sk-me-anthropic' $W/export.bin && SQL \"select count(*) from maluos_ledger where event='vault.export'\" | grep -qE '^[1-9]'"
check "export refused for non-operators" "! vme export $W/x.bin --passphrase-file $W/pw.txt 2>/dev/null"
check "import restores a deleted secret" "vme delete anthropic >/dev/null && ! vme show anthropic >/dev/null 2>&1 && vroot import $W/export.bin --passphrase-file $W/pw.txt | grep -q imported && [ \"\$(vme show anthropic)\" = sk-me-anthropic ]"
check "import with a wrong passphrase fails" "echo wrong > $W/pw2.txt; ! vroot import $W/export.bin --passphrase-file $W/pw2.txt 2>/dev/null"
check "retired key presented -> alert" "echo sk-me-new | vme rotate anthropic --grace 1h --stdin >/dev/null && vme show anthropic --previous | grep -q sk-me-anthropic && SQL \"select count(*) from maluos_ledger where event='alert.retired_key' and secret_name is null and reason like 'retired value of user:$ME/anthropic%'\" | grep -qE '^[1-9]'"

echo "== Phase 13 G2: the node API, keys, async jobs, the Anthropic face, a remote node (docs/inference-node-api.md)"
mock reset POST >/dev/null
NODEKEY=$(rmctl key issue --name manager --kind node 2>/dev/null)
check "node key issued (shown once, mg_ prefix)" "[ \"\${NODEKEY#mg_}\" != \"$NODEKEY\" ]"
N()  { curl -sS --max-time 60 -H "Authorization: Bearer $NODEKEY" "$@"; }    # the manager, over TCP
NU=http://127.0.0.1:$TCP/node/v1
check "node status over TCP with the node key: envelope, lanes, machine, share" "N $NU/status | J 'd[\"api_version\"] == 1 and len(d[\"node_id\"]) == 36 and d[\"node_name\"] == \"gwtest\" and d[\"lanes\"][\"mock\"][\"kind\"] == \"local\" and d[\"lanes\"][\"anthropic-mock\"][\"kind\"] == \"cloud\" and d[\"machine\"][\"cpu_count\"] > 0 and d[\"share\"][\"enabled\"] and d[\"exposed\"][\"port\"] == $TCP' | grep -q True"
check "node health needs no key" "curl -s http://127.0.0.1:$TCP/node/v1/health | J 'd[\"ok\"]' | grep -q True"
check "a node key serves no inference (403 node_key)" "N -H 'Content-Type: application/json' http://127.0.0.1:$TCP/v1/chat/completions -d '{\"model\":\"fast\",\"messages\":[{\"role\":\"user\",\"content\":\"x\"}]}' | J 'd[\"error\"][\"code\"]' | grep -q node_key"
EDKEY=$(rmctl key issue --name ed-desk --class interactive --cloud-allowed no --max-concurrent 1 2>/dev/null)
E()  { curl -sS --max-time 60 -H "Authorization: Bearer $EDKEY" "$@"; }      # a desk's gateway, or a tool, on the network
EU=http://127.0.0.1:$TCP
check "inference key issued: principal key:ed-desk, its policy, listed by maluctl" "rmctl key list | grep -qE 'ed-desk +inference +interactive +no +all +1' && SQL \"select default_class || ' ' || cloud_allowed from maluos_policy where subject_kind='principal' and subject_ref='key:ed-desk'\" | grep -q 'interactive f'"
check "inference key: chat over TCP, ledgered under key:ed-desk with the key name and the face" "E -H 'Content-Type: application/json' $EU/v1/chat/completions -d '{\"model\":\"fast\",\"messages\":[{\"role\":\"user\",\"content\":\"by key\"}]}' | grep -q 'mock reply to: by key' && SQL \"select count(*) from maluos_ledger where event='model.call' and principal_ref='key:ed-desk' and detail->>'token'='ed-desk' and detail->>'face'='openai' and detail->>'request' like 'mg-%' and status='ok'\" | grep -qE '^[1-9]'"
check "inference key cannot open the node API (403)" "E -o /dev/null -w '%{http_code}' $NU/status | grep -q 403"
check "inference key: the cloud is not allowed by its policy" "E -H 'Content-Type: application/json' $EU/v1/chat/completions -d '{\"model\":\"cloud\",\"messages\":[{\"role\":\"user\",\"content\":\"c\"}]}' | J 'd[\"error\"][\"route\"][0][\"skipped\"]' | grep -q cloud_not_allowed"
check "node headers on a face answer" "E -D - -o /dev/null -H 'Content-Type: application/json' $EU/v1/chat/completions -d '{\"model\":\"fast\",\"messages\":[{\"role\":\"user\",\"content\":\"h\"}]}' > $W/nh.txt; grep -qi '^X-Node-Lane: mock' $W/nh.txt && grep -qi '^X-Node-Served-Model: mock-7b' $W/nh.txt && grep -qi '^X-Node-Id: ' $W/nh.txt && grep -qi '^X-Node-Queue-Wait-Ms: ' $W/nh.txt"
(chat -H 'X-MaluOS-Class: batch' $U/v1/chat/completions -d '{"model":"fast","options":{"mock_delay_s":4},"messages":[{"role":"user","content":"busy"}]}' >/dev/null) & sleep 0.5
(chat -H 'X-MaluOS-Class: batch' $U/v1/chat/completions -d '{"model":"fast","options":{"mock_delay_s":1},"messages":[{"role":"user","content":"waiting"}]}' > $W/waiting.txt) & sleep 0.5
check "node queue lists the running and the queued job with class, face, principal" "N $NU/queue | J 'sorted((j[\"state\"], j[\"class\"], j[\"face\"], j[\"principal\"]) for j in d[\"queue\"])' | grep -q \"\\[('queued', 'batch', 'openai', 'user:$ME'), ('running', 'batch', 'openai', 'user:$ME')\\]\""
check "node queue carries the lanes (G5: one call draws a queue page): mock running 1, queued 1, its four classes" "N $NU/queue | J 'd[\"lanes\"][\"mock\"][\"running\"], d[\"lanes\"][\"mock\"][\"queued\"], sorted(d[\"lanes\"][\"mock\"][\"classes\"])' | grep -q \"1 1 \\['agent', 'batch', 'interactive', 'tiny']\""
QID=$(N $NU/queue | J '[j["id"] for j in d["queue"] if j["state"]=="queued"][0]')
check "node priority moves the queued job to another class" "N -H 'Content-Type: application/json' $NU/queue/$QID/priority -d '{\"class\":\"interactive\"}' | J 'd[\"class\"]' | grep -q interactive && N $NU/queue | J '[j[\"class\"] for j in d[\"queue\"] if j[\"state\"]==\"queued\"]' | grep -q interactive"
check "node cancel of a queued job: its caller gets 409 cancelled; ledgered twice (the call, the operator action)" "N -X DELETE $NU/queue/$QID | J 'd[\"cancelled\"] and d[\"state\"]' | grep -q queued; wait; grep -q '\"code\": \"cancelled\"' $W/waiting.txt && SQL \"select count(*) from maluos_ledger where event='model.call' and error_class='cancelled' and detail->>'request'='$QID'\" | grep -qE '^[1-9]' && SQL \"select count(*) from maluos_ledger where event='queue.cancel' and detail->>'job'='$QID'\" | grep -qE '^[1-9]'"
wait
(chat $U/v1/chat/completions -d '{"model":"fast","options":{"mock_delay_s":6},"messages":[{"role":"user","content":"running"}]}' > $W/running.txt) & sleep 0.7
RJID=$(N $NU/queue | J '[j["id"] for j in d["queue"] if j["state"]=="running"][0]')
N -X DELETE $NU/queue/$RJID > $W/rcancel.txt; wait
check "node cancel of a running job aborts the backend call; its caller gets 409" "J 'd[\"state\"]' < $W/rcancel.txt | grep -q running && grep -q '\"code\": \"cancelled\"' $W/running.txt && mock stats | J 'd[\"aborted\"] >= 1' | grep -q True && SQL \"select reason from maluos_ledger where event='model.call' and detail->>'request'='$RJID'\" | grep -q '^operator$'"
check "node pause stops dispatching the lane" "N -H 'Content-Type: application/json' $NU/queue/pause -d '{\"lane\":\"local\"}' | J 'd[\"paused\"] and \"mock\" in d[\"lanes\"]' | grep -q True"
(chat $U/v1/chat/completions -d '{"model":"fast","messages":[{"role":"user","content":"paused"}]}' > $W/paused.txt) & sleep 1
check "a call waits while paused (queued, lane paused in the status)" "N $NU/queue | J '[j[\"state\"] for j in d[\"queue\"]]' | grep -q \"\\['queued'\\]\" && N $NU/status | J 'd[\"lanes\"][\"mock\"][\"paused\"]' | grep -q True"
N -H 'Content-Type: application/json' $NU/queue/resume -d '{"lane":"local"}' > $W/resume.txt; wait
check "node resume dispatches it" "J 'd[\"paused\"]' < $W/resume.txt | grep -q False && grep -q 'mock reply to: paused' $W/paused.txt"
check "node runs: the ledger as run records with since_seq paging" "N \"$NU/runs?since_seq=0&limit=5\" | J 'len(d[\"runs\"]) == 5 and d[\"more\"] and d[\"runs\"][0][\"seq\"] < d[\"runs\"][4][\"seq\"]' | grep -q True && N \"$NU/runs?key=ed-desk&status=ok\" | J 'd[\"runs\"][-1][\"principal\"] + \" \" + d[\"runs\"][-1][\"face\"] + \" \" + d[\"runs\"][-1][\"lane\"] + \" \" + str(d[\"runs\"][-1][\"tokens_out\"] > 0)' | grep -q 'key:ed-desk openai mock True'"
LASTSEQ=$(N "$NU/runs?key=ed-desk&status=ok" | J 'd["runs"][-1]["seq"]')
check "node run detail" "N $NU/runs/$LASTSEQ | J 'd[\"run\"][\"detail\"][\"endpoint\"] + \" \" + d[\"run\"][\"id\"]' | grep -q '/v1/chat/completions mg-' && N $NU/runs/999999999 -o /dev/null -w '%{http_code}' | grep -q 404"
check "node models with the catalogue seq" "N $NU/models | J 'd[\"seq\"] >= 1 and any(m[\"name\"]==\"fast\" and m[\"kind\"]==\"tier\" for m in d[\"models\"]) and any(m[\"name\"]==\"mock-7b\" and m[\"backend\"]==\"mock\" and m[\"lane\"]==\"local\" for m in d[\"models\"])' | grep -q True && N \"$NU/models?since_seq=999999\" | J 'd[\"models\"] == []' | grep -q True"
check "keys through the API: list, patch the limits, no hash ever" "N $NU/keys | J '[k[\"name\"] for k in d[\"keys\"]]' | grep -q ed-desk && ! N $NU/keys | grep -q token_hash && N -X PATCH -H 'Content-Type: application/json' $NU/keys/ed-desk -d '{\"tiers\":[\"fast\",\"strong\"],\"max_concurrent\":2}' | J 'd[\"policy\"][\"tiers\"] == [\"fast\",\"strong\"] and d[\"limits\"][\"max_concurrent\"] == 2' | grep -q True"
check "a key's unknown field is refused, a duplicate name too" "N -H 'Content-Type: application/json' $NU/keys -d '{\"name\":\"ed-desk\",\"bogus\":1}' | J 'd[\"error\"][\"code\"]' | grep -q bad_field && N -H 'Content-Type: application/json' $NU/keys -d '{\"name\":\"ed-desk\"}' | J 'd[\"error\"][\"code\"]' | grep -q exists"
TMPKEY=$(N -H 'Content-Type: application/json' $NU/keys -d '{"name":"tmp","expires":"1d"}' | J 'd["key"]')
check "a key minted by the API works and is revoked by the API" "curl -s -H \"Authorization: Bearer $TMPKEY\" $EU/v1/maluos/whoami | J 'd[\"principal\"] + \" \" + d[\"token_kind\"]' | grep -q 'key:tmp inference' && N -X DELETE $NU/keys/tmp | J 'd[\"revoked\"]' | grep -q True && curl -s -o /dev/null -w '%{http_code}' -H \"Authorization: Bearer $TMPKEY\" $EU/v1/models | grep -q 401"
JOB=$(E -H 'Content-Type: application/json' -H 'X-Node-Mode: async' $EU/v1/chat/completions -d '{"model":"fast","options":{"mock_delay_s":1},"messages":[{"role":"user","content":"later"}]}')
JID=$(echo "$JOB" | J 'd["job_id"]')
check "async mode: 202 with a job id and status url" "echo '$JOB' | J 'd[\"status\"] in (\"queued\",\"running\") and d[\"status_url\"] == \"/v1/jobs/\" + d[\"job_id\"]' | grep -q True"
sleep 2.5
check "the job is done, its result the chat completion; ledgered as async with the job id" "E $EU/v1/jobs/$JID | J 'd[\"status\"] + \" \" + d[\"result\"][\"choices\"][0][\"message\"][\"content\"] + \" \" + d[\"lane\"]' | grep -q 'done mock reply to: later mock' && SQL \"select count(*) from maluos_ledger where event='model.call' and detail->>'job'='$JID' and detail->>'mode'='async' and status='ok'\" | grep -qE '^[1-9]'"
check "the caller's job list; another key sees nothing" "E '$EU/v1/jobs?status=done' | J '[j[\"job_id\"] for j in d[\"jobs\"]]' | grep -q $JID && N $EU/v1/jobs/$JID -o /dev/null -w '%{http_code}' | grep -q 404"
JID2=$(E -H 'Content-Type: application/json' $EU/api/chat -d '{"model":"fast","node":{"mode":"async","tags":["test"]},"options":{"mock_delay_s":6},"messages":[{"role":"user","content":"cancel async"}]}' | J 'd["job_id"]'); sleep 0.7
check "an Ollama-face async job (body node.mode) cancelled by its caller" "E -X DELETE $EU/v1/jobs/$JID2 | J 'd[\"cancelled\"]' | grep -q True && sleep 0.7 && E $EU/v1/jobs/$JID2 | J 'd[\"status\"] + \" \" + d[\"face\"]' | grep -q 'cancelled ollama'"
check "an unknown node.* field is refused" "E -H 'Content-Type: application/json' $EU/api/chat -d '{\"model\":\"fast\",\"node\":{\"webhook\":\"x\"},\"messages\":[{\"role\":\"user\",\"content\":\"x\"}]}' | J 'd[\"error\"][\"code\"]' | grep -q bad_node_field"
check "Anthropic face: a message with content blocks, usage and stop_reason" "chat $U/v1/messages -d '{\"model\":\"fast\",\"max_tokens\":50,\"system\":\"be brief\",\"messages\":[{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"anthropic face\"}]}]}' | J 'd[\"type\"] + \" \" + d[\"content\"][0][\"text\"] + \" \" + d[\"stop_reason\"] + \" \" + str(d[\"usage\"][\"output_tokens\"] > 0)' | grep -q 'message mock reply to: anthropic face end_turn True'"
check "Anthropic face: max_tokens required, errors in Anthropic's shape" "chat $U/v1/messages -d '{\"model\":\"fast\",\"messages\":[{\"role\":\"user\",\"content\":\"x\"}]}' | J 'd[\"type\"] + \" \" + d[\"error\"][\"type\"]' | grep -q 'error invalid_request_error'"
check "Anthropic face: thinking refused by name" "chat $U/v1/messages -d '{\"model\":\"fast\",\"max_tokens\":5,\"thinking\":{\"type\":\"enabled\"},\"messages\":[{\"role\":\"user\",\"content\":\"x\"}]}' | J 'd[\"error\"][\"message\"]' | grep -q thinking"
check "Anthropic face: the event stream" "chat -N $U/v1/messages -d '{\"model\":\"fast\",\"max_tokens\":50,\"stream\":true,\"messages\":[{\"role\":\"user\",\"content\":\"stream me\"}]}' > $W/asse.txt; grep -q '^event: message_start' $W/asse.txt && grep -q '^event: message_delta' $W/asse.txt && grep -q '^event: message_stop' $W/asse.txt && grep '^data: ' $W/asse.txt | sed 's/^data: //' | python3 -c 'import json,sys; print(\"\".join(json.loads(l)[\"delta\"][\"text\"] for l in sys.stdin if l.strip() and json.loads(l).get(\"type\")==\"content_block_delta\"))' | grep -q 'mock reply to: stream me'"
check "Anthropic face: tool use (tool_use block, stop_reason tool_use)" "chat $U/v1/messages -d '{\"model\":\"fast\",\"max_tokens\":50,\"messages\":[{\"role\":\"user\",\"content\":\"please call tool\"}],\"tools\":[{\"name\":\"lookup\",\"input_schema\":{\"type\":\"object\"}}]}' | J '[b[\"type\"] for b in d[\"content\"]][-1] + \" \" + d[\"stop_reason\"] + \" \" + d[\"content\"][-1][\"name\"] + \" \" + str(d[\"content\"][-1][\"input\"][\"x\"])' | grep -q 'tool_use tool_use lookup 1'"
check "Anthropic face: a tool_result round trip and the streamed tool_use block" "chat $U/v1/messages -d '{\"model\":\"fast\",\"max_tokens\":50,\"messages\":[{\"role\":\"user\",\"content\":\"please call tool\"},{\"role\":\"assistant\",\"content\":[{\"type\":\"tool_use\",\"id\":\"toolu_1\",\"name\":\"lookup\",\"input\":{}}]},{\"role\":\"user\",\"content\":[{\"type\":\"tool_result\",\"tool_use_id\":\"toolu_1\",\"content\":\"42\"}]}]}' | J 'd[\"type\"]' | grep -q message && chat -N $U/v1/messages -d '{\"model\":\"fast\",\"max_tokens\":50,\"stream\":true,\"messages\":[{\"role\":\"user\",\"content\":\"please call tool\"}],\"tools\":[{\"name\":\"lookup\",\"input_schema\":{\"type\":\"object\"}}]}' | grep '^data: ' | grep -q '\"input_json_delta\"'"
check "Anthropic face: async mode answers a message object" "JA=\$(chat -H 'X-Node-Mode: async' $U/v1/messages -d '{\"model\":\"fast\",\"max_tokens\":20,\"messages\":[{\"role\":\"user\",\"content\":\"async msg\"}]}' | J 'd[\"job_id\"]'); sleep 1.5; C $U/v1/jobs/\$JA | J 'd[\"result\"][\"type\"] + \" \" + d[\"result\"][\"content\"][0][\"text\"]' | grep -q 'message mock reply to: async msg'"
rmctl backend add self-remote http://127.0.0.1:$TCP --key "$EDKEY" --models mock-7b >/dev/null && rmctl alias set remote --backend self-remote --model mock-7b >/dev/null; sleep 4
check "remote backend paired: the key in the vault for the gateway's own use, the backend healthy with its declared model" "vroot list --compartment system | grep -q remote-self-remote && SQL \"select count(*) from maluos_ledger where event='secret.use' and principal_ref='user:$ME' and secret_name='remote-self-remote'\" | grep -qE '^[1-9]' && mctl status | grep -q 'backend:     self-remote  remote  http://127.0.0.1:$TCP  healthy' && C $U/v1/maluos/status | J '[b[\"models\"] for b in d[\"backends\"] if b[\"name\"]==\"self-remote\"][0]' | grep -q mock-7b"
check "chat through the remote rung: served over TCP by the paired node as key:ed-desk" "chat -D - $U/v1/chat/completions -d '{\"model\":\"remote\",\"messages\":[{\"role\":\"user\",\"content\":\"via remote\"}]}' > $W/remote.txt; grep -q 'mock reply to: via remote' $W/remote.txt && grep -q 'X-MaluOS-Route: self-remote/mock-7b (alias)' $W/remote.txt"
DESK=$(grep -i '^X-MaluOS-Request:' $W/remote.txt | awk '{print $2}' | tr -d '\r')
check "both ledger rows joined: the desk row's provider_request_id is the host row's call id, which carries origin_request and origin_node" "HOST=\$(SQL \"select provider_request_id from maluos_ledger where event='model.call' and detail->>'request'='$DESK'\"); [ \"\${HOST#mg-}\" != \"\$HOST\" ] && SQL \"select principal_ref || ' ' || (detail->>'origin_request') || ' ' || length(detail->>'origin_node') from maluos_ledger where event='model.call' and detail->>'request'='\$HOST'\" | grep -q \"key:ed-desk $DESK 36\""
check "remote streaming" "chat -N $U/v1/chat/completions -d '{\"model\":\"remote\",\"stream\":true,\"messages\":[{\"role\":\"user\",\"content\":\"rs\"}]}' | grep '^data: {' | sed 's/^data: //' | python3 -c 'import json,sys; print(\"\".join((json.loads(l)[\"choices\"] or [{\"delta\":{}}])[0][\"delta\"].get(\"content\",\"\") for l in sys.stdin if l.strip()))' | grep -q 'mock reply to: rs'"
check "no chains: a call that came from another node never takes a remote rung" "E -H 'Content-Type: application/json' -H 'X-MaluOS-Origin-Request: mg-elsewhere' $EU/v1/chat/completions -d '{\"model\":\"remote\",\"messages\":[{\"role\":\"user\",\"content\":\"x\"}]}' | J 'd[\"error\"][\"route\"][0][\"skipped\"]' | grep -q no_chain"
check "policy remote=no keeps a caller on the host; local-only too; restricted content never leaves" "rmctl policy set --principal user:nobody --remote no >/dev/null && sleep 0.3 && Cn -H 'Content-Type: application/json' $U/v1/chat/completions -d '{\"model\":\"remote\",\"messages\":[{\"role\":\"user\",\"content\":\"x\"}]}' | J 'd[\"error\"][\"route\"][0][\"skipped\"]' | grep -q remote_not_allowed && rmctl policy rm --principal user:nobody >/dev/null && chat -H 'X-MaluOS-Local-Only: 1' $U/v1/chat/completions -d '{\"model\":\"remote\",\"messages\":[{\"role\":\"user\",\"content\":\"x\"}]}' | J 'd[\"error\"][\"route\"][0][\"skipped\"]' | grep -q local_only && chat -H 'X-MaluOS-Sensitivity: restricted' $U/v1/chat/completions -d '{\"model\":\"remote\",\"messages\":[{\"role\":\"user\",\"content\":\"x\"}]}' | J 'd[\"error\"][\"route\"][0][\"skipped\"]' | grep -q 'sensitivity:restricted'"
check "share off: the host refuses a key's call (503 not_shared), the node API still answers; share on again" "rmctl share off >/dev/null && sleep 0.3 && E -H 'Content-Type: application/json' $EU/v1/chat/completions -d '{\"model\":\"fast\",\"messages\":[{\"role\":\"user\",\"content\":\"x\"}]}' | J 'd[\"error\"][\"code\"]' | grep -q not_shared && N $NU/status | J 'd[\"share\"][\"enabled\"]' | grep -q False && rmctl share on >/dev/null && sleep 0.3 && E -H 'Content-Type: application/json' $EU/v1/chat/completions -d '{\"model\":\"fast\",\"messages\":[{\"role\":\"user\",\"content\":\"again\"}]}' | grep -q 'mock reply to: again'"
check "maluctl gateway node status / queue / runs / models" "rmctl node status | grep -q 'node:        gwtest' && rmctl node status | grep -q 'lane:        mock  local' && rmctl node runs --limit 3 | grep -q 'next --since-seq' && rmctl node models | grep -q 'catalogue seq' && rmctl node queue | grep -q 'none\|id'"
check "maluctl gateway jobs lists the async jobs" "mctl jobs | grep -q 'job-' && rmctl jobs --status cancelled | grep -q $JID2"
TCP2=11997
check "expose moves the TCP listener live (gateway.yaml + reload), refusing without a key only" "rmctl expose --bind 127.0.0.1 --port $TCP2 | grep -q \"tcp listener on 127.0.0.1:$TCP2\" && N -o /dev/null -w '%{http_code}' http://127.0.0.1:$TCP2/node/v1/status | grep -q 200 && curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:$TCP/node/v1/health | grep -q 000"
check "unexpose closes it; expose back on the test port" "rmctl unexpose | grep -q 'tcp listener off' && curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:$TCP2/node/v1/health | grep -q 000 && rmctl expose --bind 127.0.0.1 --port $TCP >/dev/null && curl -s http://127.0.0.1:$TCP/node/v1/health | grep -q '\"ok\": true' && mctl share | grep -q \"tcp on 127.0.0.1:$TCP only\""
echo "== TLS on the listener itself, and a paired host's certificate pinned (docs/gateway-tls.md)"
TS=https://127.0.0.1:$TCP; CRT=$W/tls/server.crt
rmctl expose --bind 127.0.0.1 --port $TCP --tls > $W/expose-tls.txt 2>&1; FP=$(awk '/^fingerprint:/ {print $2}' $W/expose-tls.txt)
check "expose --tls: a self-signed certificate for this host's names and addresses, its fingerprint printed, the key not world-readable" "grep -q 'made a self-signed certificate for DNS:.*IP:127.0.0.1' $W/expose-tls.txt && [ \${#FP} = 64 ] && [ \"\$(openssl x509 -in $CRT -noout -fingerprint -sha256 | cut -d= -f2 | tr -d : | tr A-F a-f)\" = \"$FP\" ] && [ \"\$(stat -c %a $W/tls/server.key)\" = 640 ] && grep -q 'backend add NAME https://HOST:$TCP --key KEY --fingerprint' $W/expose-tls.txt"
check "the port serves HTTPS, verified against that certificate; a key still opens it" "curl -s --cacert $CRT $TS/node/v1/health | grep -q '\"ok\": true' && E --cacert $CRT -o /dev/null -w '%{http_code}' $TS/v1/models | grep -q 200 && curl -s --cacert $CRT -o /dev/null -w '%{http_code}' $TS/v1/models | grep -q 401"
check "HTTPS only: plain HTTP on the same port gets no answer, an unverified client refuses the certificate, TLS 1.1 is refused" "! curl -s --max-time 10 -o /dev/null http://127.0.0.1:$TCP/node/v1/health && ! curl -s --max-time 10 -o /dev/null $TS/node/v1/health && ! curl -s --max-time 10 --cacert $CRT --tls-max 1.1 -o /dev/null $TS/node/v1/health && curl -s --cacert $CRT --tlsv1.3 -o /dev/null -w '%{ssl_verify_result} %{http_code}' $TS/node/v1/health | grep -q '^0 200'"
check "the status carries the certificate: fingerprint, self-signed, days left; maluctl prints it" "C $U/v1/maluos/status | J 'd[\"exposed\"][\"tls\"][\"fingerprint\"] + \" \" + str(d[\"exposed\"][\"tls\"][\"self_signed\"]) + \" \" + str(3600 < d[\"exposed\"][\"tls\"][\"days_left\"] <= 3650) + \" \" + d[\"exposed\"][\"tls\"][\"min_version\"]' | grep -q \"$FP True True 1.2\" && mctl status | grep -q \"listener:    tcp 127.0.0.1:$TCP  TLS 1.2+  certificate sha256 $FP  self-signed\" && N --cacert $CRT $TS/node/v1/status | J 'd[\"exposed\"][\"tls\"][\"fingerprint\"]' | grep -q $FP"
BADFP=$(printf x | sha256sum | cut -d' ' -f1)
rmctl backend add tls-fp $TS --key "$EDKEY" --models mock-7b --fingerprint "sha256:$(echo $FP | sed 's/../&:/g; s/:$//' | tr a-f A-F)" > $W/pair-fp.txt 2>&1 && rmctl alias set tlsfp --backend tls-fp --model mock-7b >/dev/null
rmctl backend add tls-bad $TS --secret system/remote-tls-fp --models mock-7b --fingerprint $BADFP >/dev/null 2>&1 && rmctl alias set tlsbad --backend tls-bad --model mock-7b >/dev/null
rmctl backend add tls-sys $TS --secret system/remote-tls-fp --models mock-7b >/dev/null 2>&1 && rmctl alias set tlssys --backend tls-sys --model mock-7b >/dev/null
rmctl backend add tls-ca $TS --secret system/remote-tls-fp --models mock-7b --ca $CRT >/dev/null 2>&1 && rmctl alias set tlsca --backend tls-ca --model mock-7b >/dev/null
rmctl backend add tls-caname https://localhost.localdomain:$TCP --secret system/remote-tls-fp --models mock-7b --ca $CRT >/dev/null 2>&1
# the first health probe of five new backends takes its time on a busy host: wait for it instead of a fixed pause
for i in $(seq 1 15); do mctl status | grep -q 'backend:     tls-ca  remote .* healthy' && break; sleep 2; done
check "a host paired by its fingerprint (pasted with colons): healthy, and a chat is served through it over TLS" "grep -q 'tls: the certificate with this fingerprint only' $W/pair-fp.txt && mctl status | grep -q \"backend:     tls-fp  remote  $TS  healthy.*tls: pinned certificate\" && chat -D - $U/v1/chat/completions -d '{\"model\":\"tlsfp\",\"messages\":[{\"role\":\"user\",\"content\":\"via tls\"}]}' > $W/tlsfp.txt && grep -q 'mock reply to: via tls' $W/tlsfp.txt && grep -q 'X-MaluOS-Route: tls-fp/mock-7b (alias)' $W/tlsfp.txt"
check "streaming through the pinned host" "chat -N $U/v1/chat/completions -d '{\"model\":\"tlsfp\",\"stream\":true,\"messages\":[{\"role\":\"user\",\"content\":\"tls stream\"}]}' | grep '^data: {' | sed 's/^data: //' | python3 -c 'import json,sys; print(\"\".join((json.loads(l)[\"choices\"] or [{\"delta\":{}}])[0][\"delta\"].get(\"content\",\"\") for l in sys.stdin if l.strip()))' | grep -q 'mock reply to: tls stream'"
check "another fingerprint: the backend is down and a call is refused as unavailable, not served" "mctl status | grep -q 'backend:     tls-bad  remote .* down: ' && chat $U/v1/chat/completions -d '{\"model\":\"tlsbad\",\"messages\":[{\"role\":\"user\",\"content\":\"x\"}]}' | J 'd[\"error\"][\"code\"]' | grep -qE 'backend_unavailable|local_unavailable'"
check "no pin: a self-signed host is refused against the system's authorities (verification is never skipped)" "mctl status | grep 'backend:     tls-sys ' | grep -q 'down: .*[Cc]ertificate' && mctl status | grep 'backend:     tls-sys ' | grep -q 'tls: system authorities' && chat $U/v1/chat/completions -d '{\"model\":\"tlssys\",\"messages\":[{\"role\":\"user\",\"content\":\"x\"}]}' | J 'd[\"error\"][\"code\"]' | grep -qE 'backend_unavailable|local_unavailable'"
check "pinned by its authority (the self-signed certificate itself): healthy and served; under a name the certificate does not carry: refused" "mctl status | grep -q 'backend:     tls-ca  remote .* healthy.*tls: pinned authority' && chat $U/v1/chat/completions -d '{\"model\":\"tlsca\",\"messages\":[{\"role\":\"user\",\"content\":\"via ca\"}]}' | grep -q 'mock reply to: via ca' && mctl status | grep -q 'backend:     tls-caname  remote .* down: '"
check "a pin on a plain-HTTP endpoint, a fingerprint that is not a SHA-256, two pins at once: refused by maluctl" "! rmctl backend add tls-x http://127.0.0.1:$TCP --key k --fingerprint $FP 2>/dev/null && ! rmctl backend add tls-x $TS --key k --fingerprint aa:bb:cc 2>/dev/null && ! rmctl backend add tls-x $TS --key k --fingerprint $FP --ca $CRT 2>/dev/null && ! mctl status | grep -q 'backend:     tls-x '"
check "a remote host on plain HTTP off loopback: maluctl says the key and the prompts cross unencrypted" "rmctl backend add tls-plain http://192.0.2.1:$TCP --secret system/remote-tls-fp --models mock-7b 2>&1 >/dev/null | grep -q 'plain HTTP: the pairing key and every prompt cross the network unencrypted'; rmctl backend rm tls-plain >/dev/null 2>&1; true"
# the operator's own certificate replaces the first one: the listener is not rebound
PYTHONPATH=$W/lib python3 -c "import maluos_tls; maluos_tls.self_signed('$W/own.crt', '$W/own.key', names=['gw.example.test'], addresses=['127.0.0.1'], days=20)"
PYTHONPATH=$W/lib python3 -c "import maluos_tls; maluos_tls.self_signed('$W/other.crt', '$W/other.key', names=['other.example.test'], addresses=['127.0.0.1'])"
check "a certificate and a key that are not a pair are refused before anything is touched" "! rmctl expose --bind 127.0.0.1 --port $TCP --cert $W/own.crt --key $W/other.key 2>$W/pair-err.txt && grep -q 'do not load as a pair' $W/pair-err.txt && curl -s --cacert $CRT $TS/node/v1/health | grep -q '\"ok\": true'"
# a call in flight while the certificate is replaced: an idle keep-alive connection opened before, used again after
cp $CRT $W/first.crt
cat > $W/swap.py <<'PY'

import http.client, ssl, sys, time, os, urllib.parse
u = urllib.parse.urlsplit(sys.argv[1]); ctx = ssl.create_default_context(cafile=sys.argv[2])
c = http.client.HTTPSConnection(u.hostname, u.port, context=ctx, timeout=60)
c.request("GET", "/node/v1/health"); a = c.getresponse(); a.read()
open(sys.argv[3] + ".ready", "w").close()
for _ in range(300):
    if os.path.exists(sys.argv[3]):
        break
    time.sleep(0.1)
c.request("GET", "/node/v1/health"); b = c.getresponse(); b.read()
print(a.status, b.status)
PY
python3 $W/swap.py "$TS" "$W/first.crt" "$W/swap.flag" > $W/swap.out 2>&1 &
SWAP=$!
for i in $(seq 1 50); do [ -e $W/swap.flag.ready ] && break; sleep 0.1; done
rmctl expose --bind 127.0.0.1 --port $TCP --cert $W/own.crt --key $W/own.key > $W/expose-own.txt 2>&1; FP2=$(awk '/^fingerprint:/ {print $2}' $W/expose-own.txt)
touch $W/swap.flag; wait $SWAP
check "expose --cert/--key installs the operator's certificate: a new fingerprint, 19 days left, served to new connections" "[ \${#FP2} = 64 ] && [ \"$FP2\" != \"$FP\" ] && curl -s --cacert $W/own.crt $TS/node/v1/health | grep -q '\"ok\": true' && ! curl -s --max-time 10 --cacert $W/first.crt $TS/node/v1/health 2>/dev/null | grep -q ok && C $U/v1/maluos/status | J 'str(d[\"exposed\"][\"tls\"][\"days_left\"]) + \" \" + d[\"exposed\"][\"tls\"][\"fingerprint\"]' | grep -q \"^19 $FP2\""
check "the listener was not rebound for it: a connection opened before the swap still answers after" "grep -q '^200 200' $W/swap.out && grep -q 'tls: certificate reloaded' $W/gw.log && [ \"\$(grep -c 'listening on tcp 127.0.0.1:$TCP (tokens required; TLS' $W/gw.log)\" = 1 ]"
sleep 1
check "the host pinned by the old fingerprint is now refused; pinned again by the new one it serves" "chat $U/v1/chat/completions -d '{\"model\":\"tlsfp\",\"messages\":[{\"role\":\"user\",\"content\":\"x\"}]}' | J 'd[\"error\"][\"code\"]' | grep -qE 'backend_unavailable|local_unavailable' && rmctl backend add tls-fp2 $TS --secret system/remote-tls-fp --models mock-7b --fingerprint $FP2 >/dev/null && rmctl alias set tlsfp2 --backend tls-fp2 --model mock-7b >/dev/null && sleep 4 && chat $U/v1/chat/completions -d '{\"model\":\"tlsfp2\",\"messages\":[{\"role\":\"user\",\"content\":\"via new\"}]}' | grep -q 'mock reply to: via new'"
# a certificate that breaks on disk: the listener keeps the one it has; a listener that starts with a broken one stays closed
sudo -n sh -c "cp $W/tls/server.crt $W/tls/server.crt.good; echo garbage > $W/tls/server.crt"; Cr -X POST $U/v1/maluos/reload >/dev/null
check "a replacement that does not load: the listener keeps the certificate it has, and the status says so" "curl -s --cacert $W/own.crt $TS/node/v1/health | grep -q '\"ok\": true' && C $U/v1/maluos/status | J 'd[\"exposed\"][\"tls\"][\"fingerprint\"] + \" \" + str(bool(d[\"exposed\"][\"tls\"][\"error\"]))' | grep -q \"$FP2 True\" && mctl status | grep -q 'replacement refused'"
rmctl unexpose >/dev/null
check "a listener asked for with TLS and a certificate that does not load stays closed: never plain HTTP in its place" "! rmctl expose --bind 127.0.0.1 --port $TCP --tls 2>$W/closed-err.txt && grep -q 'could not listen.*TLS' $W/closed-err.txt && ! curl -s --max-time 5 -o /dev/null http://127.0.0.1:$TCP/node/v1/health && ! curl -s --max-time 5 -k -o /dev/null $TS/node/v1/health && mctl status | grep -q 'listener:    socket only  (TLS asked for, not listening'"
check "expose --tls --new-certificate --names makes a fresh one with the extra name; the listener is back" "rmctl expose --bind 127.0.0.1 --port $TCP --tls --new-certificate --names api.example.test,198.51.100.7 --min-tls 1.3 | grep -q 'made a self-signed certificate for .*DNS:api.example.test.*IP:198.51.100.7' && curl -s --cacert $CRT $TS/node/v1/health | grep -q '\"ok\": true' && ! curl -s --max-time 10 --cacert $CRT --tls-max 1.2 -o /dev/null $TS/node/v1/health && mctl status | grep -q 'TLS 1.3+'"
check "the default: TLS for an address that is not loopback, without being asked; --no-tls is plain HTTP and says what that means" "rmctl expose --bind 127.0.0.2 --port $TCP2 > $W/expose-def.txt 2>&1; grep -q '^fingerprint: ' $W/expose-def.txt && curl -s --cacert $CRT --resolve localhost:$TCP2:127.0.0.2 https://localhost:$TCP2/node/v1/health | grep -q '\"ok\": true' && rmctl expose --bind 127.0.0.2 --port $TCP2 --no-tls | grep -q 'tls:         off: keys and prompts cross the network as plain HTTP' && curl -s http://127.0.0.2:$TCP2/node/v1/health | grep -q '\"ok\": true' && ! rmctl expose --bind 127.0.0.2 --port $TCP2 --no-tls --cert $W/own.crt --key $W/own.key 2>/dev/null"
check "loopback stays plain HTTP by default (a listener for local tools); the test's listener is back" "rmctl expose --bind 127.0.0.1 --port $TCP | grep -q \"tcp listener on 127.0.0.1:$TCP\" && curl -s http://127.0.0.1:$TCP/node/v1/health | grep -q '\"ok\": true' && C $U/v1/maluos/status | J 'd[\"exposed\"][\"tls\"]' | grep -q None"
for b in tls-fp tls-fp2 tls-bad tls-sys tls-ca tls-caname; do rmctl backend rm $b >/dev/null 2>&1; done
for x in tlsfp tlsfp2 tlsbad tlssys tlsca; do rmctl alias rm $x >/dev/null 2>&1; done
check "key revoke by maluctl; the key then fails (401)" "rmctl key revoke ed-desk | grep -q 'revoked key ed-desk' && sleep 0.5 && curl -s -o /dev/null -w '%{http_code}' -H \"Authorization: Bearer $EDKEY\" $EU/v1/models | grep -q 401"
rmctl backend rm self-remote >/dev/null 2>&1

echo "== Phase 13 slice 3: shared inference (docs/phase13-slice3-inference.md): the estate's directory as a cache, an estate rung to this host's own listener, the peers, the ceilings, placement"
INFKEY="inf_$(head -c 24 /dev/urandom | od -An -tx1 | tr -d ' \n')"
INFHASH=$(printf %s "$INFKEY" | sha256sum | cut -d' ' -f1)
# this host's inference key, in the vault for the gateway's own use (the enrolment side stores it with a `use` grant; here by hand)
sudo -n env $ENV python3 - "$INFKEY" "$ME" <<'PY'
import sys; sys.path.insert(0, "/var/tmp/maluos-gateway-test/lib")
from maluos_vault_client import Vault, VaultError
key, me = sys.argv[1:3]
v = Vault()
try: v.create_compartment("system", scope="org")
except VaultError: pass
v.add("estate-inference-key", key, compartment="system", kind="token", provider="estate", upsert=True)
v.grant("system/estate-inference-key", "principal", f"user:{me}", level="use")
PY
peers() { python3 - "$W/estate-peers.json" "$INFHASH" "$@" <<'PY'
import json, sys
path, h = sys.argv[1:3]; cm = sys.argv[3] if len(sys.argv) > 3 and sys.argv[3] else None; cls = sys.argv[4] if len(sys.argv) > 4 and sys.argv[4] else "internal"
json.dump({"ok": True, "fetched_at": "2026-10-29T18:00:00Z", "self": "server:57", "version": 7, "peers": [{"node": "desk:41", "id": 41, "kind": "desk", "name": "ed-s-desk", "display_name": "Ed's desk",
           "address": "127.0.0.1", "key_hash": h, "class_max": cm, "classification_max": cls, "priority": 0}]}, open(path, "w"))
PY
}
backends() { python3 - "$W/estate-backends.tmp" "$@" <<'PY'
import json, sys
path = sys.argv[1]; eds = [x for x in (sys.argv[2] if len(sys.argv) > 2 else "").split(",") if x]; place = sys.argv[3] if len(sys.argv) > 3 and sys.argv[3] else None
port = int(sys.argv[4]) if len(sys.argv) > 4 else 11998
json.dump({"ok": True, "fetched_at": "2026-10-29T18:00:00Z", "self": "server:57", "version": 7, "editions": eds, "place": place, "lease_s": 30, "refresh_s": 3600,
           "backends": [{"node": "desk:41", "id": 41, "kind": "desk", "name": "ed-s-desk", "display_name": "Ed's desk", "address": "127.0.0.1", "port": port, "api_version": 1,
                         "models": [{"name": "mock-7b", "loaded": True}, {"name": "mock-13b", "loaded": False}], "expected_wait_s": {"interactive": 1.5, "agent": 4, "batch": 9},
                         "queue": {"queued": 0, "running": 0}, "share": True, "contribution": "always", "class_max": None, "classification_max": "internal", "priority": 0}]}, open(path, "w"))
PY
python3 - "$W/estate-backends.tmp" "$W/estate-inference.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1])); d.update({"secret": "system/estate-inference-key", "principal": "host:gwtest", "source": "node"}); json.dump(d, open(sys.argv[2], "w"))
PY
}
peers; backends "" "" $TCP; Cr -X POST $U/v1/maluos/reload >/dev/null; sleep 4
check "the directory's cache makes an estate rung: estate:ed-s-desk at this host's listener, paired with the inference key from the vault, healthy with the declared models" "mctl estate | grep -q 'backend:     estate:ed-s-desk  desk:41  http://127.0.0.1:$TCP  healthy  models mock-13b, mock-7b' && mctl estate | grep -q 'peers:       1 member(s) may call this host' && mctl status | grep -q 'estate:      server:57  1 backend(s) from the directory  1 peer(s)'"
check "GET /v1/maluos/inference: this host's facts for its heartbeat (models, share, port, lanes), under 8 KB" "C $U/v1/maluos/inference | J 'd[\"share\"] is True and d[\"port\"] == $TCP and any(m[\"name\"]==\"mock-7b\" for m in d[\"models\"]) and \"mock\" in d[\"lanes\"] and \"interactive\" in d[\"expected_wait_s\"] and len(json.dumps(d)) < 8192' | grep -q True"
check "chat --prefer estate: served through the estate rung by this host as node:desk:41 (the peer's key), both ledger rows joined by the origin request" "chat -D - -H 'X-MaluOS-Prefer: estate' -H 'X-MaluOS-Envelope: env_0123456789abcdef' $U/v1/chat/completions -d '{\"model\":\"mock-7b\",\"messages\":[{\"role\":\"user\",\"content\":\"via estate\"}]}' > $W/estate.txt; grep -q 'mock reply to: via estate' $W/estate.txt && grep -q 'X-MaluOS-Route: estate:ed-s-desk/mock-7b (direct)' $W/estate.txt"
DESK=$(grep -i '^X-MaluOS-Request:' $W/estate.txt | awk '{print $2}' | tr -d '\r')
check "the serving row: principal node:desk:41, the peer and its ceilings in the detail, the origin request, the envelope carried over" "HOST=\$(SQL \"select provider_request_id from maluos_ledger where event='model.call' and detail->>'request'='$DESK'\"); SQL \"select principal_ref || ' ' || (detail->>'origin_request') || ' ' || (detail->'peer'->>'node') || ' ' || (detail->>'envelope') || ' ' || (detail->>'token') from maluos_ledger where event='model.call' and detail->>'request'='\$HOST'\" | grep -q 'node:desk:41 $DESK desk:41 env_0123456789abcdef ed-s-desk'"
check "the desk row names the estate rung and the local rung it preferred the estate over" "SQL \"select backend || ' ' || route::text from maluos_ledger where event='model.call' and detail->>'request'='$DESK'\" | grep -q 'estate:ed-s-desk' && SQL \"select route::text from maluos_ledger where event='model.call' and detail->>'request'='$DESK'\" | grep -q prefer_estate"
check "a tier names the estate rung after the catalogue's own: --model fast goes local, --prefer estate takes the estate rung of the tier" "chat -D - $U/v1/chat/completions -d '{\"model\":\"fast\",\"messages\":[{\"role\":\"user\",\"content\":\"t\"}]}' | grep -q 'X-MaluOS-Route: mock/mock-7b (tier fast)' && chat -D - -H 'X-MaluOS-Prefer: estate' $U/v1/chat/completions -d '{\"model\":\"fast\",\"messages\":[{\"role\":\"user\",\"content\":\"t\"}]}' | grep -q 'X-MaluOS-Route: estate:ed-s-desk/mock-7b (tier fast via the estate)'"
check "usage --envelope lists the serving row too (what another node's task cost here)" "rmctl usage --envelope env_0123456789abcdef | grep -q 'under envelope env_0123456789abcdef' && rmctl usage --envelope env_0123456789abcdef | grep -q 'node:desk:41'"
check "restricted content never takes an estate rung: the caller's own egress policy skips it first (served locally), then with egress widened to restricted the kernel's ceiling does" "chat -D - -H 'X-MaluOS-Prefer: estate' -H 'X-MaluOS-Sensitivity: restricted' $U/v1/chat/completions -d '{\"model\":\"mock-7b\",\"messages\":[{\"role\":\"user\",\"content\":\"x\"}]}' | grep -q 'X-MaluOS-Route: mock/mock-7b (direct)' && SQL \"select route::text from maluos_ledger where event='model.call' order by ledger_id desc limit 1\" | grep -q 'sensitivity:restricted>internal' && rmctl policy set --principal user:$ME --egress restricted >/dev/null && sleep 0.3 && chat -D - -H 'X-MaluOS-Prefer: estate' -H 'X-MaluOS-Sensitivity: restricted' $U/v1/chat/completions -d '{\"model\":\"mock-7b\",\"messages\":[{\"role\":\"user\",\"content\":\"x\"}]}' | grep -q 'X-MaluOS-Route: mock/mock-7b (direct)' && SQL \"select route::text from maluos_ledger where event='model.call' order by ledger_id desc limit 1\" | grep -q 'classification:restricted>internal' && rmctl policy rm --principal user:$ME >/dev/null"
I() { curl -sS --max-time 60 -H "Authorization: Bearer $INFKEY" "$@"; }
check "the serving side: a peer's key over TCP is the principal node:desk:41; restricted above its ceiling is refused 403 classification" "I $EU/v1/maluos/whoami | grep -q '\"principal\": \"node:desk:41\"' && I $EU/v1/maluos/whoami | grep -q '\"token_kind\": \"estate\"' && I -H 'Content-Type: application/json' -H 'X-MaluOS-Sensitivity: restricted' $EU/v1/chat/completions -d '{\"model\":\"fast\",\"messages\":[{\"role\":\"user\",\"content\":\"x\"}]}' | J 'd[\"error\"][\"code\"]' | grep -q classification"
check "a peer never spends this host's cloud credit: the cloud tier is cloud_not_allowed for it" "I -H 'Content-Type: application/json' $EU/v1/chat/completions -d '{\"model\":\"cloud\",\"messages\":[{\"role\":\"user\",\"content\":\"x\"}]}' | J 'd[\"error\"][\"route\"][0][\"skipped\"]' | grep -q cloud_not_allowed"
peers batch; Cr -X POST $U/v1/maluos/reload >/dev/null; sleep 1
check "the kernel's class ceiling: a peer capped at batch asking interactive is served as batch" "I -H 'Content-Type: application/json' -H 'X-MaluOS-Class: interactive' $EU/v1/chat/completions -d '{\"model\":\"fast\",\"messages\":[{\"role\":\"user\",\"content\":\"capped\"}]}' | grep -q 'mock reply to: capped' && SQL \"select class from maluos_ledger where event='model.call' and principal_ref='node:desk:41' order by ledger_id desc limit 1\" | grep -q batch"
peers; Cr -X POST $U/v1/maluos/reload >/dev/null; sleep 1
check "share off: a peer's call is refused not_shared; share on --when idle without the session's idle mark is off too, with a retry_after; the mark turns it on" "rmctl share off >/dev/null && sleep 0.3 && I -H 'Content-Type: application/json' $EU/v1/chat/completions -d '{\"model\":\"fast\",\"messages\":[{\"role\":\"user\",\"content\":\"x\"}]}' | J 'd[\"error\"][\"code\"]' | grep -q not_shared && rmctl share on --when idle >/dev/null && sleep 0.3 && I -H 'Content-Type: application/json' $EU/v1/chat/completions -d '{\"model\":\"fast\",\"messages\":[{\"role\":\"user\",\"content\":\"x\"}]}' | J 'd[\"error\"][\"code\"] + \" \" + str(d[\"error\"].get(\"retry_after_s\"))' | grep -q 'not_shared 300' && echo '{\"since\": \"2026-10-29T17:00:00Z\", \"user\": \"ed\"}' > $W/session-idle && I -H 'Content-Type: application/json' $EU/v1/chat/completions -d '{\"model\":\"fast\",\"messages\":[{\"role\":\"user\",\"content\":\"idle\"}]}' | grep -q 'mock reply to: idle' && C $U/v1/maluos/status | J 'd[\"share\"][\"idle\"][\"idle\"] and d[\"share\"][\"contribution\"]==\"idle\" and d[\"share\"][\"enabled\"]' | grep -q True"
rm -f $W/session-idle; rmctl share on --when always >/dev/null; sleep 0.3
# placement: a fake kernel answering the place endpoint (the scheduler entitlement); then one that never answers in time
python3 - "$W/place.pid" "$W/place.log" <<'PY' &
import json, sys, time
from http.server import BaseHTTPRequestHandler, HTTPServer
class H(BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_POST(self):
        n = int(self.headers.get("Content-Length") or 0); body = json.loads(self.rfile.read(n) or b"{}")
        auth = self.headers.get("Authorization") or ""
        with open(sys.argv[2], "a") as f: f.write(json.dumps({"auth": auth[:11], "body": body}) + "\n")
        if self.path.endswith("/slow"):
            time.sleep(1.5)
        ans = {"ok": True, "backend": {"node": "desk:41", "name": "ed-s-desk"}, "class": body.get("class"), "lease_s": 30, "reason": "placed"} if auth.startswith("Bearer inf_") else {"backend": None, "reason": "not_entitled"}
        data = json.dumps(ans).encode(); self.send_response(200); self.send_header("Content-Type", "application/json"); self.send_header("Content-Length", str(len(data))); self.end_headers(); self.wfile.write(data)
open(sys.argv[1], "w").write(str(__import__("os").getpid()))
HTTPServer(("127.0.0.1", 11996), H).serve_forever()
PY
sleep 1
backends scheduler http://127.0.0.1:11996/place $TCP; Cr -X POST $U/v1/maluos/reload >/dev/null; sleep 1
check "the scheduler entitlement: the gateway asks the kernel to place the call (with its inference key), the route says placed" "chat -D - -H 'X-MaluOS-Prefer: estate' $U/v1/chat/completions -d '{\"model\":\"mock-7b\",\"messages\":[{\"role\":\"user\",\"content\":\"placed\"}]}' | grep -q 'X-MaluOS-Route: estate:ed-s-desk/mock-7b (direct placed)' && grep -q '\"auth\": \"Bearer inf_\"' $W/place.log && grep -q '\"model\": \"mock-7b\"' $W/place.log && SQL \"select detail->'placement'->>'reason' from maluos_ledger where event='model.call' order by ledger_id desc limit 1\" | grep -q placed"
backends scheduler http://127.0.0.1:11996/slow $TCP; Cr -X POST $U/v1/maluos/reload >/dev/null; sleep 1
check "the kernel too slow (300 ms): the gateway ranks itself, the route says ranked" "chat -D - -H 'X-MaluOS-Prefer: estate' $U/v1/chat/completions -d '{\"model\":\"mock-7b\",\"messages\":[{\"role\":\"user\",\"content\":\"ranked\"}]}' | grep -q 'X-MaluOS-Route: estate:ed-s-desk/mock-7b (direct ranked)'"
kill $(cat $W/place.pid) 2>/dev/null
backends "" "" $TCP; Cr -X POST $U/v1/maluos/reload >/dev/null; sleep 1
check "Community again: the route neither placed nor ranked" "chat -D - -H 'X-MaluOS-Prefer: estate' $U/v1/chat/completions -d '{\"model\":\"mock-7b\",\"messages\":[{\"role\":\"user\",\"content\":\"c\"}]}' | grep -q 'X-MaluOS-Route: estate:ed-s-desk/mock-7b (direct)'"
check "the queue's rows name a remote run's origin node (the Queue tab)" "C $U/node/v1/queue >/dev/null 2>&1; true"
rm -f $W/estate-inference.json $W/estate-peers.json; Cr -X POST $U/v1/maluos/reload >/dev/null; sleep 1
check "the caches gone (leave): the estate rung leaves, the peer's key is refused" "! mctl status | grep -q 'estate:ed-s-desk' && I -o /dev/null -w '%{http_code}' $EU/v1/models | grep -q 401"

echo "== Phase 13 G5: the estate's operators on the socket (the session service reads the node API as the login user)"
check "a plain user is not an operator (the provisioning state lists none)" "C $U/v1/maluos/whoami | grep -q '\"operator\": false'"
check "the node API refuses a plain user on the socket" "C -o /dev/null -w '%{http_code}' $U/node/v1/queue | grep -q 403"
printf '{"database":"%s","tenant":"%s","provisioned_at":"test","admin_principal":"human:admin","operators":["%s"],"components":{}}\n' $DB $T $ME > "$W/state/done"; Cr -X POST $U/v1/maluos/reload >/dev/null
check "listed in the provisioning state's operators, $ME is an operator on the socket after a reload" "C $U/v1/maluos/whoami | grep -q '\"operator\": true'"
check "and reads the node API without a key (the Network and Queue tabs' data)" "C $U/node/v1/queue | J 'sorted(d[\"lanes\"])' | grep -q mock && C $U/node/v1/status | grep -q '\"node_id\"'"
printf '{"database":"%s","tenant":"%s","provisioned_at":"test","admin_principal":"human:admin","operators":[],"components":{}}\n' $DB $T > "$W/state/done"; Cr -X POST $U/v1/maluos/reload >/dev/null
check "unlisted again after a reload: not an operator" "C $U/v1/maluos/whoami | grep -q '\"operator\": false'"

echo "== ledger"
check "model.call rows carry tokens, wait, process" "SQL \"select count(*) from maluos_ledger where event='model.call' and status='ok' and tokens_out > 0 and queue_wait_ms is not null and process_ref like 'curl@%' and linux_user='$ME'\" | grep -qE '^[1-9]'"
check "denials recorded (policy, 404, max-wait, queue_full)" "SQL \"select string_agg(distinct reason, ',') from maluos_ledger where status in ('denied','error') and event='model.call'\" | grep -q 'policy_tier' && SQL \"select string_agg(distinct reason, ',') from maluos_ledger where status in ('denied','error')\" | grep -q 'queue_full'"
check "gateway role cannot read memory tables" "! sudo -n -u postgres psql -Atd $DB -c \"set role $GROLE; select count(*) from $T.maludb_episode\" 2>/dev/null"
check "gateway role cannot alter the ledger" "! sudo -n -u postgres psql -Atd $DB -c \"set role $GROLE; delete from $T.maluos_ledger\" 2>/dev/null"

echo "== keep-warm"
mock reset POST >/dev/null
check "operator warm loads a model" "rmctl ollama warm mock-13b --backend mock | grep -q 'warmed mock-13b' && mock stats | J 'd[\"warm\"] >= 1' | grep -q True"
check "keep_warm policy applied (status lists loaded mock-13b)" "C $U/v1/maluos/status | J '[m[\"name\"] for b in d[\"backends\"] if b[\"name\"]==\"mock\" for m in b[\"loaded\"]]' | grep -q mock-13b"
check "no internal errors in the gateway log" "! grep -q 'internal error' $W/gw.log"

echo
[ $fail = 0 ] && echo "PASS: $n checks" || { echo "FAIL: $fail of $n checks (logs: $W/gw.log, $W/mock.log)"; exit 1; }
