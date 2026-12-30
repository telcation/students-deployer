import os
import sqlite3
from datetime import datetime, timedelta
from flask import Flask, render_template, request, session, redirect, url_for, g
import re
import secrets
import config
import requests_db
import ids_ports

app = Flask(__name__)
app.secret_key = config.SECRET_KEY
# 申請ダッシュボード（/students/）や講師画面と Cookie の名前を分ける。
# 同じ名前（session）だと、片方にログインしたときに、もう片方がログアウトされる。
app.config["SESSION_COOKIE_NAME"] = "community_session"
DATABASE = str(config.REQUESTS_DB_PATH)
LAN_BASE_URL = str(getattr(config, "LAN_BASE_URL", "")).rstrip("/")


# 共用の番号（999999 など、9 で始まる番号）の記録を残す日数
SHARED_LOG_KEEP_DAYS = 180


@app.template_filter("jst")
def utc_to_jst(value) -> str:
    """comments の日時（SQLite の CURRENT_TIMESTAMP ＝ UTC）を、画面用の日本時間にする。

    DB の値は UTC のまま変えない（前の投稿と新しい投稿で基準が混ざらないように）。
    """
    try:
        utc = datetime.strptime(str(value), "%Y-%m-%d %H:%M:%S")
    except ValueError:
        return str(value or "")
    return (utc + timedelta(hours=9)).strftime("%Y-%m-%d %H:%M:%S")


# Student ID validation helpers
def is_shared_id(student_id: str) -> bool:
    """台帳に登録がなくても入れる、共用の番号かどうか（9 で始まる番号）。"""
    return str(student_id or "").startswith("9")


def student_id_exists(student_id: str) -> bool:
    return requests_db.student_exists(DATABASE, student_id)


def validate_student_id(student_id: str):
    if not re.fullmatch(r"\d{6}", student_id or ""):
        return False, "受講者番号は6桁の数字で入力してください。"

    if not is_shared_id(student_id):
        if not student_id_exists(student_id):
            return False, "この受講者番号は登録されていません。"

    return True, None


# --- URL生成ロジック ---
def _is_private_host(host: str) -> bool:
    host = (host or "").split(":")[0]
    return host.startswith(("192.168.", "10.", "172."))


def generate_public_url(row):
    """
    Telcationのルーティング規則に従ってURLを動的に生成する

    static     -> /s/
    flask      -> /f/
    streamlit  -> /f/
    spring     -> /b/
    """
    try:
        term = ids_ports.student_id_to_term(row.student_id)
    except Exception:
        return ""

    # デフォルトは外部
    base = config.PUBLIC_BASE_URL

    # LANはIPで開く運用 → host 判定で切替
    if _is_private_host(request.host):
        base = LAN_BASE_URL or "http://192.168.3.200"

    base = (base or "").rstrip("/")

    kind = (row.request_kind or "").strip().lower()

    prefix_map = {
        "static": "s",
        "flask": "f",
        "streamlit": "f",
        "spring": "b",
    }

    prefix = prefix_map.get(kind, "s")

    if not base:
        return ""

    return f"{base}/{prefix}/{term}/{row.student_id}/{row.app_name}/"


# --- Nginxのサブパス (/community) 対応 ---
class PrefixMiddleware(object):
    def __init__(self, app, prefix=''):
        self.app = app
        self.prefix = prefix

    def __call__(self, environ, start_response):
        if environ['PATH_INFO'].startswith(self.prefix):
            environ['PATH_INFO'] = environ['PATH_INFO'][len(self.prefix):]
            environ['SCRIPT_NAME'] = self.prefix
            return self.app(environ, start_response)
        else:
            return self.app(environ, start_response)


# Nginxのlocation設定に合わせて /community を指定
COMMUNITY_PREFIX = (os.environ.get("COMMUNITY_URL_PREFIX", "/community").rstrip("/")) or "/community"
app.wsgi_app = PrefixMiddleware(app.wsgi_app, prefix=COMMUNITY_PREFIX)


# ---------------------------------------

def get_db():
    db = getattr(g, '_database', None)
    if db is None:
        db = g._database = sqlite3.connect(DATABASE)
        db.row_factory = sqlite3.Row
        db.execute("PRAGMA foreign_keys = ON;")
    return db


@app.teardown_appcontext
def close_connection(exception):
    db = getattr(g, '_database', None)
    if db is not None:
        db.close()


def _table_columns(db, table: str) -> set[str]:
    rows = db.execute(f"PRAGMA table_info({table})").fetchall()
    return {r[1] for r in rows}


def _add_column_if_missing(db, table: str, col: str, ddl_type: str) -> None:
    cols = _table_columns(db, table)
    if col in cols:
        return
    db.execute(f"ALTER TABLE {table} ADD COLUMN {col} {ddl_type}")


def init_community_db():
    with app.app_context():
        db = get_db()
        db.execute("""
            CREATE TABLE IF NOT EXISTS comments (
                comment_id INTEGER PRIMARY KEY AUTOINCREMENT,
                request_id INTEGER NOT NULL,
                author_id TEXT NOT NULL,
                parent_id INTEGER DEFAULT NULL,
                content TEXT NOT NULL,
                created_at DATETIME DEFAULT CURRENT_TIMESTAMP,
                FOREIGN KEY (request_id) REFERENCES requests(id),
                FOREIGN KEY (parent_id) REFERENCES comments(comment_id)
            );
        """)
        # 追加列（あってもOK）
        _add_column_if_missing(db, "comments", "updated_at", "DATETIME")
        _add_column_if_missing(db, "comments", "edited", "INTEGER DEFAULT 0")
        # 共用の番号の記録（万が一のときの追跡用。画面には出さない）
        db.execute("""
            CREATE TABLE IF NOT EXISTS community_access_log (
                log_id INTEGER PRIMARY KEY AUTOINCREMENT,
                logged_at TEXT NOT NULL,
                event TEXT NOT NULL,
                student_id TEXT NOT NULL,
                visit_id TEXT NOT NULL,
                ip TEXT,
                user_agent TEXT,
                comment_id INTEGER,
                request_id INTEGER,
                content TEXT
            );
        """)
        db.commit()
    # 新着コメントの表（どこまで読んだか）
    requests_db.init_comment_reads(DATABASE)


# --- 新着コメント ---
@app.context_processor
def inject_new_comments():
    """どの画面でも、上のメニューに新着の件数を出せるようにする。"""
    if "student_id" not in session:
        return {"new_comments": []}
    return {"new_comments": requests_db.list_new_comments(DATABASE, session["student_id"])}


# --- 共用の番号の記録 ---
def client_ip() -> str:
    """接続元の IP。nginx（同じ機械）から来たときだけ、nginx が付けた X-Real-IP を使う。"""
    remote = request.remote_addr or ""
    if remote in ("127.0.0.1", "::1"):
        return (request.headers.get("X-Real-IP") or remote).strip()[:64]
    return remote


def log_shared_access(event: str, *, comment_id=None, request_id=None, content=None) -> None:
    """共用の番号の操作を1行残す。commit は呼ぶ側で行う（コメントと記録を必ず一緒に残すため）。

    visit_id はログインごとに変わる番号。同じ 999999 でも、どのログインの操作かを見分けられる。
    """
    student_id = session.get("student_id")
    if not is_shared_id(student_id):
        return
    get_db().execute(
        "INSERT INTO community_access_log "
        "(logged_at, event, student_id, visit_id, ip, user_agent, comment_id, request_id, content) "
        "VALUES (datetime('now', 'localtime'), ?, ?, ?, ?, ?, ?, ?, ?)",
        (event, student_id, session["visit_id"], client_ip(),
         (request.headers.get("User-Agent") or "")[:300], comment_id, request_id, content),
    )


def start_shared_visit(event: str) -> None:
    """共用の番号の利用開始を記録し、保存日数を過ぎた記録を消す。"""
    session["visit_id"] = secrets.token_hex(4)
    log_shared_access(event)
    db = get_db()
    db.execute(
        "DELETE FROM community_access_log WHERE logged_at < datetime('now', 'localtime', ?)",
        (f"-{SHARED_LOG_KEEP_DAYS} days",),
    )
    db.commit()


@app.before_request
def ensure_shared_visit():
    # この仕組みを入れる前からログインしたままの人も、次の操作のときに記録する
    if is_shared_id(session.get("student_id")) and "visit_id" not in session:
        start_shared_visit("continue")


def get_comment_tree(request_id):
    db = get_db()
    cursor = db.execute("SELECT * FROM comments WHERE request_id = ? ORDER BY created_at ASC", (request_id,))
    comments = [dict(row) for row in cursor.fetchall()]
    comment_map = {c['comment_id']: {**c, 'replies': []} for c in comments}
    tree = []
    for c in comment_map.values():
        if c['parent_id'] is None:
            tree.append(c)
        elif c['parent_id'] in comment_map:
            comment_map[c['parent_id']]['replies'].append(c)
    return tree


@app.route("/", methods=["GET", "POST"])
def login():
    error = None
    # 申請ダッシュボードの新着コメントから来たときは、開くアプリの番号（app）が付いている
    app_id = request.values.get("app", type=int)
    student_id = (request.values.get("student_id") or "").strip()

    # すでに同じ番号でログインしていれば、そのまま開く
    if request.method == "GET" and app_id and student_id and session.get("student_id") == student_id:
        return redirect(url_for("app_detail", request_id=app_id))

    if request.method == "POST":
        ok, error = validate_student_id(student_id)
        if ok:
            session.clear()
            session["student_id"] = student_id
            if is_shared_id(student_id):
                start_shared_visit("login")
            if app_id:
                return redirect(url_for("app_detail", request_id=app_id))
            return redirect(url_for("index"))

    return render_template("login.html", error=error, student_id=student_id, app_id=app_id)


@app.route('/logout')
def logout():
    session.clear()
    return redirect(url_for('login'))


@app.route('/index')
def index():
    if 'student_id' not in session: return redirect(url_for('login'))
    my_apps = requests_db.list_by_student(DATABASE, session['student_id'])

    # 自分のアプリ一覧にもURLを付与
    for app_row in my_apps:
        app_row.public_url = generate_public_url(app_row)

    new_apps = requests_db.group_new_comments(requests_db.list_new_comments(DATABASE, session['student_id']))
    return render_template('index.html', my_apps=my_apps, new_apps=new_apps)


@app.route('/search')
def search():
    q = request.args.get('q', '')
    # requests_db.py の search を利用
    results = requests_db.search(DATABASE, status='public', student_id=q)

    # 取得した各行に対して URL を付与
    processed_results = []
    for row in results:
        # RequestRowオブジェクトに動的URLをセット
        row.public_url = generate_public_url(row)
        processed_results.append(row)

    return render_template('search.html', results=processed_results, query=q)


@app.route('/app/<int:request_id>', methods=['GET', 'POST'])
def app_detail(request_id):
    if 'student_id' not in session: return redirect(url_for('login'))
    db = get_db()
    if request.method == 'POST':
        # 検索結果画面に戻るためのクエリを、投稿後もフォームの隠しフィールドから引き継ぐ
        q = request.form.get('q', '')
        cur = db.execute("INSERT INTO comments (request_id, author_id, parent_id, content) VALUES (?, ?, ?, ?)",
                         (request_id, session['student_id'], request.form.get('parent_id'), request.form.get('content')))
        log_shared_access("comment", comment_id=cur.lastrowid, request_id=request_id,
                          content=request.form.get('content'))
        db.commit()
        return redirect(url_for('app_detail', request_id=request_id, q=q))
    # 検索結果画面から遷移してきた場合は ?q= に検索語が入っている
    q = request.args.get('q', '')
    # 特定のアプリ情報を取得
    app_info = requests_db.get_by_id(DATABASE, request_id)
    # この画面を開いたら、このアプリの新着は読んだことにする（今回だけ「新着」の印を付けて見せる）
    news = [c for c in requests_db.list_new_comments(DATABASE, session['student_id']) if c['request_id'] == request_id]
    new_labels = {c['comment_id']: '新着（編集）' if c['is_edit'] else '新着' for c in news}
    comments = get_comment_tree(request_id)
    requests_db.mark_comments_read(DATABASE, session['student_id'], request_id, news)
    return render_template('detail.html', app=app_info, comments=comments, q=q, new_labels=new_labels)


@app.route('/app/<int:request_id>/overview', methods=['POST'])
def update_overview(request_id):
    if 'student_id' not in session:
        return redirect(url_for('login'))

    q = request.form.get('q', '')
    desc = request.form.get('app_desc', '')
    ok = requests_db.update_app_desc(
        DATABASE,
        request_id,
        student_id=session['student_id'],
        app_desc=desc,
    )
    # 失敗時は他人のアプリ等。とりあえず詳細へ戻す（必要なら 403 にしてもOK）
    return redirect(url_for('app_detail', request_id=request_id, q=q))


@app.route('/comment/<int:comment_id>/edit', methods=['GET', 'POST'])
def edit_comment(comment_id):
    if 'student_id' not in session:
        return redirect(url_for('login'))

    db = get_db()
    c = db.execute("SELECT * FROM comments WHERE comment_id = ?", (comment_id,)).fetchone()
    if c is None:
        return redirect(url_for('index'))

    # GET なら ?q=、POST ならフォームの隠しフィールドから引き継ぐ
    q = request.values.get('q', '')

    # 本人チェック
    if str(c["author_id"]) != str(session["student_id"]):
        return redirect(url_for('app_detail', request_id=int(c["request_id"]), q=q))

    if request.method == 'POST':
        new_content = (request.form.get('content') or '').strip()
        # 空のときと、内容が変わっていないときは、編集にしない（新着のお知らせも出さない）
        if not new_content or new_content.splitlines() == c["content"].strip().splitlines():
            return redirect(url_for('app_detail', request_id=int(c["request_id"]), q=q))

        # edit_no は、これまでのどの編集よりも大きい番号にする。comment_reads も見るのは、
        # いちばん新しい編集のコメントが消されたときに、だれかが読んだ番号をもう一度使わないため
        db.execute(
            "UPDATE comments SET content = ?, updated_at = CURRENT_TIMESTAMP, edited = 1, "
            "edit_no = 1 + MAX((SELECT MAX(edit_no) FROM comments), "
            "(SELECT COALESCE(MAX(last_edit_no), 0) FROM comment_reads)) "
            "WHERE comment_id = ?",
            (new_content, comment_id),
        )
        log_shared_access("edit", comment_id=comment_id, request_id=int(c["request_id"]), content=new_content)
        db.commit()
        return redirect(url_for('app_detail', request_id=int(c["request_id"]), q=q))

    # GET は編集画面（テンプレを用意）
    return render_template('comment_edit.html', comment=dict(c), q=q)


@app.route('/comment/<int:comment_id>/delete', methods=['POST'])
def delete_comment(comment_id):
    if 'student_id' not in session:
        return redirect(url_for('login'))

    db = get_db()
    c = db.execute("SELECT * FROM comments WHERE comment_id = ?", (comment_id,)).fetchone()
    if c is None:
        return redirect(url_for('index'))

    q = request.form.get('q', '')

    # 本人チェック
    if str(c["author_id"]) != str(session["student_id"]):
        return redirect(url_for('app_detail', request_id=int(c["request_id"]), q=q))

    req_id = int(c["request_id"])

    # 返信がある場合の扱い：消すとツリーが崩れるので「本文だけ削除扱い」にする（安全）
    has_replies = db.execute(
        "SELECT 1 FROM comments WHERE parent_id = ? LIMIT 1",
        (comment_id,)
    ).fetchone() is not None

    if has_replies:
        db.execute(
            "UPDATE comments "
            "SET content = ?, updated_at = CURRENT_TIMESTAMP, edited = 1 "
            "WHERE comment_id = ?",
            (requests_db.DELETED_COMMENT_TEXT, comment_id)
        )
    else:
        # 返信が無いコメントは物理削除でOK
        db.execute("DELETE FROM comments WHERE comment_id = ?", (comment_id,))

    # 消された本文も残す（消した後でも追えるように）
    log_shared_access("delete", comment_id=comment_id, request_id=req_id, content=c["content"])
    db.commit()
    return redirect(url_for('app_detail', request_id=req_id, q=q))


if __name__ == '__main__':
    init_community_db()
    port = int(os.environ.get("PORT", 5002))
    app.run(host='0.0.0.0', port=port)