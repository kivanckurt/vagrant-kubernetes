#!/usr/bin/env bash
# Runs on worker nodes: join the cluster + label as worker.
set -euo pipefail

JOIN_DIR=/vagrant/.join

[ -f /etc/kubernetes/kubelet.conf ] && { echo "already joined — skipping"; exit 0; }
[ -f "${JOIN_DIR}/worker.sh" ] || { echo "ERROR: ${JOIN_DIR}/worker.sh missing — bring up master1 first"; exit 1; }

eval "$(cat "${JOIN_DIR}/worker.sh")"

kubectl --kubeconfig "${JOIN_DIR}/admin.conf" \
  label node "$(hostname)" node-role.kubernetes.io/worker= --overwrite
