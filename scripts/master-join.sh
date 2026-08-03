#!/usr/bin/env bash
# Runs on master2: join as an additional control plane.
set -euo pipefail

NODE_IP=$1
JOIN_DIR=/vagrant/.join

[ -f /etc/kubernetes/kubelet.conf ] && { echo "already joined — skipping"; exit 0; }
[ -f "${JOIN_DIR}/master.sh" ] || { echo "ERROR: ${JOIN_DIR}/master.sh missing — bring up master1 first"; exit 1; }

eval "$(cat "${JOIN_DIR}/master.sh") --apiserver-advertise-address=${NODE_IP}"

mkdir -p /root/.kube /home/vagrant/.kube
cp /etc/kubernetes/admin.conf /root/.kube/config
cp /etc/kubernetes/admin.conf /home/vagrant/.kube/config
chown -R vagrant:vagrant /home/vagrant/.kube
