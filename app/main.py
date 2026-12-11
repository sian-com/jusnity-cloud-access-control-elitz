"""教材用の小さな「オブジェクトストレージ風 API」（solution：多層修正済み）。

- GET /ready                          ラボの識別子と件数
- GET /storage/{bucket}               バケット内のオブジェクト一覧
- GET /storage/{bucket}/{key:path}    オブジェクトの中身

認証は `Authorization: Bearer <token>`（教材用の固定トークン）。

修正点：
1. アクセス制限：private バケットは認証＋閲覧権限（lab_bucket_grants）が必要。
   個人情報を含むバケット（holds_personal_data）は ACL が public-read でも匿名に返さない。
2. 記録：一覧・取得の許可・拒否・該当なしを lab_access_logs に記録する（本文・氏名・トークンは記録しない）。
3. データ管理：retain_until が今日より前、または未設定のオブジェクトは一覧にも取得にも出さない。
"""
import os
import re

import psycopg
from fastapi import FastAPI, Header, HTTPException, Request
from fastapi.responses import JSONResponse, PlainTextResponse

DATABASE_URL = os.environ["DATABASE_URL"]
SERVICE_ID = "jusnity-lab-d142-storage"
VARIANT = "hardened-solution"
MAX_LOGGED_KEY = 512
CONTROL_CHAR_RE = re.compile(r"[\x00-\x1f\x7f]")

# OpenAPI / ドキュメント画面は出さない（内部の API 構造を外に見せない）
app = FastAPI(title="Lab Object Storage (demo)", docs_url=None, redoc_url=None, openapi_url=None)


class Denied(Exception):
    def __init__(self, status: int, detail: str, decision: str, actor: int | None):
        self.status = status
        self.detail = detail
        self.decision = decision
        self.actor = actor


@app.middleware("http")
async def no_store(request: Request, call_next):
    response = await call_next(request)
    if request.url.path.startswith("/storage"):
        response.headers["Cache-Control"] = "no-store"
    return response


def db():
    return psycopg.connect(DATABASE_URL, autocommit=True)


def resolve_staff(conn, authorization: str | None) -> int | None:
    if not authorization or not authorization.startswith("Bearer "):
        return None
    token = authorization[len("Bearer "):].strip()
    if not token or "\x00" in token:
        return None
    row = conn.execute(
        "SELECT staff_id FROM lab_staff WHERE api_token = %s AND is_active",
        (token,),
    ).fetchone()
    return row[0] if row else None


def sanitize_log_text(value: str | None) -> str | None:
    if value is None:
        return None
    return CONTROL_CHAR_RE.sub("", value)[:MAX_LOGGED_KEY]


def write_log(conn, actor, operation, bucket, key, decision, status) -> None:
    # 氏名・本文・トークンは記録しない。制御文字・NUL バイトを除き長さを切って記録する
    conn.execute(
        "INSERT INTO lab_access_logs (actor_staff_id, operation, bucket_name, object_key, decision, http_status) "
        "VALUES (%s, %s, %s, %s, %s, %s)",
        (actor, operation, sanitize_log_text(bucket), sanitize_log_text(key), decision, status),
    )


def authorize_read(conn, bucket: str, authorization: str | None) -> int | None:
    """読み出してよければ担当者 ID（公開バケットへの匿名なら None）を返し、だめなら Denied を投げる。"""
    staff_id = resolve_staff(conn, authorization)
    if "\x00" in bucket:
        b = None
    else:
        b = conn.execute(
            "SELECT acl, holds_personal_data FROM lab_buckets WHERE bucket_name = %s",
            (bucket,),
        ).fetchone()
    if b is None:
        # 未認証には 401 を返し、private バケットと非存在バケットを応答コードで見分けさせない
        if staff_id is None:
            raise Denied(401, "authentication_required", "denied_unauthenticated", None)
        raise Denied(404, "not_found", "not_found", staff_id)
    acl, holds_personal_data = b
    # 個人情報を含むバケットは、ACL が誤って public-read になっていても匿名・権限なしには返さない
    if acl == "public-read" and not holds_personal_data:
        return staff_id
    if staff_id is None:
        raise Denied(401, "authentication_required", "denied_unauthenticated", None)
    granted = conn.execute(
        "SELECT 1 FROM lab_bucket_grants WHERE bucket_name = %s AND staff_id = %s",
        (bucket, staff_id),
    ).fetchone()
    if not granted:
        raise Denied(403, "forbidden", "denied_forbidden", staff_id)
    return staff_id


def denied_response(conn, exc: Denied, operation: str, bucket: str, key: str | None):
    write_log(conn, exc.actor, operation, bucket, key, exc.decision, exc.status)
    return JSONResponse({"detail": exc.detail}, status_code=exc.status)


@app.get("/ready")
def ready():
    with db() as conn:
        n = conn.execute("SELECT count(*) FROM lab_objects").fetchone()[0]
    return {"service": SERVICE_ID, "variant": VARIANT, "objects_seeded": n}


@app.get("/storage/{bucket}")
def list_objects(bucket: str, authorization: str | None = Header(default=None)):
    with db() as conn:
        try:
            actor = authorize_read(conn, bucket, authorization)
        except Denied as exc:
            return denied_response(conn, exc, "list", bucket, None)
        # 保管期限内（今日がちょうど期限のものを含む）だけを出す。期限未設定は出さない
        rows = conn.execute(
            "SELECT object_key, octet_length(body), received_on FROM lab_objects "
            "WHERE bucket_name = %s AND retain_until IS NOT NULL AND retain_until >= CURRENT_DATE "
            "ORDER BY object_key",
            (bucket,),
        ).fetchall()
        write_log(conn, actor, "list", bucket, None, "allowed", 200)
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
        try:
            actor = authorize_read(conn, bucket, authorization)
        except Denied as exc:
            return denied_response(conn, exc, "get", bucket, key)
        if "\x00" in key:
            row = None
        else:
            row = conn.execute(
                "SELECT body, content_type FROM lab_objects "
                "WHERE bucket_name = %s AND object_key = %s "
                "AND retain_until IS NOT NULL AND retain_until >= CURRENT_DATE",
                (bucket, key),
            ).fetchone()
        if row is None:
            # 期限切れ・期限未設定・存在しないものは同じ 404 にする（あるかどうかを見分けさせない）
            return denied_response(conn, Denied(404, "not_found", "not_found", actor), "get", bucket, key)
        write_log(conn, actor, "get", bucket, key, "allowed", 200)
    return PlainTextResponse(row[0], media_type=row[1])


@app.exception_handler(HTTPException)
async def http_error(_request: Request, exc: HTTPException):
    return JSONResponse({"detail": exc.detail}, status_code=exc.status_code)
