"""National Citizen Digital Identity & E-Services Portal (course prototype, mock data only)."""
import base64
import hashlib
import hmac
import json
import logging
import os
import secrets
import socket
import time

import psycopg2
from cryptography.exceptions import InvalidSignature
from cryptography.hazmat.primitives import serialization
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey
from flask import Flask, Response, abort, jsonify, render_template_string, request, send_from_directory

VERSION = os.environ.get("APP_VERSION", "v2.0")
CLOUD = os.environ.get("CLOUD_NAME", "local")
BANNER = "Deployed with Terraform"

app = Flask(__name__)
logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(message)s")
log = logging.getLogger("portal")

SERVICES = [
    ("digital-id", "Digital ID", "Issue or renew a national digital identity"),
    ("tax-clearance", "Tax Filing", "File a return and receive a tax clearance"),
    ("drivers-license", "Driver's License", "Renew a driving licence"),
    ("civil-certificate", "Civil Certificates", "Birth, marriage and family certificates"),
]
GENESIS = "0" * 64
LEDGER_LOCK = 4307  # advisory lock: one ledger writer at a time across all containers
WORM_BUCKET = os.environ.get("WORM_BUCKET", "")
ASSET_BUCKET = os.environ.get("ASSET_BUCKET", "")


# ---------- helpers ----------
def signing_key():
    """Ed25519 key, delivered as base64 PEM by SSM Parameter Store. Never stored in the image."""
    encoded = os.environ.get("SIGNING_KEY_B64")
    if not encoded:
        raise RuntimeError("SIGNING_KEY_B64 is not set")
    return serialization.load_pem_private_key(base64.b64decode(encoded), password=None)


def sha256(text):
    return hashlib.sha256(text.encode()).hexdigest()


def canonical(obj):
    return json.dumps(obj, sort_keys=True, separators=(",", ":"), ensure_ascii=False)


def connect():
    return psycopg2.connect(
        host=os.environ["DB_HOST"], port=os.environ.get("DB_PORT", "5432"),
        dbname=os.environ.get("DB_NAME", "citizen_portal"), user=os.environ["DB_USER"],
        password=os.environ["DB_PASS"], sslmode=os.environ.get("DB_SSLMODE", "require"),
        connect_timeout=4)


class Db:
    """One connection per request block: commit on success, roll back on error, always close."""

    def __enter__(self):
        self.conn = connect()
        self.cur = self.conn.cursor()
        return self.cur

    def __exit__(self, exc_type, exc, tb):
        try:
            if exc_type:
                self.conn.rollback()
            else:
                self.conn.commit()
        finally:
            self.conn.close()


def init_db():
    with Db() as cur:
        cur.execute("SELECT pg_advisory_xact_lock(%s)", (LEDGER_LOCK,))
        cur.execute("""CREATE TABLE IF NOT EXISTS services (
            code TEXT PRIMARY KEY, name TEXT NOT NULL, description TEXT NOT NULL)""")
        cur.execute("""CREATE TABLE IF NOT EXISTS citizen_requests (
            id TEXT PRIMARY KEY, full_name TEXT NOT NULL, national_id TEXT NOT NULL,
            service TEXT NOT NULL REFERENCES services(code), status TEXT NOT NULL,
            salt TEXT NOT NULL, signature TEXT NOT NULL,
            created_at TIMESTAMPTZ NOT NULL DEFAULT now())""")
        cur.execute("""CREATE TABLE IF NOT EXISTS ledger_blocks (
            height INTEGER PRIMARY KEY, request_id TEXT NOT NULL, record_hash TEXT NOT NULL,
            prev_hash TEXT NOT NULL, block_hash TEXT NOT NULL,
            created_at TIMESTAMPTZ NOT NULL DEFAULT now())""")
        for row in SERVICES:
            cur.execute("INSERT INTO services VALUES (%s, %s, %s) ON CONFLICT (code) DO NOTHING", row)


_ready = False


@app.before_request
def ensure_schema():
    global _ready
    if not _ready and request.path != "/whoami":
        try:
            init_db()
            _ready = True
        except Exception as exc:  # /health reports the failure; other routes return 503
            log.error("DB_INIT_FAILED %s", type(exc).__name__)
            return jsonify(status="error", database="unavailable"), 503
    return None


@app.after_request
def harden(resp):
    resp.headers["X-Content-Type-Options"] = "nosniff"
    resp.headers["X-Frame-Options"] = "DENY"
    resp.headers["Content-Security-Policy"] = (
        "default-src 'self'; style-src 'self' 'unsafe-inline'; script-src 'self' 'unsafe-inline'")
    log.info("REQ %s %s %s ip=%s", request.method, request.path, resp.status_code,
             request.headers.get("CF-Connecting-IP", request.remote_addr))
    return resp


# ---------- ledger ----------
def record_hash(row):
    """Salted hash of the citizen record. Only this hash enters the ledger, never the PII."""
    rid, name, nid, service, status, salt = row
    return sha256(salt + canonical({"id": rid, "name": name, "nid": nid,
                                    "service": service, "status": status}))


def block_hash(height, request_id, rec_hash, prev):
    return sha256(f"{height}|{request_id}|{rec_hash}|{prev}")


def s3():
    import boto3
    return boto3.client("s3")


def anchor(height, digest):
    """Copy the block hash to the Object Lock bucket, outside the database's reach."""
    if not WORM_BUCKET:
        return False
    s3().put_object(Bucket=WORM_BUCKET, Key=f"digests/{height:08d}.txt", Body=digest.encode())
    return True


def anchored_digest(height):
    """Read the FIRST version of the digest, so a later overwrite cannot hide tampering."""
    if not WORM_BUCKET:
        return None
    key = f"digests/{height:08d}.txt"
    client = s3()
    versions = [v for v in client.list_object_versions(Bucket=WORM_BUCKET, Prefix=key).get("Versions", [])
                if v["Key"] == key]
    if not versions:
        return ""
    first = min(versions, key=lambda v: v["LastModified"])
    return client.get_object(Bucket=WORM_BUCKET, Key=key,
                             VersionId=first["VersionId"])["Body"].read().decode()


def check_request(rid):
    """Return (found, problems, block) after recomputing every link up to the certificate."""
    with Db() as cur:
        cur.execute("""SELECT id, full_name, national_id, service, status, salt, signature
                       FROM citizen_requests WHERE id = %s""", (rid,))
        row = cur.fetchone()
        cur.execute("""SELECT height, request_id, record_hash, prev_hash, block_hash
                       FROM ledger_blocks ORDER BY height""")
        blocks = cur.fetchall()
    mine = next((b for b in blocks if b[1] == rid), None)
    if row is None and mine is None:
        return False, [], None
    problems, prev, expected = [], GENESIS, 1
    for height, req_id, rec, prev_h, blk in blocks:
        if height != expected or prev_h != prev or blk != block_hash(height, req_id, rec, prev_h):
            problems.append(f"hash chain broken at block {height}")
            break
        prev, expected = blk, height + 1
        if mine and height == mine[0]:
            break
    if row is None:
        problems.append("citizen record deleted")
    elif mine is None:
        problems.append("ledger block deleted")
    else:
        now_hash = record_hash(row[:6])
        if now_hash != mine[2]:
            problems.append("record does not match its ledger hash")
        try:
            signing_key().public_key().verify(base64.b64decode(row[6]), now_hash.encode())
        except (InvalidSignature, ValueError):
            problems.append("Ed25519 signature invalid")
        digest = anchored_digest(mine[0])
        if digest is not None and digest != mine[4]:
            problems.append("ledger does not match the S3 WORM digest")
    return True, problems, mine


# ---------- pages ----------
PAGE = """<!doctype html><html lang="en"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1"><title>Citizen E-Services Portal</title>
<style>
body{margin:0;font:16px/1.5 system-ui,sans-serif;color:#17211d;background:#f5f7f4}
header{background:#0d4a3a;color:#fff;padding:20px 24px;display:flex;gap:16px;align-items:center}
header img{height:44px} h1{font-size:22px;margin:0} main{max-width:860px;margin:auto;padding:24px}
.note{background:#fff3cf;padding:10px 14px;border-radius:6px} li{margin:6px 0}
form{display:grid;gap:12px;max-width:420px} input,select,button{font:inherit;padding:10px;border:1px solid #9aa8a1;border-radius:6px}
button{background:#0d4a3a;color:#fff;cursor:pointer} pre{background:#fff;padding:14px;overflow:auto;border-radius:6px}
footer{color:#56645d;font-size:14px;padding:24px;text-align:center}
</style></head><body>
<header><img src="/assets/logo.svg" alt=""><h1>Citizen E-Services Portal</h1></header>
<main><p class="note"><b>{{ version }}</b> &middot; {{ banner }}</p>
<h2>Services</h2><ul>{% for s in services %}<li><b>{{ s[1] }}</b>: {{ s[2] }}</li>{% endfor %}</ul>
<h2>Request a certificate</h2><p>Course prototype. Enter mock data only.</p>
<form id="f"><label>Full name <input name="full_name" required value="Mona Test"></label>
<label>National ID (14 digits) <input name="national_id" required pattern="[0-9]{14}" value="29901011234567"></label>
<label>Service <select name="service">{% for s in services %}<option value="{{ s[0] }}">{{ s[1] }}</option>{% endfor %}</select></label>
<button>Submit request</button></form><div id="qr"></div><pre id="out" hidden></pre></main>
<footer>ECE4307 Case Study 5 &middot; {{ cloud }} &middot; served by {{ host }}</footer>
<script>
document.getElementById('f').addEventListener('submit', async e => {
  e.preventDefault();
  const r = await fetch('/requests', {method:'POST', headers:{'Content-Type':'application/json'},
    body: JSON.stringify(Object.fromEntries(new FormData(e.target)))});
  const d = await r.json(), out = document.getElementById('out');
  out.hidden = false; out.textContent = JSON.stringify(d, null, 2);
  const q = document.getElementById('qr'); q.textContent = '';
  if (d.id) { const i = new Image(180, 180); i.src = '/qr/' + d.id + '.svg'; i.alt = 'QR code to verify the certificate'; q.append(i); }
});
</script></body></html>"""


@app.get("/")
def index():
    return render_template_string(PAGE, services=SERVICES, version=VERSION, banner=BANNER,
                                  host=socket.gethostname(), cloud=CLOUD)


@app.get("/assets/<name>")
def asset(name):
    """Stream website assets from the private S3 bucket (the bucket itself is never public)."""
    if name not in {"logo.svg"}:
        abort(404)
    if not ASSET_BUCKET:  # Azure, GCP and local runs use the copy inside the image
        return send_from_directory(app.root_path, name, mimetype="image/svg+xml")
    try:
        body = s3().get_object(Bucket=ASSET_BUCKET, Key=f"assets/{name}")["Body"].read()
    except Exception as exc:
        log.warning("ASSET_MISSING %s", type(exc).__name__)
        abort(404)
    return Response(body, mimetype="image/svg+xml", headers={"Cache-Control": "public, max-age=300"})


@app.get("/health")
def health():
    try:
        with Db() as cur:
            cur.execute("SELECT 1")
            cur.fetchone()
    except Exception as exc:
        log.error("HEALTH_DB_FAILED %s", type(exc).__name__)
        return jsonify(status="error", database="unavailable"), 503
    return jsonify(status="ok", database="ok", version=VERSION)


@app.get("/whoami")
def whoami():
    h = request.headers
    return jsonify(tcp_peer=request.remote_addr, cf_connecting_ip=h.get("CF-Connecting-IP"),
                   cf_ipcountry=h.get("CF-IPCountry"), cf_ray=h.get("CF-Ray"),
                   container_hostname=socket.gethostname(), version=VERSION, cloud=CLOUD)


@app.get("/services")
def services():
    with Db() as cur:
        cur.execute("SELECT code, name, description FROM services ORDER BY code")
        rows = cur.fetchall()
    return jsonify([{"code": c, "name": n, "description": d} for c, n, d in rows])


@app.get("/search")
def search():
    q = request.args.get("q", "")[:200]
    with Db() as cur:
        cur.execute("SELECT code, name FROM services WHERE name ILIKE %s ORDER BY code", (f"%{q}%",))
        rows = cur.fetchall()
    return jsonify(q=q, results=[{"code": c, "name": n} for c, n in rows])


@app.get("/requests")
def list_requests():
    with Db() as cur:
        cur.execute("""SELECT id, service, status, national_id FROM citizen_requests
                       ORDER BY created_at DESC LIMIT 20""")
        rows = cur.fetchall()
    return jsonify([{"id": i, "service": s, "status": st, "national_id": "*" * 10 + n[-4:]}
                    for i, s, st, n in rows])


@app.post("/requests")
def create_request():
    data = request.get_json(silent=True)
    if not isinstance(data, dict):
        return jsonify(error="send a JSON object"), 400
    name = str(data.get("full_name", "")).strip()
    nid = str(data.get("national_id", "")).strip()
    service = str(data.get("service", "")).strip()
    if not 2 <= len(name) <= 100:
        return jsonify(error="full_name must be 2 to 100 characters"), 400
    if not (len(nid) == 14 and nid.isascii() and nid.isdigit()):
        return jsonify(error="national_id must be 14 digits"), 400
    if service not in {s[0] for s in SERVICES}:
        return jsonify(error="unknown service"), 400
    rid, salt, status = secrets.token_hex(8), secrets.token_hex(16), "ISSUED"
    rec = record_hash((rid, name, nid, service, status, salt))
    signature = base64.b64encode(signing_key().sign(rec.encode())).decode()
    with Db() as cur:
        cur.execute("SELECT pg_advisory_xact_lock(%s)", (LEDGER_LOCK,))
        cur.execute("SELECT height, block_hash FROM ledger_blocks ORDER BY height DESC LIMIT 1")
        last = cur.fetchone()
        height, prev = (last[0] + 1, last[1]) if last else (1, GENESIS)
        blk = block_hash(height, rid, rec, prev)
        cur.execute("""INSERT INTO citizen_requests
            (id, full_name, national_id, service, status, salt, signature)
            VALUES (%s, %s, %s, %s, %s, %s, %s)""", (rid, name, nid, service, status, salt, signature))
        cur.execute("""INSERT INTO ledger_blocks (height, request_id, record_hash, prev_hash, block_hash)
            VALUES (%s, %s, %s, %s, %s)""", (height, rid, rec, prev, blk))
        anchored = anchor(height, blk)  # an S3 failure rolls the database back too
    log.info("LEDGER_APPEND height=%s request=%s anchored=%s", height, rid, anchored)
    return jsonify(id=rid, status=status, verify_url=f"/verify/{rid}", qr_url=f"/qr/{rid}.svg",
                   credential={"type": service, "record_hash": rec, "signature": signature,
                               "algorithm": "Ed25519"},
                   block={"height": height, "prev_hash": prev, "block_hash": blk,
                          "anchored_to_s3": anchored}), 201


@app.get("/verify/<rid>")
def verify(rid):
    found, problems, block = check_request(rid)
    if not found:
        return jsonify(id=rid, result="NOT_FOUND"), 404
    if problems:
        # CloudWatch metric filter p5-integrity-breach matches this exact word.
        log.error("INTEGRITY_BREACH request=%s problems=%s", rid, "; ".join(problems))
        return jsonify(id=rid, result="TAMPERED", problems=problems), 409
    return jsonify(id=rid, result="VALID", block_height=block[0], block_hash=block[4])


@app.get("/qr/<rid>.svg")
def qr(rid):
    if len(rid) != 16 or any(c not in "0123456789abcdef" for c in rid):
        abort(404)
    import io
    import segno
    base = os.environ.get("PUBLIC_URL", request.host_url.rstrip("/"))
    buf = io.BytesIO()
    segno.make(f"{base}/verify/{rid}", error="m").save(buf, kind="svg", scale=5, border=4)
    return Response(buf.getvalue(), mimetype="image/svg+xml")


@app.post("/api/kiosk/verify")
def kiosk_verify():
    """Smart kiosk: the body is authenticated with HMAC-SHA256 and a 5 minute time window."""
    key = os.environ.get("KIOSK_KEY", "")
    stamp = request.headers.get("X-Kiosk-Time", "")
    given = request.headers.get("X-Kiosk-Signature", "")
    good = hmac.new(key.encode(), stamp.encode() + b"." + request.get_data(), hashlib.sha256).hexdigest()
    fresh = stamp.isascii() and stamp.isdigit() and abs(time.time() - int(stamp)) <= 300
    if not key or not fresh or not hmac.compare_digest(good.encode(), given.encode("utf-8", "replace")):
        return jsonify(error="kiosk not authenticated"), 401
    data = request.get_json(silent=True)
    if not isinstance(data, dict):
        return jsonify(error="send a JSON object"), 400
    rid = str(data.get("certificate_id", ""))
    found, problems, _ = check_request(rid)
    result = "NOT_FOUND" if not found else "TAMPERED" if problems else "VALID"
    log.info("KIOSK_TAP kiosk=%r type=%r result=%s", str(data.get("kiosk_id"))[:40],
             str(data.get("tap_type"))[:20], result)
    return jsonify(kiosk_id=data.get("kiosk_id"), certificate_id=rid, result=result)


@app.post("/login")
def login():
    log.info("LOGIN_FAILED")
    return jsonify(error="invalid national ID or password"), 401


@app.get("/admin")
def admin():
    with Db() as cur:
        cur.execute("SELECT count(*) FROM citizen_requests")
        requests_n = cur.fetchone()[0]
        cur.execute("SELECT count(*) FROM ledger_blocks")
        blocks_n = cur.fetchone()[0]
    return jsonify(panel="Civil Registry Officer (mock)", requests=requests_n, ledger_blocks=blocks_n)
