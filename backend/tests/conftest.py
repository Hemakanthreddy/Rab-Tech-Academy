"""Shared test fixtures.

Unit tests replace PostgreSQL with a small in-memory fake and Redis with fakeredis,
so they run in milliseconds with no services. Integration tests (tests/test_integration.py)
use the real services that the CI job starts.
"""

from datetime import UTC, datetime

import fakeredis
import psycopg
import pytest
from fastapi.testclient import TestClient

import app.main as main


class FakeCursor:
    def __init__(self, rows=None, rowcount=0):
        self._rows = rows or []
        self.rowcount = rowcount

    def fetchone(self):
        return self._rows[0] if self._rows else None

    def fetchall(self):
        return self._rows


class FakeDB:
    """Understands exactly the SQL statements that app/main.py sends."""

    def __init__(self):
        self.notes = []  # (id, text, created_at)
        self.next_id = 1
        self.down = False

    def connect(self):
        if self.down:
            raise psycopg.OperationalError("database is down")
        return FakeConnection(self)


class FakeConnection:
    def __init__(self, store: FakeDB):
        self.store = store

    def __enter__(self):
        return self

    def __exit__(self, *exc):
        return False

    def execute(self, sql, params=()):
        s = " ".join(sql.split()).upper()
        if s.startswith("CREATE TABLE") or s == "SELECT 1":
            return FakeCursor()
        if s.startswith("SELECT COUNT(*) FROM NOTES"):
            return FakeCursor([(len(self.store.notes),)])
        if s.startswith("INSERT INTO NOTES"):
            row = (self.store.next_id, params[0], datetime.now(UTC))
            self.store.next_id += 1
            self.store.notes.append(row)
            return FakeCursor([(row[0], row[2])])
        if s.startswith("SELECT ID, TEXT, CREATED_AT FROM NOTES"):
            return FakeCursor(sorted(self.store.notes, key=lambda r: r[0], reverse=True)[:100])
        if s.startswith("DELETE FROM NOTES"):
            before = len(self.store.notes)
            self.store.notes = [r for r in self.store.notes if r[0] != params[0]]
            return FakeCursor(rowcount=before - len(self.store.notes))
        raise AssertionError(f"unexpected SQL in test: {sql}")


@pytest.fixture
def fake_db(monkeypatch):
    store = FakeDB()
    monkeypatch.setattr(main, "db", store.connect)
    return store


@pytest.fixture
def fake_cache(monkeypatch):
    cache = fakeredis.FakeRedis(decode_responses=True)
    monkeypatch.setattr(main, "cache", cache)
    return cache


@pytest.fixture
def client(fake_db, fake_cache):
    with TestClient(main.app) as c:  # "with" runs the startup (lifespan) code
        yield c
