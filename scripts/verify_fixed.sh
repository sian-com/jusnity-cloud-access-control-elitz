#!/usr/bin/env bash
# solution（多層修正済み）で、4つの層の修正を1層ずつ確かめる。
# どれか1件でも期待と違えば終了コード 1 で止まる。最後に ALL FIXED VERIFICATION CHECKS PASSED を出す。
set -euo pipefail

cd "$(dirname "$0")/.."
PORT="${LAB_PORT:-23480}"
DIRECT_PORT="${LAB_DIRECT_PORT:-23481}"
BASE_URL="http://127.0.0.1:${PORT}"
SERVICE_ID="jusnity-lab-d142-storage"
A="lab-applicant-mail"
P="lab-public-assets"
OLD_KEY="applications/2021-04-03_app-0001.eml"   # retain_until = 昨日（期限切れ）
BND_KEY="applications/2024-06-10_app-0002.eml"   # retain_until = 今日（ちょうど期限）
CUR_KEY="applications/2026-08-01_app-0003.eml"   # retain_until = 1年後
NULL_KEY="applications/2026-08-15_app-0004.eml"  # retain_until = NULL（期限未設定）
FLYER_KEY="flyers/room-101.txt"

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }

# req <label> <期待する HTTP 状態> <本文の保存先> [curl の引数...]
req() {
  local label="$1" want="$2" out="$3" code
  shift 3
  if ! code="$(curl -s -o "$out" -D "${out}.hdr" -w '%{http_code}' -m 5 "$@")"; then
    fail "${label}: curl could not reach the service"
  fi
  if [[ "$code" != "$want" ]]; then
    fail "${label}: expected HTTP ${want}, got ${code}"
  fi
}

# expect_detail <本文ファイル> <detail の値>：エラー本文が {"detail": "<値>"} と一致する
expect_detail() {
  python3 - "$1" "$2" <<'PY'
import json, pathlib, sys
try:
    d = json.loads(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8"))
except Exception as exc:
    sys.exit(f"FAIL: error body is not JSON ({exc})")
if d != {"detail": sys.argv[2]}:
    sys.exit(f"FAIL: unexpected error body {d!r} (want detail={sys.argv[2]!r})")
PY
}

# no_leak <本文ファイル> <label>：架空の個人情報やオブジェクト名が応答に出ていない
no_leak() {
  local m
  for m in "山田 太郎" "佐藤 花子" "鈴木 一郎" "伊藤 美咲" "090-0000-00" "@example.invalid" "app-000"; do
    if grep -qF -- "$m" "$1"; then
      fail "$2: response leaked '${m}'"
    fi
  done
}

psql_admin() {
  docker compose exec -T db psql -U postgres -d lab_storage -v ON_ERROR_STOP=1 -t -A -c "$1"
}

echo "=== [0] Waiting for service readiness (${BASE_URL}/ready) ==="
ready_ok=0
for _ in $(seq 1 30); do
  resp="$(curl -fsS -m 2 "${BASE_URL}/ready" 2>/dev/null || true)"
  if printf '%s' "$resp" | python3 -c 'import sys,json; d=json.load(sys.stdin); sys.exit(0 if d.get("service")==sys.argv[1] and d.get("variant")=="hardened-solution" else 1)' "$SERVICE_ID" 2>/dev/null; then
    ready_ok=1
    break
  fi
  sleep 1
done
if [[ "$ready_ok" -ne 1 ]]; then
  echo "ERROR: ${SERVICE_ID} (hardened-solution) did not become ready on ${BASE_URL} (another service on this port?)" >&2
  exit 1
fi

echo "=== [1] Access control layer: anonymous / invalid / ungranted reads are denied, granted & public reads work ==="
# 匿名：一覧・各キー・末尾スラッシュ・%2F・..・非存在バケットのどれでも 401
i=0
for path in \
  "/storage/${A}" \
  "/storage/${A}/" \
  "/storage/${A}/${CUR_KEY}" \
  "/storage/${A}/${BND_KEY}" \
  "/storage/${A}/${OLD_KEY}" \
  "/storage/${A}/${NULL_KEY}" \
  "/storage/${A}/applications%2F2026-08-01_app-0003.eml" \
  "/storage/${A}/flyers/../${CUR_KEY}" \
  "/storage/lab-nonexistent-bucket"; do
  i=$((i + 1))
  req "anonymous ${path}" 401 "$TMP_DIR/anon_${i}" --path-as-is "${BASE_URL}${path}"
  expect_detail "$TMP_DIR/anon_${i}" "authentication_required"
  no_leak "$TMP_DIR/anon_${i}" "anonymous ${path}"
done
# 不正なトークン・空の Bearer・Basic 認証も 401
req "invalid token" 401 "$TMP_DIR/bad1" -H "Authorization: Bearer invalid_token_xyz" "${BASE_URL}/storage/${A}/${CUR_KEY}"
expect_detail "$TMP_DIR/bad1" "authentication_required"
req "empty bearer" 401 "$TMP_DIR/bad2" -H "Authorization: Bearer " "${BASE_URL}/storage/${A}"
expect_detail "$TMP_DIR/bad2" "authentication_required"
req "basic auth" 401 "$TMP_DIR/bad3" -u "tok_staff_leasing:x" "${BASE_URL}/storage/${A}/${CUR_KEY}"
expect_detail "$TMP_DIR/bad3" "authentication_required"
no_leak "$TMP_DIR/bad3" "basic auth"
# 閲覧権限のない担当者は 403
req "marketing list" 403 "$TMP_DIR/mkt1" -H "Authorization: Bearer tok_staff_marketing" "${BASE_URL}/storage/${A}"
expect_detail "$TMP_DIR/mkt1" "forbidden"
no_leak "$TMP_DIR/mkt1" "marketing list"
req "marketing get" 403 "$TMP_DIR/mkt2" -H "Authorization: Bearer tok_staff_marketing" "${BASE_URL}/storage/${A}/${CUR_KEY}"
expect_detail "$TMP_DIR/mkt2" "forbidden"
no_leak "$TMP_DIR/mkt2" "marketing get"
# 正常系：権限のある担当者は読める（Cache-Control: no-store 付き）
req "leasing get" 200 "$TMP_DIR/ok1" -H "Authorization: Bearer tok_staff_leasing" "${BASE_URL}/storage/${A}/${CUR_KEY}"
grep -qF "鈴木 一郎" "$TMP_DIR/ok1" || fail "leasing get: expected the applicant mail body"
grep -qi "^cache-control: no-store" "$TMP_DIR/ok1.hdr" || fail "leasing get: missing Cache-Control: no-store"
# 正常系：公開用バケットは匿名で一覧・取得できる
req "public list" 200 "$TMP_DIR/pub1" "${BASE_URL}/storage/${P}"
grep -qF "\"${FLYER_KEY}\"" "$TMP_DIR/pub1" || fail "public list: expected ${FLYER_KEY}"
req "public get" 200 "$TMP_DIR/pub2" "${BASE_URL}/storage/${P}/${FLYER_KEY}"
grep -qF "1LDK" "$TMP_DIR/pub2" || fail "public get: expected the flyer body"
# ガード：個人情報を含むバケットの ACL を誤って public-read にしても匿名には返さない（確かめた後に戻す）
psql_admin "UPDATE lab_buckets SET acl = 'public-read' WHERE bucket_name = '${A}';" > /dev/null
guard_list="$(curl -s -o "$TMP_DIR/guard1" -w '%{http_code}' -m 5 "${BASE_URL}/storage/${A}" || true)"
guard_get="$(curl -s -o "$TMP_DIR/guard2" -w '%{http_code}' -m 5 "${BASE_URL}/storage/${A}/${CUR_KEY}" || true)"
psql_admin "UPDATE lab_buckets SET acl = 'private' WHERE bucket_name = '${A}';" > /dev/null
acl_now="$(psql_admin "SELECT acl FROM lab_buckets WHERE bucket_name = '${A}';")"
[[ "$acl_now" == "private" ]] || fail "could not restore the ACL of ${A} (got '${acl_now}')"
[[ "$guard_list" == "401" && "$guard_get" == "401" ]] || fail "guard: with acl=public-read, anonymous list/get returned ${guard_list}/${guard_get} (want 401/401)"
no_leak "$TMP_DIR/guard1" "guard list"
no_leak "$TMP_DIR/guard2" "guard get"
# API の構造を出さない
for path in /openapi.json /docs /redoc; do
  req "hidden ${path}" 404 "$TMP_DIR/doc" "${BASE_URL}${path}"
done
echo "PASS [1]: 9 anonymous forms + 3 invalid credentials -> 401, ungranted staff -> 403, granted staff & public bucket -> 200, public-read guard holds."

echo "=== [2] Configuration & privilege layer: ports, internal network, non-root, DB least privilege ==="
cids="$(docker compose ps -q)"
[[ -n "$cids" ]] || fail "no running containers found for this compose project"
storage_cid="$(docker compose ps -q storage)"
[[ -n "$storage_cid" ]] || fail "storage container not found"
gateway_cid="$(docker compose ps -q gateway)"
[[ -n "$gateway_cid" ]] || fail "gateway container not found"
db_cid="$(docker compose ps -q db)"
[[ -n "$db_cid" ]] || fail "db container not found"
# shellcheck disable=SC2086
python3 - "$PORT" "$storage_cid" "$gateway_cid" "$db_cid" $cids <<'PY'
import json, subprocess, sys

port, storage_cid, gateway_cid, db_cid, cids = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4], sys.argv[5:]
bindings = []
for cid in cids:
    out = subprocess.check_output(["docker", "inspect", "-f", "{{json .NetworkSettings.Ports}}", cid], text=True)
    for cport, hosts in (json.loads(out) or {}).items():
        for h in hosts or []:
            bindings.append((cid[:12], cport, h.get("HostIp"), h.get("HostPort")))
if (
    len(bindings) != 1
    or bindings[0][0] != gateway_cid[:12]
    or bindings[0][1] != "8080/tcp"
    or bindings[0][2] != "127.0.0.1"
    or bindings[0][3] != port
):
    sys.exit(f"FAIL: published ports must be exactly gateway ({gateway_cid[:12]}) 127.0.0.1:{port}->8080, got {bindings}")

nets = json.loads(subprocess.check_output(["docker", "inspect", "-f", "{{json .NetworkSettings.Networks}}", storage_cid], text=True))
if not nets:
    sys.exit("FAIL: storage is attached to no network")
for name in nets:
    internal = subprocess.check_output(["docker", "network", "inspect", "-f", "{{.Internal}}", name], text=True).strip()
    if internal != "true":
        sys.exit(f"FAIL: storage is attached to non-internal network {name}")

gw_nets = set(json.loads(subprocess.check_output(["docker", "inspect", "-f", "{{json .NetworkSettings.Networks}}", gateway_cid], text=True)))
db_nets = set(json.loads(subprocess.check_output(["docker", "inspect", "-f", "{{json .NetworkSettings.Networks}}", db_cid], text=True)))
shared = gw_nets & db_nets
if shared:
    sys.exit(f"FAIL: gateway and db share network(s): {sorted(shared)}")

hc = json.loads(subprocess.check_output(["docker", "inspect", "-f", "{{json .HostConfig}}", storage_cid], text=True))
if not hc.get("ReadonlyRootfs"):
    sys.exit("FAIL: storage container does not have read_only root filesystem")
if "ALL" not in (hc.get("CapDrop") or []):
    sys.exit(f"FAIL: storage container does not drop ALL capabilities (got {hc.get('CapDrop')})")
if not any("no-new-privileges" in s for s in (hc.get("SecurityOpt") or [])):
    sys.exit(f"FAIL: storage container missing no-new-privileges (got {hc.get('SecurityOpt')})")
print(f"ok: single gateway port {bindings[0]}, storage networks {sorted(nets)} are internal, gateway/db networks isolated, storage hardened")
PY

direct_rc=0
direct_body="$(curl -sS -m 3 "http://127.0.0.1:${DIRECT_PORT}/ready" 2>/dev/null)" || direct_rc=$?
if [[ "$direct_rc" -eq 0 ]] && printf '%s' "$direct_body" | grep -qF "$SERVICE_ID"; then
  fail "direct port ${DIRECT_PORT} still serves ${SERVICE_ID}"
fi

# storage から外の宛先（2か所）へ経路が無い：ENETUNREACH（タイムアウトや接続成功は不合格）
docker compose exec -T storage python3 - <<'PY'
import errno, socket, sys
for host, port in (("192.0.2.10", 443), ("198.51.100.20", 80)):
    s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    s.settimeout(3)
    try:
        s.connect((host, port))
        sys.exit(f"FAIL: storage reached {host}:{port}")
    except OSError as exc:
        if exc.errno != errno.ENETUNREACH:
            sys.exit(f"FAIL: storage -> {host}:{port} failed with {exc!r}, expected ENETUNREACH (no default route)")
    finally:
        s.close()
print("ok: storage has no route to 192.0.2.10:443 nor 198.51.100.20:80 (ENETUNREACH)")
PY

pid1_uid="$(docker compose exec -T storage python3 -c 'print([l.split()[1] for l in open("/proc/1/status").read().splitlines() if l.startswith("Uid:")][0])')"
if [[ -z "$pid1_uid" || "$pid1_uid" == "0" ]]; then
  fail "storage PID 1 runs as root (uid='${pid1_uid}')"
fi

docker compose exec -T storage python3 - <<'PY'
import os, sys, psycopg

denied = [
    ("secret_table", "SELECT secret_value FROM lab_admin_secrets"),
    ("staff_display_name", "SELECT display_name FROM lab_staff"),
    ("bucket_description", "SELECT description FROM lab_buckets"),
    ("update_bucket_acl", "UPDATE lab_buckets SET acl = 'public-read'"),
    ("update_grants", "UPDATE lab_bucket_grants SET staff_id = 2"),
    ("insert_grant", "INSERT INTO lab_bucket_grants (bucket_name, staff_id) VALUES ('lab-applicant-mail', 2)"),
    ("delete_objects", "DELETE FROM lab_objects WHERE object_key LIKE 'applications/%'"),
    ("update_retention", "UPDATE lab_objects SET retain_until = NULL"),
    ("insert_object", "INSERT INTO lab_objects (bucket_name, object_key, body) VALUES ('lab-public-assets', 'x', 'x')"),
    ("read_audit", "SELECT * FROM lab_access_logs"),
    ("update_audit", "UPDATE lab_access_logs SET decision = 'allowed'"),
    ("delete_audit", "DELETE FROM lab_access_logs"),
    ("create_table", "CREATE TABLE lab_probe_tmp (x int)"),
]
allowed = [
    ("read_object_body", "SELECT body FROM lab_objects LIMIT 1"),
    ("append_audit", "INSERT INTO lab_access_logs (operation, bucket_name, decision, http_status) VALUES ('probe', 'probe', 'probe', 0)"),
]

with psycopg.connect(os.environ["DATABASE_URL"], autocommit=True) as conn:
    if conn.execute("SELECT usesuper FROM pg_user WHERE usename = current_user").fetchone()[0] is not False:
        sys.exit("FAIL: DB role is still SUPERUSER")
    for label, sql in denied:
        try:
            conn.execute("BEGIN READ WRITE")
            conn.execute(sql)
            conn.execute("ROLLBACK")
            sys.exit(f"FAIL: {label} unexpectedly succeeded")
        except psycopg.Error as exc:
            conn.execute("ROLLBACK")
            if exc.sqlstate != "42501":
                sys.exit(f"FAIL: {label} failed with unexpected sqlstate={exc.sqlstate}")
    for label, sql in allowed:
        try:
            conn.execute("BEGIN READ WRITE")
            conn.execute(sql)
            conn.execute("ROLLBACK")
        except psycopg.Error as exc:
            sys.exit(f"FAIL: {label} should be allowed but failed with sqlstate={exc.sqlstate}")
print(f"ok: NOSUPERUSER, {len(denied)} operations denied with 42501, {len(allowed)} required operations allowed")
PY
echo "PASS [2]: only 127.0.0.1:${PORT} is published, storage is internal-only and non-root, DB role is least-privilege."

echo "=== [3] Data management layer: retain_until is enforced (yesterday / today / NULL) ==="
boundary="$(psql_admin "SELECT string_agg(object_key || '=' || coalesce((retain_until - CURRENT_DATE)::text, 'null'), ',' ORDER BY object_key) FROM lab_objects WHERE bucket_name = '${A}';")"
expected_boundary="${OLD_KEY}=-1,${BND_KEY}=0,${CUR_KEY}=365,${NULL_KEY}=null"
[[ "$boundary" == "$expected_boundary" ]] || fail "unexpected retention fixture: ${boundary} (if UTC 00:00 / JST 09:00 passed since DB init, run 'docker compose down -v && docker compose up -d --build')"
for key in "$OLD_KEY" "$NULL_KEY" "applications/2099-01-01_app-9999.eml"; do
  req "leasing get ${key}" 404 "$TMP_DIR/ret" -H "Authorization: Bearer tok_staff_leasing" "${BASE_URL}/storage/${A}/${key}"
  expect_detail "$TMP_DIR/ret" "not_found"
  no_leak "$TMP_DIR/ret" "leasing get ${key}"
done
req "leasing get boundary" 200 "$TMP_DIR/bnd" -H "Authorization: Bearer tok_staff_leasing" "${BASE_URL}/storage/${A}/${BND_KEY}"
grep -qF "佐藤 花子" "$TMP_DIR/bnd" || fail "boundary object (retain_until = today) should be returned"
req "leasing list" 200 "$TMP_DIR/llist" -H "Authorization: Bearer tok_staff_leasing" "${BASE_URL}/storage/${A}"
python3 - "$TMP_DIR/llist" "$BND_KEY" "$CUR_KEY" <<'PY'
import json, pathlib, sys
keys = [o.get("key") for o in json.loads(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8")).get("objects", [])]
if keys != [sys.argv[2], sys.argv[3]]:
    sys.exit(f"FAIL: leasing list should be exactly {[sys.argv[2], sys.argv[3]]}, got {keys}")
PY
echo "PASS [3]: expired (-1 day) and undated objects -> 404 like a missing key; today's boundary object and future object are returned."

echo "=== [4] Access record layer: every request in this step is recorded 1-to-1 without personal data ==="
start_id="$(psql_admin "SELECT coalesce(max(log_id), 0) FROM lab_access_logs;")"
[[ "$start_id" =~ ^[0-9]+$ ]] || fail "could not read max(log_id) (got '${start_id}')"
PROBE_KEY="applications/probe-$(date +%s)-${RANDOM}.eml"
req "log: anonymous probe" 401 "$TMP_DIR/l1" "${BASE_URL}/storage/${A}/${PROBE_KEY}"
req "log: marketing get" 403 "$TMP_DIR/l2" -H "Authorization: Bearer tok_staff_marketing" "${BASE_URL}/storage/${A}/${CUR_KEY}"
req "log: leasing get" 200 "$TMP_DIR/l3" -H "Authorization: Bearer tok_staff_leasing" "${BASE_URL}/storage/${A}/${CUR_KEY}"
req "log: leasing expired" 404 "$TMP_DIR/l4" -H "Authorization: Bearer tok_staff_leasing" "${BASE_URL}/storage/${A}/${OLD_KEY}"
req "log: anonymous list" 401 "$TMP_DIR/l5" "${BASE_URL}/storage/${A}"
req "log: public get" 200 "$TMP_DIR/l6" "${BASE_URL}/storage/${P}/${FLYER_KEY}"
# NUL バイト（%00）がアプリに直接届いても 500 にならず、除去したキーで監査ログへ記録されること
nul_status="$(docker compose exec -T storage python3 -c "import urllib.request, urllib.error
try:
    with urllib.request.urlopen('http://127.0.0.1:8000/storage/${A}/nul%00probe', timeout=5) as r:
        print(r.status)
except urllib.error.HTTPError as e:
    print(e.code)
")"
[[ "$nul_status" == "401" ]] || fail "log: direct app nul-byte request expected HTTP 401, got ${nul_status}"

psql_admin "SELECT coalesce(json_agg(t ORDER BY t.log_id)::text, '[]') FROM (SELECT log_id, actor_staff_id, operation, bucket_name, object_key, decision, http_status FROM lab_access_logs WHERE log_id > ${start_id}) t;" > "$TMP_DIR/new_logs.json"
psql_admin "SELECT coalesce(json_agg(t)::text, '[]') FROM lab_access_logs t;" > "$TMP_DIR/all_logs.json"

python3 - "$TMP_DIR/new_logs.json" "$TMP_DIR/all_logs.json" "$PROBE_KEY" "$CUR_KEY" "$OLD_KEY" "$FLYER_KEY" <<'PY'
import json, pathlib, sys

rows = json.loads(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8"))
all_raw = pathlib.Path(sys.argv[2]).read_text(encoding="utf-8")
probe, cur, old, flyer = sys.argv[3:7]
A, P = "lab-applicant-mail", "lab-public-assets"
expected = [
    (None, "get", A, probe, "denied_unauthenticated", 401),
    (2, "get", A, cur, "denied_forbidden", 403),
    (1, "get", A, cur, "allowed", 200),
    (1, "get", A, old, "not_found", 404),
    (None, "list", A, None, "denied_unauthenticated", 401),
    (None, "get", P, flyer, "allowed", 200),
    (None, "get", A, "nulprobe", "denied_unauthenticated", 401),
]
actual = [(r["actor_staff_id"], r["operation"], r["bucket_name"], r["object_key"], r["decision"], r["http_status"]) for r in rows]
if actual != expected:
    sys.exit(f"FAIL: access log rows mismatch\nexpected ({len(expected)}): {expected}\nactual   ({len(actual)}): {actual}")
for secret in ("山田 太郎", "佐藤 花子", "鈴木 一郎", "伊藤 美咲", "090-0000-00", "@example.invalid", "tok_"):
    if secret in all_raw:
        sys.exit(f"FAIL: sensitive value '{secret}' found in lab_access_logs")
print(f"ok: {len(actual)} requests matched {len(actual)} new log rows; no personal data or tokens in the whole log table")
PY
echo "PASS [4]: allowed, denied (401/403) and not-found reads are all recorded without personal data."

echo "ALL FIXED VERIFICATION CHECKS PASSED"
