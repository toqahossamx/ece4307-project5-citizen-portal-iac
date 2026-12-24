"""Smoke tests. They run against a real PostgreSQL, like production does."""
import base64
import hashlib
import hmac
import json
import os
import sys
import time

import pytest
from cryptography.hazmat.primitives import serialization
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey

os.environ.setdefault("SIGNING_KEY_B64", base64.b64encode(Ed25519PrivateKey.generate().private_bytes(
    serialization.Encoding.PEM, serialization.PrivateFormat.PKCS8,
    serialization.NoEncryption())).decode())
os.environ.setdefault("KIOSK_KEY", "test-kiosk")
os.environ.setdefault("DB_SSLMODE", "disable")
sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "app"))
import app as portal  # noqa: E402

MOCK = {"full_name": "Mona Test", "national_id": "29901011234567", "service": "civil-certificate"}


@pytest.fixture()
def client():
    with portal.Db() as cur:
        cur.execute("DROP TABLE IF EXISTS ledger_blocks, citizen_requests, services")
    portal._ready = False
    return portal.app.test_client()


def issue(client):
    r = client.post("/requests", json=MOCK)
    assert r.status_code == 201
    return r.get_json()


def run_sql(sql, *args):
    with portal.Db() as cur:
        cur.execute(sql, args)


def test_health_and_home(client):
    assert client.get("/health").get_json()["database"] == "ok"
    assert b"Citizen E-Services Portal" in client.get("/").data


def test_whoami_and_logo(client):
    assert client.get("/whoami").get_json()["cloud"] == "local"
    assert b"<svg" in client.get("/assets/logo.svg").data


def test_services_and_search(client):
    assert len(client.get("/services").get_json()) == 4
    assert client.get("/search?q=tax").get_json()["results"][0]["code"] == "tax-clearance"
    assert client.get("/search", query_string={"q": "' OR 1=1 --"}).get_json()["results"] == []


def test_issue_and_verify(client):
    first, second = issue(client), issue(client)
    assert second["block"]["prev_hash"] == first["block"]["block_hash"]
    for cert in (first, second):
        assert client.get(cert["verify_url"]).get_json()["result"] == "VALID"
    assert MOCK["national_id"] not in client.get("/requests").get_data(as_text=True)


def test_changed_record_is_detected(client):
    cert = issue(client)
    run_sql("UPDATE citizen_requests SET full_name = %s WHERE id = %s", "Mona Tesst", cert["id"])
    r = client.get(cert["verify_url"])
    assert r.status_code == 409 and r.get_json()["result"] == "TAMPERED"


def test_changed_or_deleted_block_is_detected(client):
    first, second = issue(client), issue(client)
    run_sql("UPDATE ledger_blocks SET record_hash = %s WHERE height = 1", "f" * 64)
    assert client.get(second["verify_url"]).get_json()["result"] == "TAMPERED"
    run_sql("DELETE FROM ledger_blocks WHERE height = 1")
    assert client.get(first["verify_url"]).get_json()["result"] == "TAMPERED"


def test_rebuilt_chain_is_caught_by_worm_digest(client, monkeypatch):
    cert = issue(client)
    monkeypatch.setattr(portal, "anchored_digest", lambda height: "digest-from-s3")
    assert "ledger does not match the S3 WORM digest" in client.get(cert["verify_url"]).get_json()["problems"]


def test_bad_input_and_login(client):
    assert client.post("/requests", json={**MOCK, "national_id": "123"}).status_code == 400
    assert client.post("/requests", json=["x"]).status_code == 400
    assert client.post("/requests", data="x").status_code == 400
    assert client.get("/verify/nope").status_code == 404
    assert client.post("/login", json={"national_id": "1", "password": "x"}).status_code == 401


def test_kiosk_needs_a_valid_signature(client):
    cert = issue(client)
    body = json.dumps({"kiosk_id": "k1", "tap_type": "QR", "certificate_id": cert["id"]}).encode()
    assert client.post("/api/kiosk/verify", data=body).status_code == 401
    stamp = str(int(time.time()))
    sig = hmac.new(b"test-kiosk", stamp.encode() + b"." + body, hashlib.sha256).hexdigest()
    head = {"X-Kiosk-Time": stamp, "X-Kiosk-Signature": sig, "Content-Type": "application/json"}
    assert client.post("/api/kiosk/verify", data=body, headers=head).get_json()["result"] == "VALID"
    old = {**head, "X-Kiosk-Time": "1"}
    assert client.post("/api/kiosk/verify", data=body, headers=old).status_code == 401


def test_qr_code(client):
    pytest.importorskip("segno")
    assert b"<svg" in client.get(issue(client)["qr_url"]).data
