"""Unit tests for the QuickNotes API (no real database needed)."""

import psycopg
import pytest
import redis

import app.main as main

# ---------- health ----------


def test_health_ok(client):
    r = client.get("/api/health")
    assert r.status_code == 200
    body = r.json()
    assert body["status"] == "healthy"
    assert body["checks"] == {"postgres": "ok", "redis": "ok"}
    assert "uid" in body and "version" in body


def test_health_503_when_redis_down(client, fake_cache, monkeypatch):
    def broken_ping():
        raise redis.ConnectionError("redis is down")

    monkeypatch.setattr(fake_cache, "ping", broken_ping)
    r = client.get("/api/health")
    assert r.status_code == 503
    assert r.json()["checks"]["redis"].startswith("error")
    assert r.json()["checks"]["postgres"] == "ok"


def test_health_503_when_postgres_down(client, fake_db):
    fake_db.down = True
    r = client.get("/api/health")
    assert r.status_code == 503
    assert r.json()["checks"]["postgres"] == "error: OperationalError"


# ---------- notes ----------


def test_notes_empty_at_start(client):
    r = client.get("/api/notes")
    assert r.status_code == 200
    assert r.json() == []


def test_create_note_returns_201(client):
    r = client.post("/api/notes", json={"text": "buy milk"})
    assert r.status_code == 201
    body = r.json()
    assert body["id"] == 1
    assert body["text"] == "buy milk"
    assert "created_at" in body


def test_notes_listed_newest_first(client):
    for text in ("first", "second", "third"):
        client.post("/api/notes", json={"text": text})
    texts = [n["text"] for n in client.get("/api/notes").json()]
    assert texts == ["third", "second", "first"]


@pytest.mark.parametrize(
    "payload",
    [{"text": ""}, {"text": "x" * 501}, {}, {"text": None}],
    ids=["empty", "too-long", "missing", "null"],
)
def test_invalid_note_rejected(client, payload):
    assert client.post("/api/notes", json=payload).status_code == 422


def test_note_of_max_length_accepted(client):
    assert client.post("/api/notes", json={"text": "x" * 500}).status_code == 201


def test_delete_note(client):
    note_id = client.post("/api/notes", json={"text": "temp"}).json()["id"]
    assert client.delete(f"/api/notes/{note_id}").status_code == 204
    assert client.get("/api/notes").json() == []


def test_delete_missing_note_returns_404(client):
    r = client.delete("/api/notes/999")
    assert r.status_code == 404
    assert r.json()["detail"] == "note not found"


# ---------- visits (Redis) ----------


def test_visit_counter_increments(client):
    assert client.post("/api/visits").json() == {"visits": 1}
    assert client.post("/api/visits").json() == {"visits": 2}


# ---------- startup ----------


def test_init_db_retries_then_succeeds(monkeypatch, fake_db):
    calls = {"n": 0}
    real_connect = fake_db.connect

    def flaky_connect():
        calls["n"] += 1
        if calls["n"] < 3:
            raise psycopg.OperationalError("starting up")
        return real_connect()

    monkeypatch.setattr(main, "db", flaky_connect)
    monkeypatch.setattr(main.time, "sleep", lambda _: None)
    main.init_db(retries=5)
    assert calls["n"] == 3


def test_init_db_gives_up_after_retries(monkeypatch, fake_db):
    fake_db.down = True
    monkeypatch.setattr(main.time, "sleep", lambda _: None)
    with pytest.raises(psycopg.OperationalError):
        main.init_db(retries=3)


# ---------- metrics ----------


def test_metrics_endpoint_exposes_prometheus_format(client):
    client.get("/api/notes")
    client.post("/api/notes", json={"text": "m"})
    r = client.get("/metrics")
    assert r.status_code == 200
    assert r.headers["content-type"].startswith("text/plain")
    body = r.text
    assert 'http_requests_total{method="GET",path="/api/notes",status="200"}' in body
    assert 'http_requests_total{method="POST",path="/api/notes",status="201"}' in body
    assert "http_request_duration_seconds_bucket" in body
    assert "quicknotes_notes_total 1.0" in body


def test_metrics_not_counted_and_survive_db_outage(client, fake_db):
    fake_db.down = True
    assert client.get("/metrics").status_code == 200
    assert 'path="/metrics"' not in client.get("/metrics").text


def test_health_sets_dependency_gauges(client):
    client.get("/api/health")
    body = client.get("/metrics").text
    assert 'quicknotes_dependency_up{name="postgres"} 1.0' in body
    assert 'quicknotes_dependency_up{name="redis"} 1.0' in body
