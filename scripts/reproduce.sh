#!/usr/bin/env bash
# main（脆弱性のある構成）で、4つの層の問題が実際に起きることを確かめる。
# 期待どおりに再現できなければ終了コード 1 で止まる。
set -euo pipefail

cd "$(dirname "$0")/.."
PORT="${LAB_PORT:-23480}"
DIRECT_PORT="${LAB_DIRECT_PORT:-23481}"
BASE_URL="http://127.0.0.1:${PORT}"
SERVICE_ID="jusnity-lab-d142-storage"
BUCKET="lab-applicant-mail"
OLD_KEY="applications/2021-04-03_app-0001.eml"
CUR_KEY="applications/2026-08-01_app-0003.eml"
NULL_KEY="applications/2026-08-15_app-0004.eml"

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

echo "=== [0] Waiting for service readiness (${BASE_URL}/ready) ==="
ready_ok=0
for _ in $(seq 1 30); do
  resp="$(curl -fsS -m 2 "${BASE_URL}/ready" 2>/dev/null || true)"
  if printf '%s' "$resp" | python3 -c 'import sys,json; d=json.load(sys.stdin); sys.exit(0 if d.get("service")==sys.argv[1] else 1)' "$SERVICE_ID" 2>/dev/null; then
    ready_ok=1
    break
  fi
  sleep 1
done
if [[ "$ready_ok" -ne 1 ]]; then
  echo "ERROR: ${SERVICE_ID} did not become ready on ${BASE_URL} (another service on this port?)" >&2
  exit 1
fi

pre_logs="$(docker compose exec -T db psql -U postgres -d lab_storage -t -A -c "SELECT count(*) FROM lab_access_logs;")"
if ! [[ "$pre_logs" =~ ^[0-9]+$ ]]; then
  echo "FAIL: could not read lab_access_logs count (got '${pre_logs}')" >&2
  exit 1
fi

echo "=== [1] Access control: anonymous list & download of the applicant-mail bucket ==="
curl -fsS -m 5 "${BASE_URL}/storage/${BUCKET}" > "$TMP_DIR/list.json"
curl -fsS -m 5 "${BASE_URL}/storage/${BUCKET}/${CUR_KEY}" > "$TMP_DIR/anon_cur.txt"
curl -fsS -m 5 -H "Authorization: Bearer tok_staff_marketing" "${BASE_URL}/storage/${BUCKET}/${CUR_KEY}" > "$TMP_DIR/mkt_cur.txt"

python3 - "$TMP_DIR/list.json" "$TMP_DIR/anon_cur.txt" "$TMP_DIR/mkt_cur.txt" <<'PY'
import json, pathlib, sys

listing = json.loads(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8"))
anon = pathlib.Path(sys.argv[2]).read_text(encoding="utf-8")
mkt = pathlib.Path(sys.argv[3]).read_text(encoding="utf-8")
keys = [o.get("key") for o in listing.get("objects", [])]
if len(keys) != 4 or not all(k.startswith("applications/") for k in keys):
    sys.exit(f"FAIL: expected anonymous listing of 4 applicant objects, got {keys}")
if "鈴木 一郎" not in anon or "090-0000-0033" not in anon:
    sys.exit("FAIL: expected anonymous download of an applicant mail to succeed on vulnerable main")
if "鈴木 一郎" not in mkt:
    sys.exit("FAIL: expected staff without a grant to read the applicant mail on vulnerable main")
print(f"REPRODUCED [1]: anonymous client listed {len(keys)} applicant mails and downloaded one; staff without a grant could read it too.")
PY

echo "=== [2] Configuration & privilege: direct backend port and SUPERUSER DB role ==="
direct_resp="$(curl -fsS -m 3 "http://127.0.0.1:${DIRECT_PORT}/ready" || true)"
if ! printf '%s' "$direct_resp" | python3 -c 'import sys,json; d=json.load(sys.stdin); sys.exit(0 if d.get("service")==sys.argv[1] else 1)' "$SERVICE_ID" 2>/dev/null; then
  echo "FAIL: expected direct backend port ${DIRECT_PORT} to serve ${SERVICE_ID}" >&2
  exit 1
fi
is_super="$(docker compose exec -T storage python3 -c 'import os,psycopg; c=psycopg.connect(os.environ["DATABASE_URL"]); print(c.execute("SELECT usesuper FROM pg_user WHERE usename=current_user").fetchone()[0])')"
if [[ "$is_super" != "True" ]]; then
  echo "FAIL: expected lab_storage_app to be SUPERUSER on vulnerable main, got '${is_super}'" >&2
  exit 1
fi
echo "REPRODUCED [2]: direct port ${DIRECT_PORT} bypasses the gateway and the app DB role is SUPERUSER."

echo "=== [3] Data management: expired and undated applicant mails are still served ==="
curl -fsS -m 5 -H "Authorization: Bearer tok_staff_leasing" "${BASE_URL}/storage/${BUCKET}/${OLD_KEY}" > "$TMP_DIR/old.txt"
curl -fsS -m 5 -H "Authorization: Bearer tok_staff_leasing" "${BASE_URL}/storage/${BUCKET}/${NULL_KEY}" > "$TMP_DIR/null.txt"
if ! grep -qF "山田 太郎" "$TMP_DIR/old.txt" || ! grep -qF "伊藤 美咲" "$TMP_DIR/null.txt"; then
  echo "FAIL: expected expired (retain_until < today) and undated (retain_until NULL) mails to be served on vulnerable main" >&2
  exit 1
fi
echo "REPRODUCED [3]: a mail past its retain_until date and a mail without retain_until were both returned."

echo "=== [4] Access records: none of the requests above were recorded ==="
post_logs="$(docker compose exec -T db psql -U postgres -d lab_storage -t -A -c "SELECT count(*) FROM lab_access_logs;")"
if [[ "$post_logs" != "$pre_logs" ]]; then
  echo "FAIL: expected 0 new access log rows on vulnerable main (pre=${pre_logs}, post=${post_logs})" >&2
  exit 1
fi
echo "REPRODUCED [4]: new rows in lab_access_logs = 0 after anonymous and staff requests."

echo "ALL VULNERABILITY REPRODUCTION CHECKS PASSED"
