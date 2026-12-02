#!/usr/bin/env bash
# Runs ON THE SERVER (from /opt/quicknotes). Called by the GitHub Actions deploy job, or by hand.
#   ./scripts/deploy.sh
# Optional env: IMAGE (registry image to run), GHCR_USER + GHCR_TOKEN (to pull a private image),
#               DOMAIN, SLACK_WEBHOOK_URL (see generate-env.sh)
# If the new version fails its health check, the previous working image is restored automatically.
set -euo pipefail
cd "$(dirname "$0")/.."
COMPOSE=(docker compose -f docker-compose.prod.yml)

./scripts/generate-env.sh
set -a; . ./.env; set +a

if [ -n "${GHCR_TOKEN:-}" ]; then
  echo "$GHCR_TOKEN" | docker login ghcr.io -u "${GHCR_USER:-token}" --password-stdin
fi

if [[ "$IMAGE" == */* ]]; then
  echo "Pulling $IMAGE"; "${COMPOSE[@]}" pull web
else
  echo "Building $IMAGE locally"; "${COMPOSE[@]}" build web
fi

echo "Starting the stack"
"${COMPOSE[@]}" up -d --remove-orphans
# config files are bind-mounted: tell Prometheus to re-read them, restart Alertmanager for its new config
curl -fsS -m 5 -X POST http://127.0.0.1:9090/-/reload >/dev/null 2>&1 || true
"${COMPOSE[@]}" restart alertmanager >/dev/null 2>&1 || true

healthy() { ./scripts/smoke-test.sh http://localhost >/tmp/smoke.log 2>&1; }
if healthy; then
  grep -v -E '^(LAST_GOOD_IMAGE)=' .env > .env.tmp && echo "LAST_GOOD_IMAGE=$IMAGE" >> .env.tmp && cat .env.tmp > .env && rm .env.tmp
  cat /tmp/smoke.log; echo "DEPLOY OK: $IMAGE"
  docker image prune -f >/dev/null 2>&1 || true
  exit 0
fi

cat /tmp/smoke.log; echo "DEPLOY FAILED health check: $IMAGE"
LAST=$(grep -E '^LAST_GOOD_IMAGE=' .env | tail -1 | cut -d= -f2- || true)
if [ -n "$LAST" ] && [ "$LAST" != "$IMAGE" ]; then
  echo "Rolling back to $LAST"
  IMAGE=$LAST "${COMPOSE[@]}" up -d web
  sleep 10; healthy && echo "ROLLBACK OK: running $LAST" || echo "ROLLBACK ALSO UNHEALTHY"
fi
"${COMPOSE[@]}" logs --tail 40 web || true
exit 1
