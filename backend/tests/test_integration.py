"""Integration tests against REAL PostgreSQL and Redis.

Skipped unless INTEGRATION=1. In CI the test job starts postgres and redis
service containers and sets DATABASE_URL / REDIS_URL.
"""

import os
import uuid

import pytest
from fastapi.testclient import TestClient

from app.main import app

pytestmark = [
    pytest.mark.integration,
    pytest.mark.skipif(os.environ.get("INTEGRATION") != "1", reason="set INTEGRATION=1 to run"),
]


@pytest.fixture(scope="module")
def live_client():
    with TestClient(app) as c:
        yield c


def test_real_services_healthy(live_client):
    r = live_client.get("/api/health")
    assert r.status_code == 200, r.text
    assert r.json()["checks"] == {"postgres": "ok", "redis": "ok"}


def test_note_round_trip_in_postgres(live_client):
    text = f"integration-{uuid.uuid4().hex[:8]}"
    created = live_client.post("/api/notes", json={"text": text})
    assert created.status_code == 201
    note_id = created.json()["id"]

    assert text in [n["text"] for n in live_client.get("/api/notes").json()]
    assert live_client.delete(f"/api/notes/{note_id}").status_code == 204
    assert text not in [n["text"] for n in live_client.get("/api/notes").json()]


def test_visit_counter_in_redis(live_client):
    first = live_client.post("/api/visits").json()["visits"]
    second = live_client.post("/api/visits").json()["visits"]
    assert second == first + 1
