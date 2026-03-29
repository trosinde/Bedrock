#!/usr/bin/env bash
set -euo pipefail

# ─────────────────────────────────────────────────────────────────────────────
#  OSS Lakehouse Stack — Installer (mit SSO via Keycloak)
# ─────────────────────────────────────────────────────────────────────────────

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
BOLD='\033[1m'
NC='\033[0m'

log()     { printf "${BLUE}[INFO]${NC}  %s\n" "$*"; }
ok()      { printf "${GREEN}[  OK]${NC}  %s\n" "$*"; }
warn()    { printf "${YELLOW}[WARN]${NC}  %s\n" "$*"; }
die()     { printf "${RED}[FAIL]${NC}  %s\n" "$*" >&2; exit 1; }
section() { printf "\n${BOLD}── %s ──${NC}\n\n" "$*"; }

TARGET_DIR="${1:-./lakehouse}"

# ── Prerequisite-Check ───────────────────────────────────────────────────────

section "Prerequisite-Check"

command -v docker >/dev/null 2>&1 || die "docker ist nicht installiert."
ok "docker gefunden: $(docker --version)"

if docker compose version >/dev/null 2>&1; then
  ok "docker compose v2 gefunden: $(docker compose version --short)"
else
  die "docker compose v2 ist nicht installiert."
fi

command -v openssl >/dev/null 2>&1 || die "openssl ist nicht installiert."

# ── Konfiguration abfragen ───────────────────────────────────────────────────

section "Konfiguration"

read -p "Base-Domain [lakehouse.local]: " INPUT_DOMAIN
BASE_DOMAIN="${INPUT_DOMAIN:-lakehouse.local}"

# Domain validieren (nur Kleinbuchstaben, Zahlen, Punkte, Bindestriche)
if [[ ! "$BASE_DOMAIN" =~ ^[a-z0-9][a-z0-9.-]+[a-z0-9]$ ]]; then
  die "Ungueltige Domain: $BASE_DOMAIN"
fi

ok "Base-Domain: $BASE_DOMAIN"
log "Services werden unter *.${BASE_DOMAIN} erreichbar sein."

# Zielverzeichnis pruefen
if [ -d "$TARGET_DIR" ]; then
  warn "Verzeichnis '$TARGET_DIR' existiert bereits."
  read -p "Ueberschreiben? (j/N) " -n 1 -r REPLY
  echo
  if [[ ! "$REPLY" =~ ^[jJyY]$ ]]; then
    die "Abgebrochen."
  fi
  rm -rf "$TARGET_DIR"
fi

mkdir -p "$TARGET_DIR"
TARGET_DIR="$(cd "$TARGET_DIR" && pwd)"
log "Zielverzeichnis: $TARGET_DIR"

# ── .env generieren ──────────────────────────────────────────────────────────

section ".env generieren"

if [ -f "$TARGET_DIR/.env" ]; then
  warn ".env existiert bereits — ueberspringe Generierung."
else
  cat > "$TARGET_DIR/.env" <<EOF
# ── OSS Lakehouse Stack — Environment ──
# Automatisch generiert am $(date -Iseconds)

# Domain
BASE_DOMAIN=${BASE_DOMAIN}

# PostgreSQL
POSTGRES_USER=lakehouse
POSTGRES_PASSWORD=$(openssl rand -hex 24)
POSTGRES_DB=lakehouse

# MinIO
MINIO_ROOT_USER=minioadmin
MINIO_ROOT_PASSWORD=$(openssl rand -hex 24)

# Grafana
GRAFANA_ADMIN_PASSWORD=$(openssl rand -hex 24)

# Express Session Secret
SESSION_SECRET=$(openssl rand -hex 64)

# Manager App Port
MANAGER_PORT=8085

# Keycloak
KEYCLOAK_ADMIN=admin
KEYCLOAK_ADMIN_PASSWORD=$(openssl rand -hex 24)

# OIDC Client Secrets
OIDC_CLIENT_SECRET_GRAFANA=$(openssl rand -hex 24)
OIDC_CLIENT_SECRET_TRINO=$(openssl rand -hex 24)
OIDC_CLIENT_SECRET_NESSIE=$(openssl rand -hex 24)
OIDC_CLIENT_SECRET_MANAGER=$(openssl rand -hex 24)
OIDC_CLIENT_SECRET_AIRFLOW=$(openssl rand -hex 24)
OIDC_CLIENT_SECRET_OAUTH2PROXY=$(openssl rand -hex 24)

# oauth2-proxy
OAUTH2_PROXY_COOKIE_SECRET=$(openssl rand -base64 16)

# Airflow
AIRFLOW_FERNET_KEY=$(openssl rand -base64 32)
AIRFLOW_SECRET_KEY=$(openssl rand -hex 32)
EOF
  ok ".env erzeugt."
fi

# .env laden damit alle Secrets als Bash-Variablen verfuegbar sind
set -a
source "$TARGET_DIR/.env"
set +a
ok ".env geladen."

# ── Verzeichnisstruktur anlegen ──────────────────────────────────────────────

section "Verzeichnisstruktur anlegen"

mkdir -p "$TARGET_DIR"/{config/trino/catalog,config/prometheus,config/grafana/provisioning/datasources,config/keycloak,config/caddy,config/airflow,init,manager/public,notebooks}
ok "Verzeichnisse angelegt."

# ── Trino config.properties (mit OIDC) ───────────────────────────────────────

cat > "$TARGET_DIR/config/trino/config.properties" <<EOF
coordinator=true
node-scheduler.include-coordinator=true
http-server.http.port=8080
discovery.uri=http://localhost:8080
http-server.authentication.type=OAUTH2
http-server.authentication.oauth2.issuer=http://172.28.1.20:8080/realms/lakehouse
http-server.authentication.oauth2.auth-url=https://keycloak.${BASE_DOMAIN}/realms/lakehouse/protocol/openid-connect/auth
http-server.authentication.oauth2.token-url=http://172.28.1.20:8080/realms/lakehouse/protocol/openid-connect/token
http-server.authentication.oauth2.jwks-url=http://172.28.1.20:8080/realms/lakehouse/protocol/openid-connect/certs
http-server.authentication.oauth2.client-id=trino
http-server.authentication.oauth2.client-secret=\${ENV:OIDC_CLIENT_SECRET_TRINO}
http-server.authentication.oauth2.principal-field=preferred_username
http-server.authentication.oauth2.scopes=openid,profile
http-server.authentication.oauth2.refresh-tokens=true
http-server.process-forwarded=true
web-ui.authentication.type=OAUTH2
internal-communication.shared-secret=${SESSION_SECRET}
EOF

# Trino jvm.config
cat > "$TARGET_DIR/config/trino/jvm.config" <<'EOF'
-server
-Xmx2G
-XX:InitialRAMPercentage=80
-XX:MaxRAMPercentage=80
-XX:+UseG1GC
-XX:G1HeapRegionSize=32M
-XX:+ExplicitGCInvokesConcurrent
-XX:+ExitOnOutOfMemoryError
-XX:+HeapDumpOnOutOfMemoryError
-XX:-OmitStackTraceInFastThrow
-Djdk.attach.allowAttachSelf=true
EOF

# Trino node.properties
cat > "$TARGET_DIR/config/trino/node.properties" <<'EOF'
node.environment=production
node.id=trino-coordinator
node.data-dir=/data/trino
EOF

# Trino Iceberg catalog
cat > "$TARGET_DIR/config/trino/catalog/iceberg.properties" <<'EOF'
connector.name=iceberg
iceberg.catalog.type=nessie
iceberg.nessie-catalog.uri=http://172.28.1.12:19120/api/v2
iceberg.nessie-catalog.default-warehouse-dir=s3://metadata/
fs.native-s3.enabled=true
s3.endpoint=http://172.28.1.11:9000
s3.region=us-east-1
s3.path-style-access=true
s3.aws-access-key=${ENV:MINIO_ROOT_USER}
s3.aws-secret-key=${ENV:MINIO_ROOT_PASSWORD}
EOF

# Trino access control
cat > "$TARGET_DIR/config/trino/access-control.properties" <<'EOF'
access-control.name=file
security.config-file=/etc/trino/rules.json
security.refresh-period=30s
EOF

cat > "$TARGET_DIR/config/trino/rules.json" <<'EOF'
{
  "catalogs": [
    { "group": "lakehouse-admin", "catalog": ".*", "allow": "all" },
    { "group": "data-engineer", "catalog": "iceberg", "allow": "all" },
    { "group": "auditor", "catalog": "iceberg", "allow": "read-only" },
    { "catalog": "system", "allow": "read-only" }
  ]
}
EOF

# Prometheus config
cat > "$TARGET_DIR/config/prometheus/prometheus.yml" <<'EOF'
global:
  scrape_interval: 15s
  evaluation_interval: 15s

scrape_configs:
  - job_name: "manager"
    static_configs:
      - targets: ["172.28.1.19:8085"]

  - job_name: "minio"
    metrics_path: /minio/v2/metrics/cluster
    static_configs:
      - targets: ["172.28.1.11:9000"]

  - job_name: "trino"
    static_configs:
      - targets: ["172.28.1.15:8080"]
EOF

# Grafana datasource provisioning
cat > "$TARGET_DIR/config/grafana/provisioning/datasources/prometheus.yml" <<'EOF'
apiVersion: 1
datasources:
  - name: Prometheus
    type: prometheus
    access: proxy
    url: http://172.28.1.17:9090
    isDefault: true
    editable: false
EOF

# ── Caddyfile ────────────────────────────────────────────────────────────────

cat > "$TARGET_DIR/config/caddy/Caddyfile" <<CADDYEOF
{
    auto_https disable_redirects
}

app.${BASE_DOMAIN} {
    tls internal
    reverse_proxy 172.28.1.19:8085
}

keycloak.${BASE_DOMAIN} {
    tls internal
    reverse_proxy 172.28.1.20:8080
}

grafana.${BASE_DOMAIN} {
    tls internal
    reverse_proxy 172.28.1.18:3000
}

airflow.${BASE_DOMAIN} {
    tls internal
    reverse_proxy 172.28.1.23:8080
}

spark.${BASE_DOMAIN} {
    tls internal
    forward_auth 172.28.1.21:4180 {
        uri /oauth2/auth
        copy_headers X-Auth-Request-User X-Auth-Request-Email
    }
    reverse_proxy 172.28.1.13:8080
}

trino.${BASE_DOMAIN} {
    tls internal
    reverse_proxy 172.28.1.15:8080
}

prometheus.${BASE_DOMAIN} {
    tls internal
    forward_auth 172.28.1.21:4180 {
        uri /oauth2/auth
        copy_headers X-Auth-Request-User X-Auth-Request-Email
    }
    reverse_proxy 172.28.1.17:9090
}

nessie.${BASE_DOMAIN} {
    tls internal
    reverse_proxy 172.28.1.12:19120
}

polaris.${BASE_DOMAIN} {
    tls internal
    reverse_proxy 172.28.1.24:8181
}

minio.${BASE_DOMAIN} {
    tls internal
    forward_auth 172.28.1.21:4180 {
        uri /oauth2/auth
        copy_headers X-Auth-Request-User X-Auth-Request-Email
    }
    reverse_proxy 172.28.1.11:9001
}

auth.${BASE_DOMAIN} {
    tls internal
    reverse_proxy 172.28.1.21:4180
}
CADDYEOF

ok "Caddyfile geschrieben."

# ── Keycloak Realm ───────────────────────────────────────────────────────────

cat > "$TARGET_DIR/config/keycloak/lakehouse-realm.json" <<REALMEOF
{
  "realm": "lakehouse",
  "enabled": true,
  "sslRequired": "external",
  "registrationAllowed": false,
  "roles": {
    "realm": [
      { "name": "lakehouse-admin", "description": "Full administrative access" },
      { "name": "data-engineer", "description": "Read/write access to data" },
      { "name": "auditor", "description": "Read-only access" }
    ]
  },
  "defaultRoles": ["auditor"],
  "clients": [
    {
      "clientId": "grafana",
      "enabled": true,
      "protocol": "openid-connect",
      "publicClient": false,
      "secret": "${OIDC_CLIENT_SECRET_GRAFANA}",
      "redirectUris": ["https://grafana.${BASE_DOMAIN}/*"],
      "webOrigins": ["https://grafana.${BASE_DOMAIN}"],
      "standardFlowEnabled": true,
      "directAccessGrantsEnabled": false
    },
    {
      "clientId": "trino",
      "enabled": true,
      "protocol": "openid-connect",
      "publicClient": false,
      "secret": "${OIDC_CLIENT_SECRET_TRINO}",
      "redirectUris": ["https://trino.${BASE_DOMAIN}/*"],
      "webOrigins": ["https://trino.${BASE_DOMAIN}"],
      "standardFlowEnabled": true,
      "directAccessGrantsEnabled": false
    },
    {
      "clientId": "nessie",
      "enabled": true,
      "protocol": "openid-connect",
      "publicClient": false,
      "secret": "${OIDC_CLIENT_SECRET_NESSIE}",
      "redirectUris": ["https://nessie.${BASE_DOMAIN}/*"],
      "webOrigins": ["https://nessie.${BASE_DOMAIN}"],
      "standardFlowEnabled": true,
      "directAccessGrantsEnabled": true
    },
    {
      "clientId": "manager",
      "enabled": true,
      "protocol": "openid-connect",
      "publicClient": false,
      "secret": "${OIDC_CLIENT_SECRET_MANAGER}",
      "redirectUris": ["https://app.${BASE_DOMAIN}/*"],
      "webOrigins": ["https://app.${BASE_DOMAIN}"],
      "standardFlowEnabled": true,
      "directAccessGrantsEnabled": false
    },
    {
      "clientId": "airflow",
      "enabled": true,
      "protocol": "openid-connect",
      "publicClient": false,
      "secret": "${OIDC_CLIENT_SECRET_AIRFLOW}",
      "redirectUris": ["https://airflow.${BASE_DOMAIN}/*"],
      "webOrigins": ["https://airflow.${BASE_DOMAIN}"],
      "standardFlowEnabled": true,
      "directAccessGrantsEnabled": false
    },
    {
      "clientId": "oauth2-proxy",
      "enabled": true,
      "protocol": "openid-connect",
      "publicClient": false,
      "secret": "${OIDC_CLIENT_SECRET_OAUTH2PROXY}",
      "redirectUris": ["https://auth.${BASE_DOMAIN}/oauth2/callback"],
      "webOrigins": ["https://auth.${BASE_DOMAIN}"],
      "standardFlowEnabled": true,
      "directAccessGrantsEnabled": false
    }
  ],
  "clientScopes": [
    {
      "name": "roles",
      "protocol": "openid-connect",
      "attributes": { "include.in.token.scope": "true" },
      "protocolMappers": [
        {
          "name": "realm-roles",
          "protocol": "openid-connect",
          "protocolMapper": "oidc-usermodel-realm-role-mapper",
          "config": {
            "claim.name": "roles",
            "jsonType.label": "String",
            "multivalued": "true",
            "id.token.claim": "true",
            "access.token.claim": "true",
            "userinfo.token.claim": "true"
          }
        }
      ]
    }
  ],
  "defaultDefaultClientScopes": ["roles", "profile", "email", "openid"]
}
REALMEOF

ok "Keycloak Realm Config geschrieben."

# ── Airflow webserver_config.py ──────────────────────────────────────────────

cat > "$TARGET_DIR/config/airflow/webserver_config.py" <<AIRFLOWCFG
import os
from flask_appbuilder.security.manager import AUTH_OAUTH

AUTH_TYPE = AUTH_OAUTH

OAUTH_PROVIDERS = [
    {
        "name": "keycloak",
        "icon": "fa-key",
        "token_key": "access_token",
        "remote_app": {
            "client_id": "airflow",
            "client_secret": os.environ.get("OIDC_CLIENT_SECRET_AIRFLOW"),
            "api_base_url": "http://172.28.1.20:8080/realms/lakehouse/protocol/openid-connect",
            "client_kwargs": {"scope": "openid profile email roles"},
            "access_token_url": "http://172.28.1.20:8080/realms/lakehouse/protocol/openid-connect/token",
            "authorize_url": "https://keycloak.${BASE_DOMAIN}/realms/lakehouse/protocol/openid-connect/auth",
            "server_metadata_url": "http://172.28.1.20:8080/realms/lakehouse/.well-known/openid-configuration",
        },
    }
]

AUTH_ROLES_MAPPING = {
    "lakehouse-admin": ["Admin"],
    "data-engineer": ["User"],
    "auditor": ["Viewer"],
}

AUTH_ROLES_SYNC_AT_LOGIN = True
AUTH_USER_REGISTRATION = True
AUTH_USER_REGISTRATION_ROLE = "Viewer"
AIRFLOWCFG

ok "Airflow webserver_config.py geschrieben."

ok "Config-Files geschrieben."

# ── docker-compose.yml ───────────────────────────────────────────────────────

section "docker-compose.yml generieren"

cat > "$TARGET_DIR/docker-compose.yml" <<'COMPOSE'
networks:
  lakehouse-net:
    driver: bridge
    ipam:
      config:
        - subnet: 172.28.0.0/16

volumes:
  postgres-data:
  minio-data:
  prometheus-data:
  grafana-data:
  caddy-data:
  caddy-config:
  airflow-logs:

services:
  # ── PostgreSQL ──────────────────────────────────────────────────────────
  postgres:
    image: postgres:16-alpine
    container_name: lakehouse-postgres
    restart: unless-stopped
    networks:
      lakehouse-net:
        ipv4_address: 172.28.1.10
    environment:
      POSTGRES_USER: ${POSTGRES_USER}
      POSTGRES_PASSWORD: ${POSTGRES_PASSWORD}
      POSTGRES_DB: ${POSTGRES_DB}
    volumes:
      - postgres-data:/var/lib/postgresql/data
      - ./init:/docker-entrypoint-initdb.d:ro
    healthcheck:
      test: ["CMD-SHELL", "pg_isready -U ${POSTGRES_USER} -d ${POSTGRES_DB}"]
      interval: 10s
      timeout: 5s
      retries: 5

  # ── MinIO ───────────────────────────────────────────────────────────────
  minio:
    image: minio/minio:latest
    container_name: lakehouse-minio
    restart: unless-stopped
    networks:
      lakehouse-net:
        ipv4_address: 172.28.1.11
    environment:
      MINIO_ROOT_USER: ${MINIO_ROOT_USER}
      MINIO_ROOT_PASSWORD: ${MINIO_ROOT_PASSWORD}
    volumes:
      - minio-data:/data
    command: server /data --console-address ":9001"
    healthcheck:
      test: ["CMD", "mc", "ready", "local"]
      interval: 10s
      timeout: 5s
      retries: 5

  # ── MinIO Init (Buckets anlegen) ────────────────────────────────────────
  minio-init:
    image: minio/mc:latest
    container_name: lakehouse-minio-init
    networks:
      lakehouse-net: {}
    depends_on:
      minio:
        condition: service_healthy
    environment:
      MINIO_ROOT_USER: ${MINIO_ROOT_USER}
      MINIO_ROOT_PASSWORD: ${MINIO_ROOT_PASSWORD}
    entrypoint: >
      /bin/sh -c "
        mc alias set lakehouse http://172.28.1.11:9000 $${MINIO_ROOT_USER} $${MINIO_ROOT_PASSWORD} &&
        mc mb --ignore-existing lakehouse/bronze &&
        mc mb --ignore-existing lakehouse/silver &&
        mc mb --ignore-existing lakehouse/gold &&
        mc mb --ignore-existing lakehouse/checkpoints &&
        mc mb --ignore-existing lakehouse/metadata &&
        mc mb --ignore-existing lakehouse/backup &&
        echo 'Buckets erstellt.' &&
        exit 0
      "

  # ── Nessie (Iceberg Catalog) ────────────────────────────────────────────
  nessie:
    image: ghcr.io/projectnessie/nessie:latest
    container_name: lakehouse-nessie
    restart: unless-stopped
    networks:
      lakehouse-net:
        ipv4_address: 172.28.1.12
    depends_on:
      postgres:
        condition: service_healthy
      keycloak:
        condition: service_healthy
    environment:
      NESSIE_VERSION_STORE_TYPE: JDBC
      QUARKUS_DATASOURCE_JDBC_URL: jdbc:postgresql://172.28.1.10:5432/${POSTGRES_DB}
      QUARKUS_DATASOURCE_USERNAME: ${POSTGRES_USER}
      QUARKUS_DATASOURCE_PASSWORD: ${POSTGRES_PASSWORD}
      NESSIE_SERVER_AUTHENTICATION_ENABLED: "true"
      QUARKUS_OIDC_AUTH_SERVER_URL: http://172.28.1.20:8080/realms/lakehouse
      QUARKUS_OIDC_CLIENT_ID: nessie
      QUARKUS_OIDC_CREDENTIALS_SECRET: ${OIDC_CLIENT_SECRET_NESSIE}
      QUARKUS_OIDC_TOKEN_ISSUER: any
      QUARKUS_OIDC_DISCOVERY_ENABLED: "false"
      QUARKUS_OIDC_JWKS_PATH: http://172.28.1.20:8080/realms/lakehouse/protocol/openid-connect/certs
      QUARKUS_OIDC_INTROSPECTION_PATH: http://172.28.1.20:8080/realms/lakehouse/protocol/openid-connect/token/introspect
    healthcheck:
      test: ["CMD", "curl", "-f", "http://localhost:9000/q/health"]
      interval: 10s
      timeout: 5s
      retries: 5

  # ── Spark Master ────────────────────────────────────────────────────────
  spark-master:
    image: apache/spark:3.5.4-scala2.12-java17-python3-ubuntu
    container_name: lakehouse-spark-master
    restart: unless-stopped
    networks:
      lakehouse-net:
        ipv4_address: 172.28.1.13
    command: /opt/spark/sbin/start-master.sh
    environment:
      SPARK_MASTER_HOST: 172.28.1.13
      SPARK_NO_DAEMONIZE: "true"
    healthcheck:
      test: ["CMD", "curl", "-f", "http://localhost:8080/"]
      interval: 15s
      timeout: 5s
      retries: 5
      start_period: 15s

  # ── Spark Worker ────────────────────────────────────────────────────────
  spark-worker:
    image: apache/spark:3.5.4-scala2.12-java17-python3-ubuntu
    container_name: lakehouse-spark-worker
    restart: unless-stopped
    networks:
      lakehouse-net:
        ipv4_address: 172.28.1.14
    depends_on:
      - spark-master
    command: /opt/spark/sbin/start-worker.sh spark://172.28.1.13:7077
    environment:
      SPARK_WORKER_MEMORY: 2G
      SPARK_WORKER_CORES: 2
      SPARK_NO_DAEMONIZE: "true"

  # ── Trino ───────────────────────────────────────────────────────────────
  trino:
    image: trinodb/trino:latest
    container_name: lakehouse-trino
    restart: unless-stopped
    networks:
      lakehouse-net:
        ipv4_address: 172.28.1.15
    depends_on:
      nessie:
        condition: service_healthy
      minio:
        condition: service_healthy
      keycloak:
        condition: service_healthy
    environment:
      MINIO_ROOT_USER: ${MINIO_ROOT_USER}
      MINIO_ROOT_PASSWORD: ${MINIO_ROOT_PASSWORD}
      OIDC_CLIENT_SECRET_TRINO: ${OIDC_CLIENT_SECRET_TRINO}
    volumes:
      - ./config/trino:/etc/trino:ro
    healthcheck:
      test: ["CMD-SHELL", "curl -sf http://localhost:8080/v1/info | grep -q ACTIVE"]
      interval: 15s
      timeout: 10s
      retries: 10
      start_period: 30s

  # ── Prometheus ──────────────────────────────────────────────────────────
  prometheus:
    image: prom/prometheus:latest
    container_name: lakehouse-prometheus
    restart: unless-stopped
    networks:
      lakehouse-net:
        ipv4_address: 172.28.1.17
    volumes:
      - ./config/prometheus/prometheus.yml:/etc/prometheus/prometheus.yml:ro
      - prometheus-data:/prometheus
    healthcheck:
      test: ["CMD", "wget", "-qO-", "http://localhost:9090/-/healthy"]
      interval: 10s
      timeout: 5s
      retries: 5

  # ── Grafana ─────────────────────────────────────────────────────────────
  grafana:
    image: grafana/grafana:latest
    container_name: lakehouse-grafana
    restart: unless-stopped
    networks:
      lakehouse-net:
        ipv4_address: 172.28.1.18
    depends_on:
      - prometheus
      - keycloak
    environment:
      GF_SECURITY_ADMIN_PASSWORD: ${GRAFANA_ADMIN_PASSWORD}
      GF_SERVER_ROOT_URL: https://grafana.${BASE_DOMAIN}
      GF_AUTH_GENERIC_OAUTH_ENABLED: "true"
      GF_AUTH_GENERIC_OAUTH_NAME: Keycloak
      GF_AUTH_GENERIC_OAUTH_ALLOW_SIGN_UP: "true"
      GF_AUTH_GENERIC_OAUTH_CLIENT_ID: grafana
      GF_AUTH_GENERIC_OAUTH_CLIENT_SECRET: ${OIDC_CLIENT_SECRET_GRAFANA}
      GF_AUTH_GENERIC_OAUTH_AUTH_URL: https://keycloak.${BASE_DOMAIN}/realms/lakehouse/protocol/openid-connect/auth
      GF_AUTH_GENERIC_OAUTH_TOKEN_URL: http://172.28.1.20:8080/realms/lakehouse/protocol/openid-connect/token
      GF_AUTH_GENERIC_OAUTH_API_URL: http://172.28.1.20:8080/realms/lakehouse/protocol/openid-connect/userinfo
      GF_AUTH_GENERIC_OAUTH_SCOPES: openid profile email roles
      GF_AUTH_GENERIC_OAUTH_ROLE_ATTRIBUTE_PATH: "contains(roles[*], 'lakehouse-admin') && 'Admin' || contains(roles[*], 'data-engineer') && 'Editor' || 'Viewer'"
    volumes:
      - grafana-data:/var/lib/grafana
      - ./config/grafana/provisioning:/etc/grafana/provisioning:ro

  # ── Manager App ─────────────────────────────────────────────────────────
  manager:
    build: ./manager
    container_name: lakehouse-manager
    restart: unless-stopped
    networks:
      lakehouse-net:
        ipv4_address: 172.28.1.19
    depends_on:
      postgres:
        condition: service_healthy
      keycloak:
        condition: service_healthy
    environment:
      POSTGRES_USER: ${POSTGRES_USER}
      POSTGRES_PASSWORD: ${POSTGRES_PASSWORD}
      POSTGRES_DB: ${POSTGRES_DB}
      POSTGRES_HOST: 172.28.1.10
      MINIO_ROOT_USER: ${MINIO_ROOT_USER}
      MINIO_ROOT_PASSWORD: ${MINIO_ROOT_PASSWORD}
      MINIO_ENDPOINT: 172.28.1.11
      SESSION_SECRET: ${SESSION_SECRET}
      MANAGER_PORT: 8085
      OIDC_ISSUER: http://172.28.1.20:8080/realms/lakehouse
      OIDC_AUTH_URL: https://keycloak.${BASE_DOMAIN}/realms/lakehouse/protocol/openid-connect/auth
      OIDC_TOKEN_URL: http://172.28.1.20:8080/realms/lakehouse/protocol/openid-connect/token
      OIDC_USERINFO_URL: http://172.28.1.20:8080/realms/lakehouse/protocol/openid-connect/userinfo
      OIDC_CLIENT_ID: manager
      OIDC_CLIENT_SECRET: ${OIDC_CLIENT_SECRET_MANAGER}
      OIDC_CALLBACK_URL: https://app.${BASE_DOMAIN}/auth/oidc/callback
      BASE_DOMAIN: ${BASE_DOMAIN}
    healthcheck:
      test: ["CMD", "node", "-e", "require('http').get('http://127.0.0.1:8085/api/ping',r=>{process.exit(r.statusCode===200?0:1)}).on('error',()=>process.exit(1))"]
      interval: 30s
      timeout: 5s
      retries: 5
      start_period: 15s

  # ── Keycloak (Identity Provider) ────────────────────────────────────────
  keycloak:
    image: keycloak/keycloak:latest
    container_name: lakehouse-keycloak
    restart: unless-stopped
    networks:
      lakehouse-net:
        ipv4_address: 172.28.1.20
    environment:
      KC_DB: postgres
      KC_DB_URL: jdbc:postgresql://172.28.1.10:5432/keycloak
      KC_DB_USERNAME: ${POSTGRES_USER}
      KC_DB_PASSWORD: ${POSTGRES_PASSWORD}
      KC_HOSTNAME: keycloak.${BASE_DOMAIN}
      KC_HOSTNAME_STRICT: "false"
      KC_PROXY_HEADERS: xforwarded
      KC_HTTP_ENABLED: "true"
      KEYCLOAK_ADMIN: ${KEYCLOAK_ADMIN}
      KEYCLOAK_ADMIN_PASSWORD: ${KEYCLOAK_ADMIN_PASSWORD}
    volumes:
      - ./config/keycloak/lakehouse-realm.json:/opt/keycloak/data/import/lakehouse-realm.json:ro
    command: start-dev --import-realm
    depends_on:
      postgres:
        condition: service_healthy
    healthcheck:
      test: ["CMD-SHELL", "cat < /dev/null > /dev/tcp/localhost/8080 2>/dev/null"]
      interval: 10s
      timeout: 5s
      retries: 20
      start_period: 60s

  # ── oauth2-proxy ────────────────────────────────────────────────────────
  oauth2-proxy:
    image: quay.io/oauth2-proxy/oauth2-proxy:latest
    container_name: lakehouse-oauth2-proxy
    restart: unless-stopped
    networks:
      lakehouse-net:
        ipv4_address: 172.28.1.21
    environment:
      OAUTH2_PROXY_PROVIDER: keycloak-oidc
      OAUTH2_PROXY_CLIENT_ID: oauth2-proxy
      OAUTH2_PROXY_CLIENT_SECRET: ${OIDC_CLIENT_SECRET_OAUTH2PROXY}
      OAUTH2_PROXY_OIDC_ISSUER_URL: http://172.28.1.20:8080/realms/lakehouse
      OAUTH2_PROXY_INSECURE_OIDC_SKIP_ISSUER_VERIFICATION: "true"
      OAUTH2_PROXY_REDIRECT_URL: https://auth.${BASE_DOMAIN}/oauth2/callback
      OAUTH2_PROXY_COOKIE_SECRET: ${OAUTH2_PROXY_COOKIE_SECRET}
      OAUTH2_PROXY_COOKIE_DOMAINS: .${BASE_DOMAIN}
      OAUTH2_PROXY_WHITELIST_DOMAINS: .${BASE_DOMAIN}
      OAUTH2_PROXY_EMAIL_DOMAINS: "*"
      OAUTH2_PROXY_REVERSE_PROXY: "true"
      OAUTH2_PROXY_HTTP_ADDRESS: 0.0.0.0:4180
      OAUTH2_PROXY_SET_XAUTHREQUEST: "true"
      OAUTH2_PROXY_SKIP_PROVIDER_BUTTON: "true"
      OAUTH2_PROXY_OIDC_EMAIL_CLAIM: preferred_username
      OAUTH2_PROXY_SCOPE: openid profile email
    depends_on:
      keycloak:
        condition: service_healthy

  # ── Caddy (Reverse Proxy) ──────────────────────────────────────────────
  caddy:
    image: caddy:2-alpine
    container_name: lakehouse-caddy
    restart: unless-stopped
    networks:
      lakehouse-net:
        ipv4_address: 172.28.1.22
    ports:
      - "443:443"
    volumes:
      - ./config/caddy/Caddyfile:/etc/caddy/Caddyfile:ro
      - caddy-data:/data
      - caddy-config:/config

  # ── Airflow Init ────────────────────────────────────────────────────────
  airflow-init:
    image: apache/airflow:2.11.2-python3.12
    container_name: lakehouse-airflow-init
    networks:
      lakehouse-net: {}
    environment:
      AIRFLOW__DATABASE__SQL_ALCHEMY_CONN: postgresql+psycopg2://${POSTGRES_USER}:${POSTGRES_PASSWORD}@172.28.1.10:5432/airflow
      AIRFLOW__CORE__FERNET_KEY: ${AIRFLOW_FERNET_KEY}
      _AIRFLOW_DB_MIGRATE: "true"
      _AIRFLOW_WWW_USER_CREATE: "false"
    entrypoint: /bin/bash -c "airflow db migrate"
    depends_on:
      postgres:
        condition: service_healthy

  # ── Airflow Webserver ───────────────────────────────────────────────────
  airflow:
    image: apache/airflow:2.11.2-python3.12
    container_name: lakehouse-airflow
    restart: unless-stopped
    networks:
      lakehouse-net:
        ipv4_address: 172.28.1.23
    environment:
      AIRFLOW__DATABASE__SQL_ALCHEMY_CONN: postgresql+psycopg2://${POSTGRES_USER}:${POSTGRES_PASSWORD}@172.28.1.10:5432/airflow
      AIRFLOW__CORE__FERNET_KEY: ${AIRFLOW_FERNET_KEY}
      AIRFLOW__WEBSERVER__SECRET_KEY: ${AIRFLOW_SECRET_KEY}
      AIRFLOW__WEBSERVER__BASE_URL: https://airflow.${BASE_DOMAIN}
      AIRFLOW__WEBSERVER__ENABLE_PROXY_FIX: "true"
      AIRFLOW__API__AUTH_BACKENDS: airflow.providers.fab.auth_manager.api.auth_backend.session
      OIDC_CLIENT_SECRET_AIRFLOW: ${OIDC_CLIENT_SECRET_AIRFLOW}
    volumes:
      - ./config/airflow/webserver_config.py:/opt/airflow/webserver_config.py:ro
      - airflow-logs:/opt/airflow/logs
    command: webserver
    depends_on:
      airflow-init:
        condition: service_completed_successfully
    healthcheck:
      test: ["CMD", "curl", "-f", "http://localhost:8080/health"]
      interval: 15s
      timeout: 5s
      retries: 10
      start_period: 30s

  # ── Apache Polaris (REST Catalog) ───────────────────────────────────────
  polaris:
    image: apache/polaris:latest
    container_name: lakehouse-polaris
    restart: unless-stopped
    networks:
      lakehouse-net:
        ipv4_address: 172.28.1.24
    healthcheck:
      test: ["CMD", "curl", "-f", "http://localhost:8182/q/health"]
      interval: 10s
      timeout: 5s
      retries: 5
COMPOSE

ok "docker-compose.yml geschrieben."

# ── PostgreSQL Init Scripts ──────────────────────────────────────────────────

section "SQL Schema generieren"

cat > "$TARGET_DIR/init/00_init_databases.sh" <<'INITSH'
#!/bin/bash
set -e

# Zusaetzliche Datenbanken fuer Keycloak und Airflow
# (wird VOR 01_schema.sql ausgefuehrt, da alphabetische Reihenfolge)

psql -v ON_ERROR_STOP=1 --username "$POSTGRES_USER" --dbname "$POSTGRES_DB" <<-EOSQL
  SELECT 'CREATE DATABASE keycloak' WHERE NOT EXISTS (SELECT FROM pg_database WHERE datname = 'keycloak')\gexec
  SELECT 'CREATE DATABASE airflow' WHERE NOT EXISTS (SELECT FROM pg_database WHERE datname = 'airflow')\gexec
EOSQL
INITSH
chmod +x "$TARGET_DIR/init/00_init_databases.sh"

cat > "$TARGET_DIR/init/01_schema.sql" <<'SQL'
-- ── OSS Lakehouse Stack — Database Schema ──

-- Session-Store Tabelle (fuer connect-pg-simple)
CREATE TABLE IF NOT EXISTS "session" (
  "sid"    VARCHAR NOT NULL PRIMARY KEY,
  "sess"   JSON    NOT NULL,
  "expire" TIMESTAMP(6) NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_session_expire ON "session" ("expire");

-- Nutzer (Browser-Login + OIDC)
CREATE TABLE IF NOT EXISTS users (
  id            UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  username      TEXT UNIQUE NOT NULL,
  password_hash TEXT,
  oidc_subject  TEXT,
  role          TEXT NOT NULL CHECK (role IN ('admin', 'viewer', 'data-engineer', 'auditor')),
  created_at    TIMESTAMPTZ DEFAULT NOW(),
  last_login    TIMESTAMPTZ
);

CREATE INDEX IF NOT EXISTS idx_users_oidc_subject ON users (oidc_subject);

-- API Keys (Applikationen)
CREATE TABLE IF NOT EXISTS api_keys (
  id          UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  name        TEXT NOT NULL,
  description TEXT,
  key_hash    TEXT UNIQUE NOT NULL,
  key_prefix  TEXT NOT NULL,
  permissions JSONB NOT NULL DEFAULT '{}',
  created_by  UUID REFERENCES users(id) ON DELETE SET NULL,
  is_active   BOOLEAN DEFAULT true,
  created_at  TIMESTAMPTZ DEFAULT NOW(),
  last_used   TIMESTAMPTZ,
  expires_at  TIMESTAMPTZ
);

CREATE INDEX IF NOT EXISTS idx_api_keys_hash   ON api_keys (key_hash);
CREATE INDEX IF NOT EXISTS idx_api_keys_active ON api_keys (is_active);

-- Access Log
CREATE TABLE IF NOT EXISTS access_logs (
  id          BIGSERIAL PRIMARY KEY,
  key_id      UUID REFERENCES api_keys(id) ON DELETE SET NULL,
  user_id     UUID REFERENCES users(id) ON DELETE SET NULL,
  action      TEXT NOT NULL,
  resource    TEXT,
  ip_address  TEXT,
  status_code INT,
  ts          TIMESTAMPTZ DEFAULT NOW()
);

CREATE INDEX IF NOT EXISTS idx_access_logs_ts ON access_logs (ts);
SQL

ok "SQL Schema geschrieben."

# ── Node.js Backend (server.js) ──────────────────────────────────────────────

section "Manager Backend generieren"

cat > "$TARGET_DIR/manager/package.json" <<'PACKAGE'
{
  "name": "lakehouse-manager",
  "version": "1.0.0",
  "private": true,
  "description": "OSS Lakehouse Stack — Management App",
  "main": "server.js",
  "scripts": {
    "start": "node server.js"
  },
  "dependencies": {
    "express": "^4.21.0",
    "express-session": "^1.18.0",
    "connect-pg-simple": "^10.0.0",
    "bcrypt": "^5.1.1",
    "pg": "^8.13.0",
    "minio": "^8.0.2",
    "uuid": "^9.0.1",
    "passport": "^0.7.0",
    "openid-client": "^5.7.0"
  }
}
PACKAGE

cat > "$TARGET_DIR/manager/server.js" <<'SERVER'
"use strict";

const express = require("express");
const session = require("express-session");
const PgSession = require("connect-pg-simple")(session);
const bcrypt = require("bcrypt");
const { Pool } = require("pg");
const { Client: MinioClient } = require("minio");
const { v4: uuidv4 } = require("uuid");
const crypto = require("crypto");
const path = require("path");
const passport = require("passport");
const { Issuer, Strategy } = require("openid-client");

const app = express();
const PORT = parseInt(process.env.MANAGER_PORT || "8085", 10);
const BASE_DOMAIN = process.env.BASE_DOMAIN || "lakehouse.local";

// ── Database ─────────────────────────────────────────────────────────────────

const pool = new Pool({
  host: process.env.POSTGRES_HOST || "172.28.1.10",
  port: 5432,
  user: process.env.POSTGRES_USER,
  password: process.env.POSTGRES_PASSWORD,
  database: process.env.POSTGRES_DB,
});

// ── MinIO ────────────────────────────────────────────────────────────────────

const minio = new MinioClient({
  endPoint: process.env.MINIO_ENDPOINT || "172.28.1.11",
  port: 9000,
  useSSL: false,
  accessKey: process.env.MINIO_ROOT_USER,
  secretKey: process.env.MINIO_ROOT_PASSWORD,
});

// ── Middleware ────────────────────────────────────────────────────────────────

app.set("trust proxy", 1);
app.use(express.json());
app.use(express.static(path.join(__dirname, "public")));

const sessionMiddleware = session({
  store: new PgSession({ pool, tableName: "session" }),
  secret: process.env.SESSION_SECRET || (() => { throw new Error("SESSION_SECRET env var required"); })(),
  resave: false,
  saveUninitialized: false,
  cookie: {
    maxAge: 24 * 60 * 60 * 1000,
    httpOnly: true,
    sameSite: "lax",
    secure: true,
  },
});

app.use(sessionMiddleware);
app.use(passport.initialize());
app.use(passport.session());

passport.serializeUser((user, done) => done(null, user));
passport.deserializeUser((user, done) => done(null, user));

function requireAuth(req, res, next) {
  if (req.session && req.session.user) return next();
  if (req.isAuthenticated && req.isAuthenticated()) return next();
  res.status(401).json({ error: "Nicht authentifiziert" });
}

function requireAdmin(req, res, next) {
  const user = req.session?.user || req.user;
  if (user && user.role === "admin") return next();
  res.status(403).json({ error: "Admin-Berechtigung erforderlich" });
}

async function logAccess(req, action, resource, statusCode, keyId, userId) {
  try {
    const uid = userId || req.session?.user?.id || req.user?.id || null;
    await pool.query(
      `INSERT INTO access_logs (key_id, user_id, action, resource, ip_address, status_code)
       VALUES ($1, $2, $3, $4, $5, $6)`,
      [keyId || null, uid, action, resource, req.ip, statusCode]
    );
  } catch (_) { /* best effort */ }
}

// ── OIDC Setup ───────────────────────────────────────────────────────────────

async function setupOIDC() {
  try {
    const issuerUrl = process.env.OIDC_ISSUER;
    if (!issuerUrl) { console.log("OIDC not configured, skipping."); return; }

    const keycloakIssuer = await Issuer.discover(issuerUrl);
    const client = new keycloakIssuer.Client({
      client_id: process.env.OIDC_CLIENT_ID || "manager",
      client_secret: process.env.OIDC_CLIENT_SECRET,
      redirect_uris: [process.env.OIDC_CALLBACK_URL],
      response_types: ["code"],
    });

    passport.use("oidc", new Strategy(
      { client, params: { scope: "openid profile email roles" } },
      async (tokenSet, userinfo, done) => {
        try {
          const claims = tokenSet.claims();
          const roles = claims.roles || userinfo.roles || [];
          let role = "auditor";
          if (roles.includes("lakehouse-admin")) role = "admin";
          else if (roles.includes("data-engineer")) role = "data-engineer";
          else if (roles.includes("auditor")) role = "auditor";

          const sub = claims.sub;
          const username = claims.preferred_username || userinfo.preferred_username || claims.sub;

          // Upsert user
          let { rows } = await pool.query("SELECT * FROM users WHERE oidc_subject = $1", [sub]);
          if (rows.length === 0) {
            const id = uuidv4();
            await pool.query(
              "INSERT INTO users (id, username, oidc_subject, role) VALUES ($1, $2, $3, $4) ON CONFLICT (username) DO UPDATE SET oidc_subject = $3, role = $4",
              [id, username, sub, role]
            );
            rows = [{ id, username, role }];
          } else {
            await pool.query("UPDATE users SET role = $1, last_login = NOW() WHERE oidc_subject = $2", [role, sub]);
            rows[0].role = role;
          }

          done(null, { id: rows[0].id, username, role });
        } catch (err) {
          done(err);
        }
      }
    ));
    console.log("OIDC strategy configured successfully.");
  } catch (err) {
    console.error("OIDC setup failed (Keycloak may not be ready yet):", err.message);
    // Retry after 10 seconds
    setTimeout(setupOIDC, 10000);
  }
}

// ── Service Health Definitions ───────────────────────────────────────────────

const SERVICES = [
  { name: "PostgreSQL",    url: null, check: async () => { await pool.query("SELECT 1"); return true; } },
  { name: "MinIO",         url: "http://172.28.1.11:9000/minio/health/live" },
  { name: "Nessie",        url: "http://172.28.1.12:9000/q/health" },
  { name: "Spark Master",  url: "http://172.28.1.13:8080/" },
  { name: "Trino",         url: "http://172.28.1.15:8080/v1/info" },
  { name: "Prometheus",    url: "http://172.28.1.17:9090/-/healthy" },
  { name: "Grafana",       url: "http://172.28.1.18:3000/api/health" },
  { name: "Keycloak",      url: "http://172.28.1.20:8080/realms/master" },
  { name: "Airflow",       url: "http://172.28.1.23:8080/health" },
  { name: "Polaris",       url: "http://172.28.1.24:8182/q/health" },
];

async function checkService(svc) {
  try {
    if (svc.check) {
      await svc.check();
      return { name: svc.name, status: "healthy" };
    }
    const controller = new AbortController();
    const timeout = setTimeout(() => controller.abort(), 3000);
    const resp = await fetch(svc.url, { signal: controller.signal });
    clearTimeout(timeout);
    return { name: svc.name, status: resp.ok ? "healthy" : "unhealthy" };
  } catch {
    return { name: svc.name, status: "unhealthy" };
  }
}

// ── Routes: Health ───────────────────────────────────────────────────────────

app.get("/api/ping", (_req, res) => {
  res.json({ status: "ok", ts: new Date().toISOString() });
});

app.get("/api/health", requireAuth, async (req, res) => {
  const results = await Promise.all(SERVICES.map(checkService));
  await logAccess(req, "health", "/api/health", 200);
  res.json(results);
});

// ── Routes: Auth (Password) ─────────────────────────────────────────────────

app.post("/auth/login", async (req, res) => {
  const { username, password } = req.body;
  if (!username || !password) return res.status(400).json({ error: "Username und Passwort erforderlich" });

  try {
    const { rows } = await pool.query("SELECT * FROM users WHERE username = $1 AND password_hash IS NOT NULL", [username]);
    if (rows.length === 0) return res.status(401).json({ error: "Ungueltige Anmeldedaten" });

    const user = rows[0];
    const match = await bcrypt.compare(password, user.password_hash);
    if (!match) return res.status(401).json({ error: "Ungueltige Anmeldedaten" });

    await pool.query("UPDATE users SET last_login = NOW() WHERE id = $1", [user.id]);

    req.session.user = { id: user.id, username: user.username, role: user.role };
    await logAccess(req, "login", "/auth/login", 200, null, user.id);
    res.json({ username: user.username, role: user.role });
  } catch (err) {
    res.status(500).json({ error: "Interner Fehler" });
  }
});

app.post("/auth/logout", (req, res) => {
  req.session.destroy(() => res.json({ status: "ok" }));
});

app.get("/auth/me", requireAuth, (req, res) => {
  const user = req.session?.user || req.user;
  res.json({ ...user, baseDomain: BASE_DOMAIN });
});

// ── Routes: Auth (OIDC) ─────────────────────────────────────────────────────

app.get("/auth/oidc", (req, res, next) => {
  if (!passport._strategy("oidc")) {
    return res.status(503).json({ error: "OIDC nicht verfuegbar — Keycloak evtl. noch nicht bereit" });
  }
  passport.authenticate("oidc")(req, res, next);
});

app.get("/auth/oidc/callback",
  (req, res, next) => {
    passport.authenticate("oidc", { failureRedirect: "/#/login" })(req, res, next);
  },
  (req, res) => {
    // Sync passport user into session.user for compatibility
    req.session.user = req.user;
    res.redirect("/");
  }
);

app.get("/auth/oidc/logout", (req, res) => {
  const keycloakLogout = `https://keycloak.${BASE_DOMAIN}/realms/lakehouse/protocol/openid-connect/logout?post_logout_redirect_uri=https://app.${BASE_DOMAIN}&client_id=manager`;
  req.session.destroy(() => res.redirect(keycloakLogout));
});

// ── Routes: Setup (einmaliger Admin) ─────────────────────────────────────────

app.get("/api/setup/status", async (_req, res) => {
  const { rows } = await pool.query("SELECT COUNT(*) AS cnt FROM users");
  if (parseInt(rows[0].cnt, 10) > 0) {
    res.json({ initialized: true });
  } else {
    res.status(404).json({ initialized: false });
  }
});

app.post("/api/setup/init", async (req, res) => {
  const { rows } = await pool.query("SELECT COUNT(*) AS cnt FROM users");
  if (parseInt(rows[0].cnt, 10) > 0) {
    return res.status(409).json({ error: "Setup bereits abgeschlossen" });
  }

  const { username, password } = req.body;
  if (!username || !password) return res.status(400).json({ error: "Username und Passwort erforderlich" });
  if (password.length < 8) return res.status(400).json({ error: "Passwort muss mindestens 8 Zeichen lang sein" });

  const hash = await bcrypt.hash(password, 12);
  await pool.query(
    "INSERT INTO users (id, username, password_hash, role) VALUES ($1, $2, $3, 'admin')",
    [uuidv4(), username, hash]
  );

  res.json({ status: "ok", message: "Admin-User angelegt" });
});

// ── Routes: API Keys ─────────────────────────────────────────────────────────

app.get("/api/keys", requireAuth, async (req, res) => {
  const { rows } = await pool.query(
    `SELECT id, name, description, key_prefix, permissions, is_active,
            created_at, last_used, expires_at
     FROM api_keys ORDER BY created_at DESC`
  );
  await logAccess(req, "list_keys", "/api/keys", 200);
  res.json(rows);
});

app.post("/api/keys", requireAuth, requireAdmin, async (req, res) => {
  const { name, description, permissions, expires_at } = req.body;
  if (!name) return res.status(400).json({ error: "Name erforderlich" });

  const rawKey = `lh_${crypto.randomBytes(32).toString("hex")}`;
  const keyHash = crypto.createHash("sha256").update(rawKey).digest("hex");
  const keyPrefix = rawKey.substring(0, 12);
  const id = uuidv4();
  const uid = req.session?.user?.id || req.user?.id;

  await pool.query(
    `INSERT INTO api_keys (id, name, description, key_hash, key_prefix, permissions, created_by, expires_at)
     VALUES ($1, $2, $3, $4, $5, $6, $7, $8)`,
    [id, name, description || null, keyHash, keyPrefix, JSON.stringify(permissions || {}), uid, expires_at || null]
  );

  await logAccess(req, "create_key", `/api/keys/${id}`, 201);
  res.status(201).json({ id, name, key_prefix: keyPrefix, key: rawKey });
});

app.put("/api/keys/:id/permissions", requireAuth, requireAdmin, async (req, res) => {
  const { permissions } = req.body;
  if (!permissions) return res.status(400).json({ error: "Permissions erforderlich" });

  const { rowCount } = await pool.query(
    "UPDATE api_keys SET permissions = $1 WHERE id = $2",
    [JSON.stringify(permissions), req.params.id]
  );

  if (rowCount === 0) return res.status(404).json({ error: "Key nicht gefunden" });
  await logAccess(req, "update_permissions", `/api/keys/${req.params.id}`, 200);
  res.json({ status: "ok" });
});

app.delete("/api/keys/:id", requireAuth, requireAdmin, async (req, res) => {
  const { rowCount } = await pool.query(
    "UPDATE api_keys SET is_active = false WHERE id = $1",
    [req.params.id]
  );

  if (rowCount === 0) return res.status(404).json({ error: "Key nicht gefunden" });
  await logAccess(req, "revoke_key", `/api/keys/${req.params.id}`, 200);
  res.json({ status: "ok" });
});

// ── Routes: Key Validation (kein Session-Auth) ──────────────────────────────

app.post("/api/keys/validate", async (req, res) => {
  const { key } = req.body;
  if (!key) return res.status(400).json({ valid: false });

  const keyHash = crypto.createHash("sha256").update(key).digest("hex");
  const { rows } = await pool.query(
    `SELECT id, permissions, expires_at, is_active FROM api_keys WHERE key_hash = $1`,
    [keyHash]
  );

  if (rows.length === 0) return res.json({ valid: false });

  const k = rows[0];
  if (!k.is_active) return res.json({ valid: false, reason: "revoked" });
  if (k.expires_at && new Date(k.expires_at) < new Date()) return res.json({ valid: false, reason: "expired" });

  await pool.query("UPDATE api_keys SET last_used = NOW() WHERE id = $1", [k.id]);
  res.json({ valid: true, permissions: k.permissions });
});

// ── Routes: Buckets ──────────────────────────────────────────────────────────

app.get("/api/buckets", requireAuth, async (req, res) => {
  try {
    const bucketList = await minio.listBuckets();
    const results = await Promise.all(
      bucketList.map(async (b) => {
        let size = 0;
        let objects = 0;
        try {
          const stream = minio.listObjectsV2(b.name, "", true);
          for await (const obj of stream) {
            size += obj.size;
            objects++;
          }
        } catch { /* bucket might be empty */ }
        return { name: b.name, creationDate: b.creationDate, size, objects };
      })
    );
    await logAccess(req, "list_buckets", "/api/buckets", 200);
    res.json(results);
  } catch (err) {
    res.status(500).json({ error: "MinIO nicht erreichbar" });
  }
});

// ── Routes: Logs ─────────────────────────────────────────────────────────────

app.get("/api/logs", requireAuth, async (req, res) => {
  const limit = Math.min(parseInt(req.query.limit || "100", 10), 1000);
  const { rows } = await pool.query(
    `SELECT l.id, l.action, l.resource, l.ip_address, l.status_code, l.ts,
            k.name AS key_name, u.username
     FROM access_logs l
     LEFT JOIN api_keys k ON l.key_id = k.id
     LEFT JOIN users u ON l.user_id = u.id
     ORDER BY l.ts DESC LIMIT $1`,
    [limit]
  );
  res.json(rows);
});

// ── Keycloak Admin Token ─────────────────────────────────────────────────────

let kcAdminToken = null;
let kcAdminTokenExpires = 0;

async function getKcAdminToken() {
  if (kcAdminToken && Date.now() < kcAdminTokenExpires - 10000) return kcAdminToken;
  const params = new URLSearchParams({
    grant_type: "client_credentials",
    client_id: process.env.OIDC_CLIENT_ID || "manager",
    client_secret: process.env.OIDC_CLIENT_SECRET,
  });
  const resp = await fetch(
    `${process.env.OIDC_ISSUER || "http://172.28.1.20:8080/realms/lakehouse"}/protocol/openid-connect/token`,
    { method: "POST", headers: { "Content-Type": "application/x-www-form-urlencoded" }, body: params.toString() }
  );
  if (!resp.ok) throw new Error("Keycloak token request failed");
  const data = await resp.json();
  kcAdminToken = data.access_token;
  kcAdminTokenExpires = Date.now() + data.expires_in * 1000;
  return kcAdminToken;
}

async function kcAdmin(path, opts = {}) {
  const token = await getKcAdminToken();
  const resp = await fetch(`http://172.28.1.20:8080/admin/realms/lakehouse${path}`, {
    ...opts,
    headers: { Authorization: `Bearer ${token}`, "Content-Type": "application/json", ...opts.headers },
    body: opts.body ? JSON.stringify(opts.body) : undefined,
  });
  if (resp.status === 204) return null;
  if (!resp.ok) { const e = await resp.text(); throw new Error(e); }
  return resp.json();
}

// ── Routes: Keycloak User Management ─────────────────────────────────────────

app.get("/api/admin/users", requireAuth, requireAdmin, async (req, res) => {
  try {
    const users = await kcAdmin("/users?max=100");
    const roles = await Promise.all(users.map(async (u) => {
      const r = await kcAdmin(`/users/${u.id}/role-mappings/realm`);
      return { ...u, realmRoles: r.map(role => role.name) };
    }));
    await logAccess(req, "list_kc_users", "/api/admin/users", 200);
    res.json(roles);
  } catch (err) { res.status(500).json({ error: err.message }); }
});

app.post("/api/admin/users", requireAuth, requireAdmin, async (req, res) => {
  const { username, email, password, role } = req.body;
  if (!username || !password) return res.status(400).json({ error: "Username und Passwort erforderlich" });
  try {
    await kcAdmin("/users", {
      method: "POST",
      body: { username, email: email || undefined, enabled: true, credentials: [{ type: "password", value: password, temporary: false }] },
    });
    // Fetch created user to get ID
    const users = await kcAdmin(`/users?username=${encodeURIComponent(username)}&exact=true`);
    if (users.length === 0) return res.status(500).json({ error: "User erstellt aber nicht gefunden" });
    const userId = users[0].id;
    // Assign role if specified
    if (role) {
      const allRoles = await kcAdmin("/roles");
      const targetRole = allRoles.find(r => r.name === role);
      if (targetRole) {
        await kcAdmin(`/users/${userId}/role-mappings/realm`, { method: "POST", body: [targetRole] });
      }
    }
    await logAccess(req, "create_kc_user", `/api/admin/users/${userId}`, 201);
    res.status(201).json({ id: userId, username });
  } catch (err) { res.status(500).json({ error: err.message }); }
});

app.put("/api/admin/users/:id/roles", requireAuth, requireAdmin, async (req, res) => {
  const { roles } = req.body;
  if (!roles || !Array.isArray(roles)) return res.status(400).json({ error: "roles Array erforderlich" });
  try {
    // Remove all current realm roles
    const current = await kcAdmin(`/users/${req.params.id}/role-mappings/realm`);
    if (current.length > 0) {
      await kcAdmin(`/users/${req.params.id}/role-mappings/realm`, { method: "DELETE", body: current });
    }
    // Assign new roles
    const allRoles = await kcAdmin("/roles");
    const toAssign = allRoles.filter(r => roles.includes(r.name));
    if (toAssign.length > 0) {
      await kcAdmin(`/users/${req.params.id}/role-mappings/realm`, { method: "POST", body: toAssign });
    }
    await logAccess(req, "update_kc_roles", `/api/admin/users/${req.params.id}`, 200);
    res.json({ status: "ok" });
  } catch (err) { res.status(500).json({ error: err.message }); }
});

app.put("/api/admin/users/:id/enabled", requireAuth, requireAdmin, async (req, res) => {
  const { enabled } = req.body;
  try {
    await kcAdmin(`/users/${req.params.id}`, { method: "PUT", body: { enabled: !!enabled } });
    await logAccess(req, enabled ? "enable_kc_user" : "disable_kc_user", `/api/admin/users/${req.params.id}`, 200);
    res.json({ status: "ok" });
  } catch (err) { res.status(500).json({ error: err.message }); }
});

app.delete("/api/admin/users/:id", requireAuth, requireAdmin, async (req, res) => {
  try {
    await kcAdmin(`/users/${req.params.id}`, { method: "DELETE" });
    await logAccess(req, "delete_kc_user", `/api/admin/users/${req.params.id}`, 200);
    res.json({ status: "ok" });
  } catch (err) { res.status(500).json({ error: err.message }); }
});

app.get("/api/admin/roles", requireAuth, async (req, res) => {
  try {
    const roles = await kcAdmin("/roles");
    res.json(roles.filter(r => r.name.startsWith("lakehouse-") || r.name === "auditor" || r.name === "data-engineer"));
  } catch (err) { res.status(500).json({ error: err.message }); }
});

// ── Routes: MinIO Bucket CRUD + Objects ──────────────────────────────────────

app.post("/api/buckets", requireAuth, requireAdmin, async (req, res) => {
  const { name } = req.body;
  if (!name || !/^[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]$/.test(name)) {
    return res.status(400).json({ error: "Ungueltiger Bucket-Name (3-63 Zeichen, Kleinbuchstaben, Zahlen, Punkte, Bindestriche)" });
  }
  try {
    await minio.makeBucket(name);
    await logAccess(req, "create_bucket", `/api/buckets/${name}`, 201);
    res.status(201).json({ status: "ok", name });
  } catch (err) { res.status(500).json({ error: err.message }); }
});

app.delete("/api/buckets/:name", requireAuth, requireAdmin, async (req, res) => {
  try {
    await minio.removeBucket(req.params.name);
    await logAccess(req, "delete_bucket", `/api/buckets/${req.params.name}`, 200);
    res.json({ status: "ok" });
  } catch (err) { res.status(500).json({ error: err.message }); }
});

app.get("/api/buckets/:name/objects", requireAuth, async (req, res) => {
  const prefix = req.query.prefix || "";
  const delimiter = req.query.delimiter || "/";
  try {
    const objects = [];
    const prefixes = [];
    const stream = minio.listObjectsV2(req.params.name, prefix, false);
    for await (const obj of stream) {
      if (obj.prefix) {
        prefixes.push({ prefix: obj.prefix });
      } else {
        objects.push({ name: obj.name, size: obj.size, lastModified: obj.lastModified, etag: obj.etag });
      }
    }
    await logAccess(req, "list_objects", `/api/buckets/${req.params.name}/objects`, 200);
    res.json({ prefixes, objects });
  } catch (err) { res.status(500).json({ error: err.message }); }
});

// ── Routes: Nessie Catalog Browser ───────────────────────────────────────────

async function nessieApi(path) {
  const controller = new AbortController();
  const timeout = setTimeout(() => controller.abort(), 5000);
  const resp = await fetch(`http://172.28.1.12:19120/api/v2${path}`, { signal: controller.signal });
  clearTimeout(timeout);
  if (!resp.ok) throw new Error(`Nessie API error: ${resp.status}`);
  return resp.json();
}

app.get("/api/catalog/branches", requireAuth, async (req, res) => {
  try {
    const data = await nessieApi("/trees");
    await logAccess(req, "list_branches", "/api/catalog/branches", 200);
    res.json(data);
  } catch (err) { res.status(500).json({ error: err.message }); }
});

app.get("/api/catalog/branches/:ref/entries", requireAuth, async (req, res) => {
  try {
    const data = await nessieApi(`/trees/${encodeURIComponent(req.params.ref)}/entries`);
    await logAccess(req, "list_entries", `/api/catalog/branches/${req.params.ref}/entries`, 200);
    res.json(data);
  } catch (err) { res.status(500).json({ error: err.message }); }
});

app.get("/api/catalog/branches/:ref/history", requireAuth, async (req, res) => {
  try {
    const data = await nessieApi(`/trees/${encodeURIComponent(req.params.ref)}/history`);
    await logAccess(req, "list_history", `/api/catalog/branches/${req.params.ref}/history`, 200);
    res.json(data);
  } catch (err) { res.status(500).json({ error: err.message }); }
});

// ── SPA Fallback ─────────────────────────────────────────────────────────────

app.get("*", (_req, res) => {
  res.sendFile(path.join(__dirname, "public", "index.html"));
});

// ── Start ────────────────────────────────────────────────────────────────────

app.listen(PORT, "0.0.0.0", () => {
  console.log(`Manager App listening on http://0.0.0.0:${PORT}`);
  setupOIDC();
});
SERVER

ok "server.js und package.json geschrieben."

# ── Frontend (index.html) ────────────────────────────────────────────────────

section "Frontend generieren"

cat > "$TARGET_DIR/manager/public/index.html" <<'HTML'
<!DOCTYPE html>
<html lang="de">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Lakehouse Manager</title>
<style>
:root {
  --bg: #0f1117; --surface: #1a1d27; --border: #2a2d3a;
  --text: #e4e4e7; --muted: #8b8d98; --accent: #6c8cff;
  --accent-hover: #8ba4ff; --green: #4ade80; --red: #f87171;
  --yellow: #facc15; --radius: 8px;
}
* { margin: 0; padding: 0; box-sizing: border-box; }
body { font-family: -apple-system, BlinkMacSystemFont, 'Segoe UI', system-ui, sans-serif;
  background: var(--bg); color: var(--text); min-height: 100vh; }
a { color: var(--accent); text-decoration: none; }

/* Layout */
.app { display: flex; min-height: 100vh; }
.sidebar { width: 220px; background: var(--surface); border-right: 1px solid var(--border);
  padding: 20px 0; display: flex; flex-direction: column; position: fixed; height: 100vh; }
.sidebar h1 { font-size: 16px; padding: 0 20px 20px; border-bottom: 1px solid var(--border);
  color: var(--accent); letter-spacing: 0.5px; }
.sidebar nav { flex: 1; padding: 12px 0; }
.sidebar nav a { display: block; padding: 10px 20px; color: var(--muted);
  transition: all 0.15s; font-size: 14px; }
.sidebar nav a:hover, .sidebar nav a.active { color: var(--text); background: rgba(108,140,255,0.08); }
.sidebar nav a.active { border-right: 2px solid var(--accent); }
.sidebar .user-info { padding: 12px 20px; border-top: 1px solid var(--border);
  font-size: 13px; color: var(--muted); }
.main { margin-left: 220px; flex: 1; padding: 32px; }
.main h2 { font-size: 22px; margin-bottom: 24px; font-weight: 600; }

/* Cards */
.grid { display: grid; grid-template-columns: repeat(auto-fill, minmax(240px, 1fr)); gap: 16px; margin-bottom: 24px; }
.card { background: var(--surface); border: 1px solid var(--border); border-radius: var(--radius);
  padding: 20px; }
.card h3 { font-size: 14px; color: var(--muted); margin-bottom: 8px; font-weight: 500; }
.card .value { font-size: 24px; font-weight: 600; }
.status-dot { display: inline-block; width: 8px; height: 8px; border-radius: 50%; margin-right: 8px; }
.status-dot.healthy { background: var(--green); }
.status-dot.unhealthy { background: var(--red); }

/* Tables */
table { width: 100%; border-collapse: collapse; background: var(--surface);
  border: 1px solid var(--border); border-radius: var(--radius); overflow: hidden; }
th, td { padding: 12px 16px; text-align: left; border-bottom: 1px solid var(--border); font-size: 14px; }
th { color: var(--muted); font-weight: 500; font-size: 12px; text-transform: uppercase; letter-spacing: 0.5px; }
tr:last-child td { border-bottom: none; }

/* Buttons */
.btn { padding: 8px 16px; border-radius: var(--radius); border: 1px solid var(--border);
  background: var(--surface); color: var(--text); cursor: pointer; font-size: 14px;
  transition: all 0.15s; display: inline-flex; align-items: center; gap: 6px; }
.btn:hover { border-color: var(--accent); }
.btn-primary { background: var(--accent); border-color: var(--accent); color: #fff; }
.btn-primary:hover { background: var(--accent-hover); }
.btn-danger { color: var(--red); }
.btn-danger:hover { border-color: var(--red); background: rgba(248,113,113,0.1); }
.btn-sm { padding: 4px 10px; font-size: 12px; }
.btn-sso { background: #1a5276; border-color: #2471a3; color: #fff; width: 100%;
  justify-content: center; padding: 12px 16px; font-size: 15px; }
.btn-sso:hover { background: #2471a3; }

/* Forms */
input, select, textarea { background: var(--bg); border: 1px solid var(--border);
  border-radius: var(--radius); padding: 10px 12px; color: var(--text); font-size: 14px;
  width: 100%; outline: none; }
input:focus, select:focus { border-color: var(--accent); }
label { display: block; margin-bottom: 6px; font-size: 13px; color: var(--muted); }
.form-group { margin-bottom: 16px; }

/* Modal */
.modal-overlay { position: fixed; inset: 0; background: rgba(0,0,0,0.6);
  display: flex; align-items: center; justify-content: center; z-index: 100; }
.modal { background: var(--surface); border: 1px solid var(--border); border-radius: 12px;
  padding: 28px; width: 500px; max-width: 90vw; max-height: 85vh; overflow-y: auto; }
.modal h3 { margin-bottom: 20px; font-size: 18px; }
.modal-actions { display: flex; justify-content: flex-end; gap: 8px; margin-top: 20px; }

/* Login */
.login-wrap { display: flex; align-items: center; justify-content: center;
  min-height: 100vh; background: var(--bg); }
.login-box { background: var(--surface); border: 1px solid var(--border);
  border-radius: 12px; padding: 40px; width: 400px; }
.login-box h1 { text-align: center; margin-bottom: 8px; font-size: 20px; color: var(--accent); }
.login-box p { text-align: center; margin-bottom: 24px; color: var(--muted); font-size: 14px; }
.login-box .btn { width: 100%; justify-content: center; margin-top: 8px; }
.error-msg { color: var(--red); font-size: 13px; margin-bottom: 12px; text-align: center; }
.divider { display: flex; align-items: center; gap: 12px; margin: 20px 0; color: var(--muted); font-size: 13px; }
.divider::before, .divider::after { content: ""; flex: 1; border-top: 1px solid var(--border); }

/* Permissions Matrix */
.perm-matrix { width: 100%; }
.perm-matrix th { font-size: 11px; padding: 8px; }
.perm-matrix td { padding: 8px; text-align: center; }
.perm-matrix td:first-child { text-align: left; font-weight: 500; }
.perm-matrix select { width: auto; padding: 4px 8px; font-size: 12px; }

/* Key reveal */
.key-reveal { background: var(--bg); border: 1px solid var(--accent); border-radius: var(--radius);
  padding: 16px; margin: 16px 0; word-break: break-all; font-family: monospace; font-size: 13px; }
.key-warning { color: var(--yellow); font-size: 13px; margin-bottom: 8px; }

/* Badges */
.badge { display: inline-block; padding: 2px 8px; border-radius: 4px; font-size: 12px; font-weight: 500; }
.badge-green { background: rgba(74,222,128,0.15); color: var(--green); }
.badge-red { background: rgba(248,113,113,0.15); color: var(--red); }

/* Filter bar */
.filter-bar { display: flex; gap: 12px; margin-bottom: 16px; }
.filter-bar input { max-width: 250px; }

/* Service links */
.service-card { display: flex; align-items: center; justify-content: space-between; }
.service-card .svc-type { color: var(--muted); font-size: 12px; padding: 2px 6px;
  border: 1px solid var(--border); border-radius: 4px; }
</style>
</head>
<body>
<div id="app"></div>
<script>
(function() {
"use strict";

const $ = (s, c) => (c || document).querySelector(s);
const $$ = (s, c) => [...(c || document).querySelectorAll(s)];
let currentUser = null;

// ── API ──────────────────────────────────────────────────────────────────

async function api(path, opts = {}) {
  const res = await fetch(path, {
    headers: { "Content-Type": "application/json", ...opts.headers },
    ...opts,
    body: opts.body ? JSON.stringify(opts.body) : undefined,
  });
  if (res.status === 401 && !path.includes("/auth/")) {
    currentUser = null;
    route();
    throw new Error("Unauthorized");
  }
  const data = await res.json();
  if (!res.ok) throw new Error(data.error || "Fehler");
  return data;
}

// ── Router ───────────────────────────────────────────────────────────────

function route() {
  const hash = location.hash.slice(1) || "/dashboard";
  if (!currentUser && hash !== "/login") { location.hash = "#/login"; return; }
  if (currentUser && hash === "/login") { location.hash = "#/dashboard"; return; }
  const routes = {
    "/login": renderLogin, "/dashboard": renderDashboard, "/keys": renderKeys,
    "/buckets": renderBuckets, "/logs": renderLogs, "/services": renderServices,
    "/users": renderUsers, "/catalog": renderCatalog,
  };
  (routes[hash] || renderDashboard)();
}

window.addEventListener("hashchange", route);

// ── Init ─────────────────────────────────────────────────────────────────

async function init() {
  try {
    currentUser = await api("/auth/me");
  } catch { currentUser = null; }
  route();
}

// ── Layout ───────────────────────────────────────────────────────────────

function layout(page, content) {
  const hash = location.hash.slice(1) || "/dashboard";
  const nav = [
    ["/dashboard", "Dashboard"], ["/users", "Users"], ["/keys", "API Keys"],
    ["/buckets", "Buckets"], ["/catalog", "Catalog"],
    ["/logs", "Access Logs"], ["/services", "Services"],
  ];
  document.getElementById("app").innerHTML = `
    <div class="app">
      <div class="sidebar">
        <h1>LAKEHOUSE</h1>
        <nav>${nav.map(([h, l]) => `<a href="#${h}" class="${hash === h ? "active" : ""}">${l}</a>`).join("")}</nav>
        <div class="user-info">
          ${currentUser.username} (${currentUser.role})<br>
          <a href="/auth/oidc/logout" style="font-size:12px;margin-top:4px;display:inline-block">Logout</a>
        </div>
      </div>
      <div class="main"><h2>${page}</h2>${content}</div>
    </div>`;
}

// ── Login ────────────────────────────────────────────────────────────────

function renderLogin() {
  document.getElementById("app").innerHTML = `
    <div class="login-wrap"><div class="login-box">
      <h1>LAKEHOUSE</h1><p>Management Console</p>
      <a href="/auth/oidc" class="btn btn-sso">Mit Keycloak anmelden (SSO)</a>
      <div class="divider">oder mit Passwort</div>
      <div id="login-error" class="error-msg" style="display:none"></div>
      <form id="login-form">
        <div class="form-group"><label>Username</label><input id="l-user" required></div>
        <div class="form-group"><label>Passwort</label><input id="l-pass" type="password" required></div>
        <button class="btn btn-primary" type="submit">Login</button>
      </form>
    </div></div>`;
  $("#login-form").onsubmit = async (e) => {
    e.preventDefault();
    try {
      currentUser = await api("/auth/login", { method: "POST",
        body: { username: $("#l-user").value, password: $("#l-pass").value } });
      location.hash = "#/dashboard";
    } catch (err) {
      const el = $("#login-error"); el.textContent = err.message; el.style.display = "block";
    }
  };
}

// ── Dashboard ────────────────────────────────────────────────────────────

async function renderDashboard() {
  layout("Dashboard", '<div class="grid" id="health-grid"></div>' +
    '<h2 style="margin-top:16px">Letzte Aktivitaeten</h2>' +
    '<table id="recent-logs"><thead><tr><th>Zeit</th><th>Aktion</th><th>Ressource</th><th>User</th></tr></thead><tbody></tbody></table>');
  try {
    const health = await api("/api/health");
    $("#health-grid").innerHTML = health.map(s => `
      <div class="card"><h3>${s.name}</h3>
        <div class="value"><span class="status-dot ${s.status}"></span>${s.status}</div>
      </div>`).join("");
  } catch { $("#health-grid").innerHTML = '<div class="card"><h3>Fehler</h3><div class="value">Services nicht erreichbar</div></div>'; }
  try {
    const logs = await api("/api/logs?limit=10");
    const tb = $("table#recent-logs tbody");
    tb.innerHTML = logs.map(l => `<tr><td>${new Date(l.ts).toLocaleString("de")}</td>
      <td>${esc(l.action)}</td><td>${esc(l.resource || "-")}</td>
      <td>${esc(l.username || l.key_name || "-")}</td></tr>`).join("");
  } catch {}
}

// ── Keys ─────────────────────────────────────────────────────────────────

async function renderKeys() {
  layout("API Keys",
    `${currentUser.role === "admin" ? '<button class="btn btn-primary" id="new-key-btn">Neuen Key erstellen</button><br><br>' : ''}
     <table id="keys-table"><thead><tr><th>Name</th><th>Prefix</th><th>Status</th>
       <th>Erstellt</th><th>Zuletzt genutzt</th><th>Ablauf</th>${currentUser.role === "admin" ? "<th></th>" : ""}</tr></thead>
       <tbody></tbody></table>`);
  const keys = await api("/api/keys");
  const tb = $("table#keys-table tbody");
  tb.innerHTML = keys.map(k => `<tr>
    <td><strong>${esc(k.name)}</strong>${k.description ? `<br><small style="color:var(--muted)">${esc(k.description)}</small>` : ""}</td>
    <td style="font-family:monospace">${esc(k.key_prefix)}...</td>
    <td>${k.is_active ? '<span class="badge badge-green">Aktiv</span>' : '<span class="badge badge-red">Widerrufen</span>'}</td>
    <td>${new Date(k.created_at).toLocaleDateString("de")}</td>
    <td>${k.last_used ? new Date(k.last_used).toLocaleString("de") : "-"}</td>
    <td>${k.expires_at ? new Date(k.expires_at).toLocaleDateString("de") : "-"}</td>
    ${currentUser.role === "admin" ? `<td>${k.is_active ? `<button class="btn btn-danger btn-sm revoke-btn" data-id="${k.id}">Widerrufen</button>` : ""}</td>` : ""}
  </tr>`).join("") || '<tr><td colspan="7" style="text-align:center;color:var(--muted)">Keine Keys vorhanden</td></tr>';

  $$(".revoke-btn").forEach(b => b.onclick = async () => {
    if (!confirm("Key widerrufen?")) return;
    await api(`/api/keys/${b.dataset.id}`, { method: "DELETE" }); renderKeys();
  });

  const nkb = $("#new-key-btn");
  if (nkb) nkb.onclick = () => showNewKeyModal();
}

function showNewKeyModal() {
  const overlay = document.createElement("div"); overlay.className = "modal-overlay";
  overlay.innerHTML = `<div class="modal">
    <h3>Neuen API Key erstellen</h3>
    <div class="form-group"><label>Name</label><input id="mk-name" required></div>
    <div class="form-group"><label>Beschreibung</label><textarea id="mk-desc" rows="2"></textarea></div>
    <div class="form-group"><label>Ablaufdatum (optional)</label><input id="mk-exp" type="date"></div>
    <div class="form-group"><label>Berechtigungen</label>
      <table class="perm-matrix"><thead><tr><th>Service</th><th>Berechtigung</th></tr></thead><tbody>
        <tr><td>MinIO (Storage)</td><td><select id="perm-minio"><option value="none">Keine</option><option value="read">Read</option><option value="write">Write</option><option value="admin">Admin</option></select></td></tr>
        <tr><td>Trino (SQL)</td><td><select id="perm-trino"><option value="none">Keine</option><option value="read">Read</option><option value="write">Write</option><option value="admin">Admin</option></select></td></tr>
        <tr><td>Nessie (Catalog)</td><td><select id="perm-nessie"><option value="none">Keine</option><option value="read">Read</option><option value="write">Write</option><option value="admin">Admin</option></select></td></tr>
      </tbody></table>
    </div>
    <div class="modal-actions">
      <button class="btn" id="mk-cancel">Abbrechen</button>
      <button class="btn btn-primary" id="mk-create">Erstellen</button>
    </div>
  </div>`;
  document.body.appendChild(overlay);
  overlay.onclick = (e) => { if (e.target === overlay) overlay.remove(); };
  $("#mk-cancel").onclick = () => overlay.remove();
  $("#mk-create").onclick = async () => {
    const name = $("#mk-name").value.trim();
    if (!name) { alert("Name erforderlich"); return; }
    const permissions = {
      minio: $("#perm-minio").value, trino: $("#perm-trino").value, nessie: $("#perm-nessie").value,
    };
    const body = { name, description: $("#mk-desc").value.trim() || null, permissions };
    const exp = $("#mk-exp").value;
    if (exp) body.expires_at = new Date(exp).toISOString();
    try {
      const result = await api("/api/keys", { method: "POST", body });
      overlay.remove();
      showKeyReveal(result);
    } catch (err) { alert(err.message); }
  };
}

function showKeyReveal(result) {
  const overlay = document.createElement("div"); overlay.className = "modal-overlay";
  overlay.innerHTML = `<div class="modal">
    <h3>Key erstellt</h3>
    <p class="key-warning">Dieser Key wird nur einmal angezeigt. Bitte jetzt kopieren!</p>
    <div class="key-reveal" id="key-text">${esc(result.key)}</div>
    <div class="modal-actions">
      <button class="btn" id="kr-copy">Kopieren</button>
      <button class="btn btn-primary" id="kr-done">Fertig</button>
    </div>
  </div>`;
  document.body.appendChild(overlay);
  $("#kr-copy").onclick = () => { navigator.clipboard.writeText(result.key); $("#kr-copy").textContent = "Kopiert!"; };
  $("#kr-done").onclick = () => { overlay.remove(); renderKeys(); };
}

// ── Buckets ──────────────────────────────────────────────────────────────

async function renderBuckets() {
  layout("Buckets",
    `${currentUser.role === "admin" ? '<button class="btn btn-primary" id="new-bucket-btn">Neuen Bucket erstellen</button><br><br>' : ''}
     <div class="grid" id="bucket-grid"></div>
     <div id="object-browser" style="margin-top:24px;display:none">
       <h2 id="obj-title" style="margin-bottom:16px"></h2>
       <div id="obj-path" style="font-family:monospace;font-size:13px;color:var(--muted);margin-bottom:12px"></div>
       <table id="obj-table"><thead><tr><th>Name</th><th>Groesse</th><th>Geaendert</th></tr></thead><tbody></tbody></table>
     </div>`);
  try {
    const buckets = await api("/api/buckets");
    $("#bucket-grid").innerHTML = buckets.map(b => `
      <div class="card" style="cursor:pointer" data-bucket="${esc(b.name)}">
        <h3>${esc(b.name)}</h3>
        <div class="value">${formatBytes(b.size)}</div>
        <div style="color:var(--muted);font-size:13px;margin-top:4px">${b.objects} Objekte</div>
        ${currentUser.role === "admin" && b.objects === 0 ? `<button class="btn btn-danger btn-sm del-bucket-btn" data-name="${esc(b.name)}" style="margin-top:8px">Loeschen</button>` : ""}
      </div>`).join("") || '<div class="card"><h3>Keine Buckets</h3></div>';

    $$("[data-bucket]").forEach(c => c.onclick = (e) => {
      if (e.target.classList.contains("del-bucket-btn")) return;
      browseObjects(c.dataset.bucket, "");
    });
    $$(".del-bucket-btn").forEach(b => { b.onclick = async (e) => {
      e.stopPropagation();
      if (!confirm(`Bucket "${b.dataset.name}" loeschen?`)) return;
      await api(`/api/buckets/${b.dataset.name}`, { method: "DELETE" }); renderBuckets();
    }; });
  } catch { $("#bucket-grid").innerHTML = '<div class="card"><h3>Fehler</h3><div class="value">MinIO nicht erreichbar</div></div>'; }

  const nbb = $("#new-bucket-btn");
  if (nbb) nbb.onclick = async () => {
    const name = prompt("Bucket-Name (Kleinbuchstaben, 3-63 Zeichen):");
    if (!name) return;
    try { await api("/api/buckets", { method: "POST", body: { name } }); renderBuckets(); }
    catch (err) { alert(err.message); }
  };
}

async function browseObjects(bucket, prefix) {
  const browser = $("#object-browser");
  browser.style.display = "block";
  $("#obj-title").textContent = bucket;
  const parts = prefix.split("/").filter(Boolean);
  const crumbs = [`<a href="#" class="obj-nav" data-prefix="">/ root</a>`];
  let acc = "";
  parts.forEach(p => { acc += p + "/"; crumbs.push(`<a href="#" class="obj-nav" data-prefix="${esc(acc)}">${esc(p)}</a>`); });
  $("#obj-path").innerHTML = crumbs.join(" / ");

  try {
    const data = await api(`/api/buckets/${encodeURIComponent(bucket)}/objects?prefix=${encodeURIComponent(prefix)}`);
    const tb = $("table#obj-table tbody");
    const rows = [];
    (data.prefixes || []).forEach(p => rows.push(`<tr class="obj-folder" data-prefix="${esc(p.prefix)}" style="cursor:pointer">
      <td style="color:var(--accent)">📁 ${esc(p.prefix.replace(prefix, ""))}</td><td>-</td><td>-</td></tr>`));
    (data.objects || []).forEach(o => rows.push(`<tr>
      <td>${esc(o.name.replace(prefix, ""))}</td><td>${formatBytes(o.size)}</td>
      <td>${o.lastModified ? new Date(o.lastModified).toLocaleString("de") : "-"}</td></tr>`));
    tb.innerHTML = rows.join("") || '<tr><td colspan="3" style="text-align:center;color:var(--muted)">Leer</td></tr>';

    $$(".obj-folder").forEach(r => r.onclick = () => browseObjects(bucket, r.dataset.prefix));
    $$(".obj-nav").forEach(a => { a.onclick = (e) => { e.preventDefault(); browseObjects(bucket, a.dataset.prefix); }; });
  } catch (err) {
    $("table#obj-table tbody").innerHTML = `<tr><td colspan="3" style="color:var(--red)">${esc(err.message)}</td></tr>`;
  }
}

// ── Logs ─────────────────────────────────────────────────────────────────

async function renderLogs() {
  layout("Access Logs",
    `<div class="filter-bar">
       <input id="log-filter-key" placeholder="Key-Name filtern...">
       <input id="log-filter-action" placeholder="Aktion filtern...">
     </div>
     <table id="logs-table"><thead><tr><th>Zeit</th><th>Aktion</th><th>Ressource</th>
       <th>Key/User</th><th>IP</th><th>Status</th></tr></thead><tbody></tbody></table>`);
  let allLogs = [];
  try { allLogs = await api("/api/logs?limit=500"); } catch {}

  function filterAndRender() {
    const fk = ($("#log-filter-key")?.value || "").toLowerCase();
    const fa = ($("#log-filter-action")?.value || "").toLowerCase();
    const filtered = allLogs.filter(l =>
      (!fk || (l.key_name || l.username || "").toLowerCase().includes(fk)) &&
      (!fa || l.action.toLowerCase().includes(fa)));
    $("table#logs-table tbody").innerHTML = filtered.map(l => `<tr>
      <td>${new Date(l.ts).toLocaleString("de")}</td><td>${esc(l.action)}</td>
      <td>${esc(l.resource || "-")}</td><td>${esc(l.username || l.key_name || "-")}</td>
      <td>${esc(l.ip_address || "-")}</td><td>${l.status_code || "-"}</td>
    </tr>`).join("") || '<tr><td colspan="6" style="text-align:center;color:var(--muted)">Keine Eintraege</td></tr>';
  }

  filterAndRender();
  $("#log-filter-key").oninput = filterAndRender;
  $("#log-filter-action").oninput = filterAndRender;
}

// ── Users (Keycloak) ────────────────────────────────────────────────────

async function renderUsers() {
  layout("User-Verwaltung",
    `${currentUser.role === "admin" ? '<button class="btn btn-primary" id="new-user-btn">Neuen User erstellen</button><br><br>' : ''}
     <table id="users-table"><thead><tr><th>Username</th><th>E-Mail</th><th>Rollen</th>
       <th>Status</th>${currentUser.role === "admin" ? "<th></th>" : ""}</tr></thead>
       <tbody><tr><td colspan="5" style="text-align:center;color:var(--muted)">Lade...</td></tr></tbody></table>`);
  try {
    const users = await api("/api/admin/users");
    const tb = $("table#users-table tbody");
    tb.innerHTML = users.map(u => `<tr>
      <td><strong>${esc(u.username)}</strong></td>
      <td>${esc(u.email || "-")}</td>
      <td>${(u.realmRoles || []).filter(r => !r.startsWith("default-")).map(r =>
        `<span class="badge badge-green">${esc(r)}</span>`).join(" ") || "-"}</td>
      <td>${u.enabled ? '<span class="badge badge-green">Aktiv</span>' : '<span class="badge badge-red">Deaktiviert</span>'}</td>
      ${currentUser.role === "admin" ? `<td>
        <button class="btn btn-sm toggle-user-btn" data-id="${u.id}" data-enabled="${u.enabled}">${u.enabled ? "Deaktivieren" : "Aktivieren"}</button>
        <button class="btn btn-sm role-btn" data-id="${u.id}" data-username="${esc(u.username)}">Rollen</button>
      </td>` : ""}
    </tr>`).join("") || '<tr><td colspan="5" style="text-align:center;color:var(--muted)">Keine User</td></tr>';

    $$(".toggle-user-btn").forEach(b => b.onclick = async () => {
      await api(`/api/admin/users/${b.dataset.id}/enabled`, { method: "PUT", body: { enabled: b.dataset.enabled !== "true" } });
      renderUsers();
    });
    $$(".role-btn").forEach(b => b.onclick = () => showRoleModal(b.dataset.id, b.dataset.username));
  } catch (err) {
    $("table#users-table tbody").innerHTML = `<tr><td colspan="5" style="color:var(--red)">Fehler: ${esc(err.message)}</td></tr>`;
  }

  const nub = $("#new-user-btn");
  if (nub) nub.onclick = () => showNewUserModal();
}

function showNewUserModal() {
  const overlay = document.createElement("div"); overlay.className = "modal-overlay";
  overlay.innerHTML = `<div class="modal">
    <h3>Neuen User erstellen</h3>
    <div class="form-group"><label>Username</label><input id="nu-user" required></div>
    <div class="form-group"><label>E-Mail (optional)</label><input id="nu-email" type="email"></div>
    <div class="form-group"><label>Passwort</label><input id="nu-pass" type="password" required></div>
    <div class="form-group"><label>Rolle</label>
      <select id="nu-role"><option value="auditor">auditor</option><option value="data-engineer">data-engineer</option><option value="lakehouse-admin">lakehouse-admin</option></select>
    </div>
    <div class="modal-actions">
      <button class="btn" id="nu-cancel">Abbrechen</button>
      <button class="btn btn-primary" id="nu-create">Erstellen</button>
    </div>
  </div>`;
  document.body.appendChild(overlay);
  overlay.onclick = (e) => { if (e.target === overlay) overlay.remove(); };
  $("#nu-cancel").onclick = () => overlay.remove();
  $("#nu-create").onclick = async () => {
    const username = $("#nu-user").value.trim();
    const password = $("#nu-pass").value;
    if (!username || !password) { alert("Username und Passwort erforderlich"); return; }
    try {
      await api("/api/admin/users", { method: "POST", body: {
        username, email: $("#nu-email").value.trim() || undefined, password, role: $("#nu-role").value
      }});
      overlay.remove(); renderUsers();
    } catch (err) { alert(err.message); }
  };
}

function showRoleModal(userId, username) {
  const overlay = document.createElement("div"); overlay.className = "modal-overlay";
  overlay.innerHTML = `<div class="modal">
    <h3>Rollen fuer ${esc(username)}</h3>
    <div class="form-group" id="role-checkboxes">Lade...</div>
    <div class="modal-actions">
      <button class="btn" id="rm-cancel">Abbrechen</button>
      <button class="btn btn-primary" id="rm-save">Speichern</button>
    </div>
  </div>`;
  document.body.appendChild(overlay);
  overlay.onclick = (e) => { if (e.target === overlay) overlay.remove(); };
  $("#rm-cancel").onclick = () => overlay.remove();

  (async () => {
    const allRoles = await api("/api/admin/roles");
    const userRoles = (await api("/api/admin/users")).find(u => u.id === userId)?.realmRoles || [];
    $("#role-checkboxes").innerHTML = allRoles.map(r => `
      <label style="display:flex;align-items:center;gap:8px;margin-bottom:8px;cursor:pointer">
        <input type="checkbox" value="${esc(r.name)}" ${userRoles.includes(r.name) ? "checked" : ""} style="width:auto">
        ${esc(r.name)} <small style="color:var(--muted)">${esc(r.description || "")}</small>
      </label>`).join("");
  })();

  $("#rm-save").onclick = async () => {
    const checked = $$("#role-checkboxes input:checked").map(c => c.value);
    try {
      await api(`/api/admin/users/${userId}/roles`, { method: "PUT", body: { roles: checked } });
      overlay.remove(); renderUsers();
    } catch (err) { alert(err.message); }
  };
}

// ── Catalog (Nessie) ────────────────────────────────────────────────────

async function renderCatalog() {
  layout("Data Catalog",
    `<div class="form-group" style="max-width:300px">
       <label>Branch / Tag</label>
       <select id="cat-branch" style="margin-bottom:16px"><option>Lade...</option></select>
     </div>
     <div id="cat-content"></div>`);
  try {
    const data = await api("/api/catalog/branches");
    const refs = data.references || [];
    const sel = $("#cat-branch");
    sel.innerHTML = refs.map(r => `<option value="${esc(r.name)}" ${r.name === "main" ? "selected" : ""}>${esc(r.name)} (${r.type})</option>`).join("");
    sel.onchange = () => loadEntries(sel.value);
    if (refs.length > 0) loadEntries(refs.find(r => r.name === "main")?.name || refs[0].name);
  } catch (err) {
    $("#cat-content").innerHTML = `<p style="color:var(--red)">Fehler: ${esc(err.message)}</p>`;
  }
}

async function loadEntries(ref) {
  const cont = $("#cat-content");
  cont.innerHTML = '<p style="color:var(--muted)">Lade Eintraege...</p>';
  try {
    const data = await api(`/api/catalog/branches/${encodeURIComponent(ref)}/entries`);
    const entries = data.entries || [];
    if (entries.length === 0) {
      cont.innerHTML = '<p style="color:var(--muted)">Keine Tabellen in diesem Branch.</p>';
      return;
    }
    cont.innerHTML = `<table><thead><tr><th>Typ</th><th>Namespace</th><th>Name</th></tr></thead><tbody>
      ${entries.map(e => `<tr>
        <td><span class="badge ${e.type === "ICEBERG_TABLE" ? "badge-green" : "badge-red"}">${esc(e.type)}</span></td>
        <td>${esc((e.key?.elements || []).slice(0, -1).join(".") || "-")}</td>
        <td><strong>${esc((e.key?.elements || []).slice(-1)[0] || "-")}</strong></td>
      </tr>`).join("")}
    </tbody></table>`;
  } catch (err) {
    cont.innerHTML = `<p style="color:var(--red)">Fehler: ${esc(err.message)}</p>`;
  }
}

// ── Services ─────────────────────────────────────────────────────────────

function renderServices() {
  const d = currentUser.baseDomain || "lakehouse.local";
  const services = [
    { name: "Management App", url: `https://app.${d}`, type: "Web App" },
    { name: "Keycloak Admin", url: `https://keycloak.${d}`, type: "Identity" },
    { name: "Grafana", url: `https://grafana.${d}`, type: "Monitoring" },
    { name: "Airflow", url: `https://airflow.${d}`, type: "Orchestration" },
    { name: "Spark Master UI", url: `https://spark.${d}`, type: "Compute" },
    { name: "Trino UI", url: `https://trino.${d}`, type: "SQL Engine" },
    { name: "Prometheus", url: `https://prometheus.${d}`, type: "Metrics" },
    { name: "MinIO Console", url: `https://minio.${d}`, type: "Storage" },
    { name: "Nessie API", url: `https://nessie.${d}`, type: "Catalog" },
    { name: "Polaris API", url: `https://polaris.${d}`, type: "Catalog" },
  ];
  layout("Services", `<div class="grid">${services.map(s => `
    <div class="card service-card">
      <div><h3>${s.name}</h3><a href="${s.url}" target="_blank">${s.url}</a></div>
      <div class="svc-type">${s.type}</div>
    </div>`).join("")}</div>`);
}

// ── Helpers ──────────────────────────────────────────────────────────────

function esc(s) { if (!s) return ""; const d = document.createElement("div"); d.textContent = s; return d.innerHTML; }
function formatBytes(b) {
  if (b === 0) return "0 B";
  const k = 1024, s = ["B","KB","MB","GB","TB"];
  const i = Math.floor(Math.log(b) / Math.log(k));
  return (b / Math.pow(k, i)).toFixed(1) + " " + s[i];
}

init();
})();
</script>
</body>
</html>
HTML

ok "index.html geschrieben."

# ── Dockerfile + .dockerignore ───────────────────────────────────────────────

section "Dockerfile generieren"

cat > "$TARGET_DIR/manager/Dockerfile" <<'DOCKERFILE'
FROM node:20-alpine
WORKDIR /app
COPY package.json ./
RUN npm install --omit=dev
COPY . .
USER node
EXPOSE 8085
HEALTHCHECK --interval=30s CMD node -e "require('http').get('http://127.0.0.1:8085/api/ping',r=>{process.exit(r.statusCode===200?0:1)}).on('error',()=>process.exit(1))"
CMD ["node", "server.js"]
DOCKERFILE

cat > "$TARGET_DIR/manager/.dockerignore" <<'DOCKERIGNORE'
node_modules
.env
*.md
DOCKERIGNORE

ok "Dockerfile und .dockerignore geschrieben."

# ── Docker Compose starten ───────────────────────────────────────────────────

section "Docker Compose starten"

cd "$TARGET_DIR"
docker compose up -d --build

log "Warte auf Services..."

wait_for_health() {
  local url="$1" max_attempts="${2:-60}" attempt=0
  while [ $attempt -lt $max_attempts ]; do
    if curl -sf "$url" >/dev/null 2>&1; then
      return 0
    fi
    attempt=$((attempt + 1))
    sleep 2
  done
  return 1
}

# Keycloak braucht laenger — Health via docker compose exec pruefen
log "Warte auf Keycloak..."
KC_ATTEMPTS=0
while [ $KC_ATTEMPTS -lt 90 ]; do
  if docker compose exec -T keycloak sh -c 'exec 3<>/dev/tcp/localhost/8080 && echo OK' >/dev/null 2>&1; then
    break
  fi
  KC_ATTEMPTS=$((KC_ATTEMPTS + 1))
  sleep 2
done
if [ $KC_ATTEMPTS -ge 90 ]; then
  warn "Keycloak noch nicht bereit — SSO evtl. verzoegert verfuegbar."
else
  ok "Keycloak laeuft."
fi

# Manager App via docker compose exec pruefen (kein Port exponiert)
log "Warte auf Manager App..."
MG_ATTEMPTS=0
while [ $MG_ATTEMPTS -lt 60 ]; do
  if docker compose exec -T manager node -e "require('http').get('http://127.0.0.1:8085/api/ping',r=>{process.exit(r.statusCode===200?0:1)}).on('error',()=>process.exit(1))" 2>/dev/null; then
    break
  fi
  MG_ATTEMPTS=$((MG_ATTEMPTS + 1))
  sleep 2
done
if [ $MG_ATTEMPTS -ge 60 ]; then
  die "Manager-Container nicht erreichbar nach 120 Sekunden."
fi
ok "Manager App laeuft."

# Admin-User anlegen (via docker compose exec, da kein Port exponiert)
STATUS=$(docker compose exec -T manager node -e "require('http').get('http://127.0.0.1:8085/api/setup/status',r=>{let d='';r.on('data',c=>d+=c);r.on('end',()=>console.log(d))}).on('error',()=>console.log('error'))" 2>/dev/null | grep -c '"initialized":true' || echo "0")

if [ "$STATUS" = "0" ]; then
  echo ""
  log "Kein Admin-User vorhanden — bitte jetzt anlegen:"
  echo ""
  read -p "  Admin-Username: " ADMIN_USER
  read -s -p "  Admin-Passwort: " ADMIN_PASS
  echo ""

  if [ -z "$ADMIN_USER" ] || [ -z "$ADMIN_PASS" ]; then
    die "Username und Passwort duerfen nicht leer sein."
  fi

  RESULT=$(docker compose exec -T manager node -e "
    const http=require('http');
    const data=JSON.stringify({username:'$ADMIN_USER',password:'$ADMIN_PASS'});
    const req=http.request({hostname:'127.0.0.1',port:8085,path:'/api/setup/init',method:'POST',headers:{'Content-Type':'application/json','Content-Length':Buffer.byteLength(data)}},r=>{let b='';r.on('data',c=>b+=c);r.on('end',()=>console.log(b))});
    req.on('error',e=>console.error(e.message));req.write(data);req.end();
  " 2>/dev/null)

  if echo "$RESULT" | grep -q '"status":"ok"'; then
    ok "Admin-User '$ADMIN_USER' angelegt."
  else
    die "Fehler beim Anlegen des Admin-Users: $RESULT"
  fi
else
  ok "Admin-User existiert bereits."
fi

# ── DNS konfigurieren ────────────────────────────────────────────────────────

section "DNS konfigurieren"

HOSTS_MARKER="# lakehouse-stack"
DOMAINS="app.${BASE_DOMAIN} keycloak.${BASE_DOMAIN} auth.${BASE_DOMAIN} grafana.${BASE_DOMAIN} airflow.${BASE_DOMAIN} spark.${BASE_DOMAIN} trino.${BASE_DOMAIN} prometheus.${BASE_DOMAIN} nessie.${BASE_DOMAIN} polaris.${BASE_DOMAIN} minio.${BASE_DOMAIN}"

if grep -q "$HOSTS_MARKER" /etc/hosts 2>/dev/null; then
  ok "/etc/hosts bereits konfiguriert."
else
  echo ""
  log "Folgende DNS-Eintraege werden benoetigt:"
  echo "    127.0.0.1  $DOMAINS"
  echo ""
  read -p "  /etc/hosts automatisch anpassen? (braucht sudo) (j/N) " -n 1 -r DNS_REPLY
  echo ""
  if [[ "$DNS_REPLY" =~ ^[jJyY]$ ]]; then
    echo "127.0.0.1  $DOMAINS  $HOSTS_MARKER" | sudo tee -a /etc/hosts >/dev/null
    ok "/etc/hosts aktualisiert."
  else
    warn "Bitte manuell zu /etc/hosts hinzufuegen:"
    echo "    127.0.0.1  $DOMAINS"
  fi
fi

# ── Abschluss-Output ─────────────────────────────────────────────────────────

echo ""
printf "${GREEN}"
cat <<'BANNER'
══════════════════════════════════════════════════════════════
BANNER
printf "  ✓  OSS LAKEHOUSE STACK GESTARTET (mit SSO)\n"
cat <<'BANNER'
══════════════════════════════════════════════════════════════
BANNER
printf "${NC}"

cat <<URLS

  Management App   →  https://app.${BASE_DOMAIN}
  Keycloak Admin   →  https://keycloak.${BASE_DOMAIN}
  Grafana          →  https://grafana.${BASE_DOMAIN}
  Airflow          →  https://airflow.${BASE_DOMAIN}
  Spark Master     →  https://spark.${BASE_DOMAIN}
  Trino            →  https://trino.${BASE_DOMAIN}
  Prometheus       →  https://prometheus.${BASE_DOMAIN}
  MinIO Console    →  https://minio.${BASE_DOMAIN}
  Nessie API       →  https://nessie.${BASE_DOMAIN}
  Polaris API      →  https://polaris.${BASE_DOMAIN}

URLS

printf "${BOLD}"
cat <<PATHS
  Stoppen:   cd $TARGET_DIR && docker compose down
  Reset:     cd $TARGET_DIR && docker compose down -v
  DNS:       sudo sed -i '/lakehouse-stack/d' /etc/hosts
PATHS
printf "${NC}\n"

echo "══════════════════════════════════════════════════════════════"
echo ""
