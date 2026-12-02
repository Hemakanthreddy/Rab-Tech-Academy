"""QuickNotes API: FastAPI backend with PostgreSQL (notes) and Redis (visit counter).

It also serves the built frontend from STATIC_DIR, so one container runs the whole app.
"""

import os
import time
from contextlib import asynccontextmanager
from pathlib import Path

import psycopg
import redis
from fastapi import FastAPI, HTTPException, Request, Response
from fastapi.responses import JSONResponse
from fastapi.staticfiles import StaticFiles
from prometheus_client import CONTENT_TYPE_LATEST, Counter, Gauge, Histogram, generate_latest
from pydantic import BaseModel, Field

DATABASE_URL = os.environ.get("DATABASE_URL", "postgresql://app:app@db:5432/app")
REDIS_URL = os.environ.get("REDIS_URL", "redis://redis:6379/0")
STATIC_DIR = Path(os.environ.get("STATIC_DIR", "/app/static"))
APP_VERSION = os.environ.get("APP_VERSION", "dev")
STARTED_AT = time.time()

cache = redis.Redis.from_url(REDIS_URL, socket_timeout=2, socket_connect_timeout=2, decode_responses=True)


def db():
    return psycopg.connect(DATABASE_URL, connect_timeout=3)


def init_db(retries: int = 10, delay: float = 2.0) -> None:
    """Create the table, retrying while the database container starts up."""
    for attempt in range(1, retries + 1):
        try:
            with db() as conn:
                conn.execute(
                    """CREATE TABLE IF NOT EXISTS notes (
                           id SERIAL PRIMARY KEY,
                           text VARCHAR(500) NOT NULL,
                           created_at TIMESTAMPTZ NOT NULL DEFAULT now())"""
                )
            return
        except psycopg.OperationalError:
            if attempt == retries:
                raise
            time.sleep(delay)


@asynccontextmanager
async def lifespan(_: FastAPI):
    init_db()
    yield


app = FastAPI(title="QuickNotes", version=APP_VERSION, lifespan=lifespan)


# ---------------------------------------------------------------- Prometheus metrics
REQUESTS = Counter("http_requests_total", "HTTP requests", ["method", "path", "status"])
LATENCY = Histogram(
    "http_request_duration_seconds",
    "HTTP request latency in seconds",
    ["method", "path"],
    buckets=(0.025, 0.05, 0.1, 0.25, 0.3, 0.5, 1, 2.5, 5),
)
NOTES_TOTAL = Gauge("quicknotes_notes_total", "Notes currently stored in PostgreSQL")
DEPENDENCY_UP = Gauge("quicknotes_dependency_up", "1 if the dependency answered the last health check", ["name"])


@app.middleware("http")
async def record_metrics(request: Request, call_next):
    start = time.perf_counter()
    status = 500
    try:
        response = await call_next(request)
        status = response.status_code
        return response
    finally:
        route = request.scope.get("route")
        path = route.path if route else "unmatched"  # route template keeps label cardinality low
        if path != "/metrics":
            REQUESTS.labels(request.method, path, str(status)).inc()
            LATENCY.labels(request.method, path).observe(time.perf_counter() - start)


@app.get("/metrics", include_in_schema=False)
def metrics():
    try:
        with db() as conn:
            NOTES_TOTAL.set(conn.execute("SELECT count(*) FROM notes").fetchone()[0])
    except Exception:  # noqa: BLE001, S110 - metrics must still be served when the DB is down
        pass
    return Response(generate_latest(), media_type=CONTENT_TYPE_LATEST)


class NoteIn(BaseModel):
    text: str = Field(min_length=1, max_length=500)


@app.get("/api/health")
def health():
    """Used by the Docker HEALTHCHECK: 200 only when both PostgreSQL and Redis answer."""
    checks = {}
    try:
        with db() as conn:
            conn.execute("SELECT 1")
        checks["postgres"] = "ok"
    except Exception as exc:  # noqa: BLE001 - report any failure
        checks["postgres"] = f"error: {exc.__class__.__name__}"
    try:
        cache.ping()
        checks["redis"] = "ok"
    except Exception as exc:  # noqa: BLE001
        checks["redis"] = f"error: {exc.__class__.__name__}"
    for name, value in checks.items():
        DEPENDENCY_UP.labels(name).set(1 if value == "ok" else 0)
    healthy = all(v == "ok" for v in checks.values())
    body = {
        "status": "healthy" if healthy else "unhealthy",
        "checks": checks,
        "version": APP_VERSION,
        "uptime_seconds": round(time.time() - STARTED_AT, 1),
        "uid": os.getuid(),
    }
    return JSONResponse(body, status_code=200 if healthy else 503)


@app.get("/api/notes")
def list_notes():
    with db() as conn:
        rows = conn.execute("SELECT id, text, created_at FROM notes ORDER BY id DESC LIMIT 100").fetchall()
    return [{"id": r[0], "text": r[1], "created_at": r[2].isoformat()} for r in rows]


@app.post("/api/notes", status_code=201)
def add_note(note: NoteIn):
    with db() as conn:
        row = conn.execute("INSERT INTO notes (text) VALUES (%s) RETURNING id, created_at", (note.text,)).fetchone()
    return {"id": row[0], "text": note.text, "created_at": row[1].isoformat()}


@app.delete("/api/notes/{note_id}", status_code=204)
def delete_note(note_id: int):
    with db() as conn:
        deleted = conn.execute("DELETE FROM notes WHERE id = %s", (note_id,)).rowcount
    if not deleted:
        raise HTTPException(status_code=404, detail="note not found")


@app.post("/api/visits")
def count_visit():
    return {"visits": cache.incr("visits")}


# Serve the built frontend (copied in from the Node build stage). Mounted last so /api/* wins.
if STATIC_DIR.is_dir():
    app.mount("/", StaticFiles(directory=STATIC_DIR, html=True), name="static")
