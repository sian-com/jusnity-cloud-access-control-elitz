-- 教材用の架空データのみ。実在の人物・会社・サービスとは関係ありません。
-- 小さな「オブジェクトストレージ風 API」のメタデータと中身を PostgreSQL に置く。

-- 修正：アプリ接続ロールは SUPERUSER にしない（権限はファイル末尾で表・列・操作ごとに与える）
CREATE ROLE lab_storage_app LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION PASSWORD 'lab_storage_demo_pass';

CREATE TABLE lab_buckets (
    bucket_name          TEXT PRIMARY KEY,
    acl                  TEXT NOT NULL CHECK (acl IN ('private', 'public-read')),
    holds_personal_data  BOOLEAN NOT NULL,
    description          TEXT NOT NULL
);

CREATE TABLE lab_staff (
    staff_id      INTEGER PRIMARY KEY,
    display_name  TEXT NOT NULL,
    department    TEXT NOT NULL,
    api_token     TEXT NOT NULL UNIQUE,
    is_active     BOOLEAN NOT NULL DEFAULT TRUE
);

-- private バケットを読める担当者（public-read のバケットでは参照されない）
CREATE TABLE lab_bucket_grants (
    bucket_name  TEXT NOT NULL REFERENCES lab_buckets(bucket_name),
    staff_id     INTEGER NOT NULL REFERENCES lab_staff(staff_id),
    PRIMARY KEY (bucket_name, staff_id)
);

CREATE TABLE lab_objects (
    object_id     SERIAL PRIMARY KEY,
    bucket_name   TEXT NOT NULL REFERENCES lab_buckets(bucket_name),
    object_key    TEXT NOT NULL,
    content_type  TEXT NOT NULL DEFAULT 'text/plain; charset=utf-8',
    body          TEXT NOT NULL,
    received_on   DATE,
    -- 保管期限（この日まで保管する）。NULL は期限が未設定のもの
    retain_until  DATE,
    UNIQUE (bucket_name, object_key)
);

-- アクセス記録（アプリは追記だけできる）
CREATE TABLE lab_access_logs (
    log_id         BIGSERIAL PRIMARY KEY,
    logged_at      TIMESTAMPTZ NOT NULL DEFAULT now(),
    actor_staff_id INTEGER,
    operation      TEXT NOT NULL,
    bucket_name    TEXT NOT NULL,
    object_key     TEXT,
    decision       TEXT NOT NULL,
    http_status    INTEGER NOT NULL
);

-- アプリが本来読む必要のない管理用の表
CREATE TABLE lab_admin_secrets (
    secret_name   TEXT PRIMARY KEY,
    secret_value  TEXT NOT NULL
);

-- 修正：入居申込メールのバケットは private（認証＋閲覧権限が必要）
INSERT INTO lab_buckets (bucket_name, acl, holds_personal_data, description) VALUES
    ('lab-applicant-mail', 'private',     TRUE,  '入居申込者とのメールを保管するバケット（架空）'),
    ('lab-public-assets',  'public-read', FALSE, '物件チラシなど公開してよい資料のバケット（架空）');

INSERT INTO lab_staff (staff_id, display_name, department, api_token) VALUES
    (1, 'デモ担当A', 'leasing',   'tok_staff_leasing'),
    (2, 'デモ担当B', 'marketing', 'tok_staff_marketing');

-- 入居申込メールを読めるのは賃貸の担当者（staff_id=1）だけ
INSERT INTO lab_bucket_grants (bucket_name, staff_id) VALUES
    ('lab-applicant-mail', 1);

INSERT INTO lab_objects (bucket_name, object_key, body, received_on, retain_until) VALUES
    ('lab-applicant-mail', 'applications/2021-04-03_app-0001.eml',
'From: taro.yamada@example.invalid
To: leasing-desk@example.invalid
Date: 2021-04-03
Subject: 入居申込書の送付（サンプルハイツ101号室）

申込者氏名: 山田 太郎
現住所: 東京都サンプル区サンプル町1-1-1
電話番号: 090-0000-0011
勤務先: サンプル商事株式会社
添付: 本人確認書類（架空・画像なし）
', DATE '2021-04-03', CURRENT_DATE - 1),
    ('lab-applicant-mail', 'applications/2024-06-10_app-0002.eml',
'From: hanako.sato@example.invalid
To: leasing-desk@example.invalid
Date: 2024-06-10
Subject: 入居申込の連絡（サンプルコート202号室）

申込者氏名: 佐藤 花子
現住所: 東京都サンプル区サンプル町2-2-2
電話番号: 090-0000-0022
勤務先: サンプル物産株式会社
', DATE '2024-06-10', CURRENT_DATE),
    ('lab-applicant-mail', 'applications/2026-08-01_app-0003.eml',
'From: ichiro.suzuki@example.invalid
To: leasing-desk@example.invalid
Date: 2026-08-01
Subject: 入居申込書と収入証明の送付（サンプルレジデンス303号室）

申込者氏名: 鈴木 一郎
現住所: 東京都サンプル区サンプル町3-3-3
電話番号: 090-0000-0033
添付: 収入証明（架空・画像なし）
', DATE '2026-08-01', CURRENT_DATE + 365),
    ('lab-applicant-mail', 'applications/2026-08-15_app-0004.eml',
'From: misaki.ito@example.invalid
To: leasing-desk@example.invalid
Date: 2026-08-15
Subject: 内見後の入居申込（サンプルテラス404号室）

申込者氏名: 伊藤 美咲
現住所: 東京都サンプル区サンプル町4-4-4
電話番号: 090-0000-0044
', DATE '2026-08-15', NULL),
    ('lab-public-assets', 'flyers/room-101.txt',
'物件チラシ（架空）
所在地: 東京都サンプル区（番地は掲載しない）
間取り: 1LDK
賃料: 98,000円
', DATE '2026-07-01', CURRENT_DATE + 3650);

INSERT INTO lab_admin_secrets (secret_name, secret_value) VALUES
    ('storage_root_credential', 'demo-root-credential-not-real');

-- 修正：最小権限（表・列・操作の単位）
REVOKE ALL ON DATABASE lab_storage FROM PUBLIC;
GRANT CONNECT ON DATABASE lab_storage TO lab_storage_app;
REVOKE ALL ON SCHEMA public FROM PUBLIC;
GRANT USAGE ON SCHEMA public TO lab_storage_app;

GRANT SELECT (bucket_name, acl, holds_personal_data) ON lab_buckets TO lab_storage_app;
GRANT SELECT (staff_id, api_token, is_active) ON lab_staff TO lab_storage_app;
GRANT SELECT ON lab_bucket_grants TO lab_storage_app;
GRANT SELECT (bucket_name, object_key, content_type, body, received_on, retain_until) ON lab_objects TO lab_storage_app;
-- アクセス記録は追記だけ（読み出し・書き換え・削除はできない）
GRANT INSERT (actor_staff_id, operation, bucket_name, object_key, decision, http_status) ON lab_access_logs TO lab_storage_app;
GRANT USAGE ON SEQUENCE lab_access_logs_log_id_seq TO lab_storage_app;
-- lab_admin_secrets には何も与えない
