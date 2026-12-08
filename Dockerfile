# syntax=docker/dockerfile:1.7.
# ---------------------------------------------------------------------------
# QuickNotes - multi-stage build
#   Stage 1 (frontend-build): Node builds the static frontend   -> /frontend/dist
#   Stage 2 (python-build)  : pip installs dependencies into a venv -> /opt/venv
#   Stage 3 (runtime)       : small Alpine Python image with only the venv,
#                             the app code and the built frontend; runs as non-root
# Only stage 3 ships. Node, npm, pip caches and build tools are left behind.
# ---------------------------------------------------------------------------

ARG PYTHON_VERSION=3.13
ARG NODE_VERSION=22

# ---------- Stage 1: build the frontend ----------
FROM node:${NODE_VERSION}-alpine AS frontend-build
WORKDIR /frontend
# Copy the dependency manifests first so this layer stays cached until they change
COPY frontend/package.json frontend/package-lock.json ./
RUN npm ci --no-audit --no-fund
COPY frontend/ ./
RUN npm run build

# ---------- Stage 2: install Python dependencies ----------
FROM python:${PYTHON_VERSION}-alpine AS python-build
ENV PIP_NO_CACHE_DIR=1 \
    PIP_DISABLE_PIP_VERSION_CHECK=1
WORKDIR /build
RUN python -m venv /opt/venv
ENV PATH="/opt/venv/bin:$PATH"
COPY backend/requirements.txt .
RUN pip install -r requirements.txt \
 # strip files the runtime never needs, to shrink the final image
 && find /opt/venv -type d -name "__pycache__" -prune -exec rm -rf {} + \
 && find /opt/venv -type d -name "tests" -prune -exec rm -rf {} + \
 && pip uninstall -y pip

# ---------- Stage 3: runtime ----------
FROM python:${PYTHON_VERSION}-alpine AS runtime

ARG APP_VERSION=1.0.0
LABEL org.opencontainers.image.title="quicknotes" \
      org.opencontainers.image.description="FastAPI + PostgreSQL + Redis notes app (multi-stage build)" \
      org.opencontainers.image.version="${APP_VERSION}"

ENV PATH="/opt/venv/bin:$PATH" \
    PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    STATIC_DIR=/app/static \
    APP_VERSION=${APP_VERSION}

# Create an unprivileged user with a fixed UID/GID (10001) and no login shell or home directory
RUN addgroup -S -g 10001 app \
 && adduser -S -D -H -u 10001 -G app -s /sbin/nologin app \
 # remove pip from the base image too; the runtime installs nothing
 && rm -rf /usr/local/lib/python*/site-packages/pip* /usr/local/bin/pip*

WORKDIR /app
COPY --from=python-build --chown=root:root /opt/venv /opt/venv
COPY --chown=root:root backend/app ./app
COPY --from=frontend-build --chown=root:root /frontend/dist ./static

# Files stay owned by root and read-only to the app user, so a compromised process cannot modify the code
USER 10001:10001

EXPOSE 8000

# Healthy only when the API answers AND PostgreSQL and Redis respond (checked inside /api/health)
HEALTHCHECK --interval=15s --timeout=5s --start-period=20s --retries=3 \
  CMD ["python", "-c", "import sys,urllib.request; sys.exit(0 if urllib.request.urlopen('http://127.0.0.1:8000/api/health', timeout=4).status == 200 else 1)"]

CMD ["uvicorn", "app.main:app", "--host", "0.0.0.0", "--port", "8000", "--proxy-headers", "--no-server-header"]
