# QuickNotes - Cloud Deployment & Monitoring Capstone

A containerized FastAPI + PostgreSQL + Redis app deployed to AWS EC2 with a full
Prometheus / Alertmanager / Grafana monitoring stack, HTTPS reverse proxy, and a
GitHub Actions pipeline that tests, builds, deploys and smoke-tests every push to `main`.

**Live endpoint:** `http://<EC2_ELASTIC_IP>` (or your domain) - fill this in after the first deploy.
**Grafana:** `<live url>/grafana/` (user `admin`, password in `/opt/quicknotes/.env` on the server).

## Architecture

```
                        Internet
                            |  80 / 443 (only ports open, plus 22 from your IP)
                  +---------v----------+
                  |  Caddy (edge net)  |  auto HTTPS, security headers, /metrics -> 404
                  +----+----------+----+
             /, /api/* |          | /grafana/*
              +--------v--+   +---v-------+
              |  web      |   |  Grafana  |--- dashboards (provisioned)
              |  FastAPI  |   +---+-------+
              +--+-----+--+       | queries
        backend  |     |  backend |
   (internal net)|     |          |         monitoring net
          +------v-+ +-v------+  +v-----------+   +--------------+
          |Postgres| | Redis  |  | Prometheus |<--| node-exporter|
          +--------+ +--------+  +--+------+--+   +--------------+
                                    |      |  probes   +----------+
                      scrapes /metrics     +---------->| blackbox |
                                    |  alerts          +----------+
                              +-----v--------+
                              | Alertmanager |--> Slack (optional)
                              +--------------+
```

* Three Docker networks: `edge` (Caddy), `backend` (internal, no internet), `monitoring`.
* Only Caddy publishes ports. Prometheus and Alertmanager bind to `127.0.0.1` (reach them with an SSH tunnel).
* `web` runs as non-root with a read-only filesystem and all capabilities dropped.

## Pipeline (`.github/workflows/ci-cd.yml`)

| Stage | What it does |
|---|---|
| lint | ruff, hadolint, shellcheck |
| test | pytest with real Postgres + Redis service containers, coverage gate |
| monitoring-config | `promtool check config/rules`, `promtool test rules`, `amtool check-config`, dashboard JSON, `docker compose config` |
| docker | build, verify size < 150 MB and non-root, push `ghcr.io/<owner>/quicknotes:sha-<commit>` |
| deploy (main only) | ship configs over SSH, generate env on the server, pull image, `up -d`, health-gated, auto-rollback |
| smoke test | from the runner, against the public URL |

The deploy job is skipped (with a warning, CI stays green) until the `EC2_HOST` and `EC2_SSH_KEY` secrets exist.

## Automated environment-variable configuration

`scripts/generate-env.sh` runs on every deploy and is idempotent:

* first run creates `.env` (mode 600) with random `POSTGRES_PASSWORD` and `GRAFANA_ADMIN_PASSWORD`
* later runs never change an existing secret
* variables passed by the pipeline (`IMAGE`, `DOMAIN`, `SLACK_WEBHOOK_URL`, `APP_VERSION`) override `.env`
* detects the public IP (AWS IMDSv2) when no `DOMAIN` is set; with a domain, Caddy gets automatic HTTPS
* renders the uptime-probe target and the Alertmanager config (Slack receiver if a webhook is set)

Secrets live only in GitHub Secrets and in `.env` on the server. Nothing secret is in the repo or image.

## Deploy it (about 15 minutes)

1. **AWS account** and the AWS CLI configured (`aws configure`).
2. **Launch the server** from your laptop: `./deploy/aws-launch.sh`
   (Ubuntu 24.04, t3.small, 20 GB encrypted disk, Elastic IP, SSH allowed only from your IP, ports 80/443 open).
   It prints the three secrets to add. `deploy/ec2-user-data.sh` bootstraps Docker, UFW, key-only SSH and 2 GB swap.
3. **GitHub repo -> Settings -> Secrets and variables -> Actions**, add:
   * `EC2_HOST` - the Elastic IP
   * `EC2_USER` - `deploy`
   * `EC2_SSH_KEY` - contents of the `.pem` file
   * optional `DOMAIN` (A record -> the IP) for HTTPS, optional `SLACK_WEBHOOK_URL` for alerts
4. **Push to `main`.** The pipeline deploys; the live URL appears on the `production` environment and in the run summary.
5. Put the URL at the top of this README and submit.

The launch script is plain AWS CLI and was only linted here (no AWS account was available while building).
If you prefer the console, launch any Ubuntu 24.04 instance with `ec2-user-data.sh` as user data and open ports 22/80/443.

## Monitoring

* **Grafana** `/grafana/` - dashboard "QuickNotes Overview": uptime, 24h availability, latency p50/p95/p99, request and 5xx rate, status codes, notes count, firing alerts, CPU/memory/disk.
* **Prometheus** - `ssh -L 9090:localhost:9090 deploy@<ip>` then open http://localhost:9090
* **Uptime monitoring** - Blackbox exporter probes the public URL and `/api/health` (HTTP 200 and body `"status":"healthy"`, which checks Postgres and Redis).

| Alert | Fires when |
|---|---|
| EndpointDown | public health probe fails for 1 min |
| InternalHealthCheckFailing | `/api/health` unhealthy for 1 min |
| AppMetricsTargetDown | Prometheus cannot scrape the app for 1 min |
| DependencyDown | app reports Postgres or Redis down |
| TlsCertificateExpiringSoon | cert expires in < 14 days |
| HighErrorRate | 5xx ratio > 5% over 5 min and 1 h |
| HighLatencyP95 | p95 > 300 ms for 10 min |
| DiskSpaceLow / HighMemoryUsage / HighCpuUsage | host thresholds |

The thresholds come from the SLO workbook in task 1 (99.5% availability, p95 < 300 ms).

## Evidence in this repo (`docs/proof/`)

* `proof-1-healthy.txt` - Prometheus scraping the real app with real Postgres and Redis
* `proof-2-alert-firing.txt` - app stopped, `AppMetricsTargetDown` goes to FIRING
* `proof-3-static-checks.txt` - promtool rule tests, 19 backend tests, shellcheck, compose validation

## Rollback and operations

* `deploy.sh` records `LAST_GOOD_IMAGE` after a passing smoke test; if the new version fails it, the previous image is restored automatically.
* Logs: `docker compose -f docker-compose.prod.yml logs -f web`
* Clean up to stop AWS charges: release the Elastic IP, terminate the instance, delete the security group `quicknotes-prod-sg` and the key pair.

## Local development

`docker compose up --build` runs the app on http://localhost:8000 (see `docker-compose.yml`). Tests: `cd backend && pip install -r requirements-dev.txt && pytest`.
