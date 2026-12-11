"""教材用の小さな「オブジェクトストレージ風 API」（main：脆弱性のある構成）。

- GET /ready                          ラボの識別子と件数
- GET /storage/{bucket}               バケット内のオブジェクト一覧
- GET /storage/{bucket}/{key:path}    オブジェクトの中身

認証は `Authorization: Bearer <token>`（教材用の固定トークン）。
"""
import os

import psycopg
from fastapi import FastAPI, Header, HTTPException
from fastapi.responses import PlainTextResponse

DATABASE_URL = os.environ["DATABASE_URL"]
SERVICE_ID = "jusnity-lab-d142-storage"
VARIANT = "vulnerable-main"

app = FastAPI(title="Lab Object Storage (demo)")


def db():
    return psycopg.connect(DATABASE_URL, autocommit=True)


def resolve_staff(conn, authorization: str | None) -> int | None:
    if not authorization or not authorization.startswith("Bearer "):
        return None
    token = authorization[len("Bearer "):].strip()
    row = conn.execute(
        "SELECT staff_id FROM lab_staff WHERE api_token = %s AND is_active",
        (token,),
    ).fetchone()
    return row[0] if row else None


def load_bucket(conn, bucket: str):
    row = conn.execute(
        "SELECT bucket_name, acl, holds_personal_data FROM lab_buckets WHERE bucket_name = %s",
        (bucket,),
    ).fetchone()
    if row is None:
        raise HTTPException(status_code=404, detail="not_found")
    return row


def authorize_read(conn, bucket_row, authorization: str | None) -> int | None:
    bucket_name, acl, _holds_personal_data = bucket_row
    # 脆弱性：ACL が public-read なら、中身が個人情報でも誰でも（匿名でも）一覧・取得できる
    if acl == "public-read":
        return resolve_staff(conn, authorization)
    staff_id = resolve_staff(conn, authorization)
    if staff_id is None:
        raise HTTPException(status_code=401, detail="authentication_required")
    granted = conn.execute(
        "SELECT 1 FROM lab_bucket_grants WHERE bucket_name = %s AND staff_id = %s",
        (bucket_name, staff_id),
    ).fetchone()
    if not granted:
        raise HTTPException(status_code=403, detail="forbidden")
    return staff_id


@app.get("/ready")
def ready():
    with db() as conn:
        n = conn.execute("SELECT count(*) FROM lab_objects").fetchone()[0]
    return {"service": SERVICE_ID, "variant": VARIANT, "objects_seeded": n}


@app.get("/storage/{bucket}")
def list_objects(bucket: str, authorization: str | None = Header(default=None)):
    with db() as conn:
        b = load_bucket(conn, bucket)
        authorize_read(conn, b, authorization)
        # 保管期限（retain_until）は見ていない
        rows = conn.execute(
            "SELECT object_key, octet_length(body), received_on FROM lab_objects "
            "WHERE bucket_name = %s ORDER BY object_key",
            (bucket,),
        ).fetchall()
    return {
        "bucket": bucket,
        "objects": [
            {"key": k, "size": s, "received_on": r.isoformat() if r else None}
            for k, s, r in rows
        ],
    }


@app.get("/storage/{bucket}/{key:path}")
def get_object(bucket: str, key: str, authorization: str | None = Header(default=None)):
    with db() as conn:
        b = load_bucket(conn, bucket)
        authorize_read(conn, b, authorization)
        # 保管期限（retain_until）は見ていない
        row = conn.execute(
            "SELECT body, content_type FROM lab_objects WHERE bucket_name = %s AND object_key = %s",
            (bucket, key),
        ).fetchone()
    if row is None:
        raise HTTPException(status_code=404, detail="not_found")
    return PlainTextResponse(row[0], media_type=row[1])
