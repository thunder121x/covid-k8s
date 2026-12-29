#!/usr/bin/env bash
# Tears down the entire Guardian of the Cluster stack.
# Pass --hard to also delete the minikube cluster (default: stop only).

set -euo pipefail

CLUSTER_NAME="guardian"
HARD=false
[[ "${1:-}" == "--hard" ]] && HARD=true

BOLD=$'\033[1m'
GREEN=$'\033[0;32m'
YELLOW=$'\033[1;33m'
RED=$'\033[0;31m'
CYAN=$'\033[0;36m'
NC=$'\033[0m'

step() { echo -e "\n${BOLD}${CYAN}▶ $1${NC}"; }
ok()   { echo -e "${GREEN}  ✓ $1${NC}"; }
info() { echo -e "${YELLOW}  • $1${NC}"; }
warn() { echo -e "${RED}  ! $1${NC}"; }

if $HARD; then
  minikube delete -p "$CLUSTER_NAME"
else
  minikube stop -p "$CLUSTER_NAME"
fi
