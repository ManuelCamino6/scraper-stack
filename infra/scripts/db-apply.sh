#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(git rev-parse --show-toplevel 2>/dev/null || pwd)"
ENV_FILE="${ROOT_DIR}/.env"
DC="docker compose --env-file ${ENV_FILE} -f ${ROOT_DIR}/infra/docker-compose.yml"

# Obtener id del contenedor de PG
PGC=$($DC ps -q pg)

# Aplicar todas las migraciones en orden
cat ${ROOT_DIR}/migrations/*.sql | docker exec -i "$PGC" psql -U postgres -d ${POSTGRES_DB:-scrape}
echo "Migraciones aplicadas."
