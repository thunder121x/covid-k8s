#!/usr/bin/env bash
# Bangkok Air Monitor — one-shot local demo setup
# Prerequisites: minikube, kubectl, helm, docker, openssl, bc

set -euo pipefail

CLUSTER_NAME="guardian"
NODES="${NODES:-1}"
CPUS=2
MEMORY_MB=3072
K8S_DIR="$(cd "$(dirname "$0")/k8s" && pwd)"
HELM_DIR="$(cd "$(dirname "$0")/helm" && pwd)"
DOCKER_DIR="$(cd "$(dirname "$0")/docker" && pwd)"

BOLD=$'\033[1m'
GREEN=$'\033[0;32m'
YELLOW=$'\033[1;33m'
CYAN=$'\033[0;36m'
NC=$'\033[0m'

step() { echo -e "\n${BOLD}${CYAN}▶ $1${NC}"; }
ok()   { echo -e "${GREEN}  ✓ $1${NC}"; }
info() { echo -e "${YELLOW}  • $1${NC}"; }

# ─── 0. Load .env then validate required secrets ──────────────────────────────
step "0 — Loading .env and validating secrets"
ROOT_DIR="$(cd "$(dirname "$0")" && pwd)"
if [[ -f "$ROOT_DIR/.env" ]]; then
  # Export every non-comment, non-blank line from .env
  set -o allexport
  # shellcheck disable=SC1091
  source "$ROOT_DIR/.env"
  set +o allexport
  info ".env loaded from $ROOT_DIR/.env"
else
  info "No .env file found — relying on shell environment"
fi

: "${DB_PASSWORD:?DB_PASSWORD is not set. Add it to .env or export it.}"
if [[ -n "${DISCORD_ID:-}" && -n "${DISCORD_TOKEN:-}" ]]; then
  DISCORD_WEBHOOK_URL="https://discord.com/api/webhooks/${DISCORD_ID}/${DISCORD_TOKEN}"
  alertmanager=(--set alertmanager.enabled=true)
else
  DISCORD_WEBHOOK_URL=""
  alertmanager=(--set alertmanager.enabled=false)
fi

# ─── 1. Start minikube (idempotent) ──────────────────────────────────────────
step "1 — Starting minikube ($NODES nodes, ${CPUS} CPU, ${MEMORY_MB}MB RAM)"
if minikube status -p "$CLUSTER_NAME" 2>/dev/null | grep -q "Running"; then
  info "minikube already running — skipping"
else
  minikube start \
    -p "$CLUSTER_NAME" \
    --nodes "$NODES" \
    --cpus "$CPUS" \
    --memory "$MEMORY_MB" \
    --driver docker \
    --kubernetes-version stable \
    --addons ingress,metrics-server
  ok "minikube cluster started"
fi

# ─── 2. Enable addons ─────────────────────────────────────────────────────────
step "2 — Enabling addons"
minikube addons enable ingress        -p "$CLUSTER_NAME" || true
minikube addons enable metrics-server -p "$CLUSTER_NAME" || true
ok "ingress + metrics-server enabled"

# ─── 3. Build images on host Docker, then load into every minikube node ───────
# docker-env is incompatible with multi-node clusters; minikube image load
# distributes the image to all nodes so imagePullPolicy: Never keeps working.
step "3 — Building and loading Docker images"
FRONTEND_DIR="$(cd "$(dirname "$0")/aqi-map-web" && pwd)"

info "Building React frontend …"
npm --prefix "$FRONTEND_DIR" ci
npm --prefix "$FRONTEND_DIR" run build

docker build -t guardian/frontend:latest        "$FRONTEND_DIR"
docker build -t guardian/aqi-ingestor:latest    "$DOCKER_DIR/ingestor"
docker build -t guardian/dashboard-api:latest   "$DOCKER_DIR/dashboard-api"
docker build -t guardian/data-aggregator:latest "$DOCKER_DIR/aggregator"
ok "Images built"

info "Loading images into all $NODES minikube nodes (this takes ~1 min) …"
minikube image load guardian/frontend:latest        -p "$CLUSTER_NAME"
minikube image load guardian/aqi-ingestor:latest    -p "$CLUSTER_NAME"
minikube image load guardian/dashboard-api:latest   -p "$CLUSTER_NAME"
minikube image load guardian/data-aggregator:latest -p "$CLUSTER_NAME"
ok "Images loaded into cluster"

# ─── 4. Install kube-prometheus-stack ────────────────────────────────────────
step "4 — Installing kube-prometheus-stack"
helm repo add prometheus-community https://prometheus-community.github.io/helm-charts 2>/dev/null || true
helm repo update

# Inject Discord webhook URL into values before installing
HELM_VALUES_TMP=$(mktemp)
trap 'rm -f "$HELM_VALUES_TMP"' EXIT
sed "s|REPLACE_WITH_DISCORD_WEBHOOK_URL|${DISCORD_WEBHOOK_URL}|g" \
  "$HELM_DIR/values-prometheus.yaml" > "$HELM_VALUES_TMP"

helm upgrade --install kube-prometheus-stack \
  prometheus-community/kube-prometheus-stack \
  --kube-context "$CLUSTER_NAME" -n monitoring --create-namespace \
  -f "$HELM_VALUES_TMP" "${alertmanager[@]}" \
  --wait --timeout 10m
rm -f "$HELM_VALUES_TMP"
ok "kube-prometheus-stack installed"

# ─── 5. Apply k8s manifests in dependency order ───────────────────────────────
step "5 — Applying Kubernetes manifests"

# 5a. Namespace + ConfigMap + Secret
kubectl --context "$CLUSTER_NAME" apply -f "$K8S_DIR/namespace.yaml"
printf 'db-password=%s\nwaqi-token=%s\n' "$DB_PASSWORD" "${WAQI_TOKEN:-}" |
  kubectl --context "$CLUSTER_NAME" -n guardian create secret generic guardian-secrets \
    --from-env-file=/dev/stdin --dry-run=client -o yaml |
  kubectl --context "$CLUSTER_NAME" apply -f -
ok "Namespace, ConfigMap, Secret applied"

# 5b. Storage layer (must be ready before apps connect)
kubectl --context "$CLUSTER_NAME" apply -f "$K8S_DIR/timescaledb-statefulset.yaml"
kubectl --context "$CLUSTER_NAME" apply -f "$K8S_DIR/redis-deployment.yaml"
info "Waiting for TimescaleDB …"
kubectl --context "$CLUSTER_NAME" rollout status statefulset/timescaledb -n guardian --timeout=120s
info "Waiting for Redis …"
kubectl --context "$CLUSTER_NAME" rollout status deployment/redis -n guardian --timeout=60s
ok "Storage layer ready"

# 5c. Application deployments
kubectl --context "$CLUSTER_NAME" apply -f "$K8S_DIR/ingestor-deployment.yaml"
kubectl --context "$CLUSTER_NAME" apply -f "$K8S_DIR/dashboard-deployment.yaml"
kubectl --context "$CLUSTER_NAME" apply -f "$K8S_DIR/aggregator-deployment.yaml"
kubectl --context "$CLUSTER_NAME" apply -f "$K8S_DIR/frontend-deployment.yaml"
ok "Application deployments applied"

# 5d. HPA (requires metrics-server)
kubectl --context "$CLUSTER_NAME" apply -f "$K8S_DIR/hpa.yaml"
ok "HPA applied"

# 5e. Ingress
# Generate self-signed TLS cert for guardian.local
if ! kubectl --context "$CLUSTER_NAME" get secret guardian-tls -n guardian &>/dev/null; then
  info "Generating self-signed TLS certificate …"
  tls_dir=$(mktemp -d)
  openssl req -x509 -nodes -newkey rsa:2048 -days 365 \
    -keyout "$tls_dir/guardian.key" \
    -out    "$tls_dir/guardian.crt" \
    -subj   "/CN=guardian.local/O=Guardian" \
    -addext "subjectAltName=DNS:guardian.local"
  kubectl --context "$CLUSTER_NAME" create secret tls guardian-tls \
    -n guardian \
    --cert="$tls_dir/guardian.crt" \
    --key="$tls_dir/guardian.key"
  rm -f "$tls_dir/guardian.key" "$tls_dir/guardian.crt"
  rmdir "$tls_dir"
fi
kubectl --context "$CLUSTER_NAME" apply -f "$K8S_DIR/ingress.yaml"
ok "Ingress applied"

# 5f. Prometheus alert rules (kube-prometheus-stack CRD must be installed first)
kubectl --context "$CLUSTER_NAME" apply -f "$K8S_DIR/prometheus-rules.yaml"
ok "PrometheusRule applied"

# ─── 6. Wait for all pods to be ready ────────────────────────────────────────
step "6 — Waiting for all pods in guardian namespace"
kubectl --context "$CLUSTER_NAME" rollout status deployment/frontend        -n guardian --timeout=60s
kubectl --context "$CLUSTER_NAME" rollout status deployment/aqi-ingestor   -n guardian --timeout=120s
kubectl --context "$CLUSTER_NAME" rollout status deployment/dashboard-api  -n guardian --timeout=120s
kubectl --context "$CLUSTER_NAME" rollout status deployment/data-aggregator -n guardian --timeout=120s
ok "All application pods ready"

# ─── 7. Print access information ─────────────────────────────────────────────
step "7 — Access information"
MINIKUBE_IP=$(minikube ip -p "$CLUSTER_NAME")

# minikube service --url blocks on Docker driver multi-node — print instructions instead
echo -e "
${BOLD}╔══════════════════════════════════════════════╗${NC}
${BOLD}║     Bangkok Air Monitor — Ready          ║${NC}
${BOLD}╚══════════════════════════════════════════════╝${NC}

── Needs minikube tunnel ──────────────────────────
  Run in a separate terminal (keep it running):
  ${YELLOW}minikube tunnel -p guardian${NC}

  Add to /etc/hosts ${YELLOW}(run once)${NC}:
  ${YELLOW}echo \"${MINIKUBE_IP}  guardian.local\" | sudo tee -a /etc/hosts${NC}

  ${GREEN}React Map${NC}      https://guardian.local/
  ${GREEN}Dashboard API${NC}  https://guardian.local/api/aqi

── No tunnel needed (port-forward) ───────────────
  ${YELLOW}kubectl port-forward svc/kube-prometheus-stack-grafana 3000:80 -n monitoring${NC}
  ${GREEN}Grafana${NC}        http://localhost:3000

  ${YELLOW}kubectl port-forward svc/kube-prometheus-stack-prometheus 9090:9090 -n monitoring${NC}
  ${GREEN}Prometheus${NC}     http://localhost:9090

── Chaos test ─────────────────────────────────────
  ${YELLOW}bash chaos/rto-test.sh${NC}
"

ok "Setup complete"
