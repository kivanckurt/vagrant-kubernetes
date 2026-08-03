#!/usr/bin/env bash
# Runs on master1 only: kubeadm init + flannel CNI + share join commands.
set -euo pipefail

NODE_IP=$1
POD_CIDR="192.168.56.0/24"                    # pod IPs, per requirement
CONTROL_PLANE_ENDPOINT="192.168.57.11:6443"   # master1 (no VIP in this lab)
JOIN_DIR=/vagrant/.join

cat <<EOF > /tmp/kubeadm-config.yaml
apiVersion: kubeadm.k8s.io/v1beta4
kind: InitConfiguration
localAPIEndpoint:
  advertiseAddress: ${NODE_IP}
---
apiVersion: kubeadm.k8s.io/v1beta4
kind: ClusterConfiguration
controlPlaneEndpoint: "${CONTROL_PLANE_ENDPOINT}"
networking:
  podSubnet: "${POD_CIDR}"
controllerManager:
  extraArgs:
    # split the /24 pod network into per-node /26 blocks: 4 nodes x 62 pod IPs
    - name: node-cidr-mask-size
      value: "26"
EOF

if [ ! -f /etc/kubernetes/admin.conf ]; then
  kubeadm init --config /tmp/kubeadm-config.yaml --upload-certs

  # kubeconfig for root and the vagrant user
  mkdir -p /root/.kube /home/vagrant/.kube
  cp /etc/kubernetes/admin.conf /root/.kube/config
  cp /etc/kubernetes/admin.conf /home/vagrant/.kube/config
  chown -R vagrant:vagrant /home/vagrant/.kube

  # --- flannel CNI over the host-only interface ------------------------------
  # (default manifest assumes 10.244.0.0/16 and would pick the NAT interface)
  IFACE=$(ip -o -4 addr show | awk -v ip="${NODE_IP}" '$4 ~ "^"ip"/" {print $2}')
  curl -fsSL https://github.com/flannel-io/flannel/releases/latest/download/kube-flannel.yml \
    -o /tmp/kube-flannel.yml
  sed -i "s|10.244.0.0/16|${POD_CIDR}|" /tmp/kube-flannel.yml
  sed -i "/- --kube-subnet-mgr/a\\        - --iface=${IFACE}" /tmp/kube-flannel.yml
  kubectl apply -f /tmp/kube-flannel.yml
else
  echo "already initialized — refreshing join files only"
fi

# --- share join commands + kubeconfig through the synced folder --------------
# (always runs, so a failed/partial provision can be repaired by re-provisioning)
mkdir -p "${JOIN_DIR}"
JOIN_CMD=$(kubeadm token create --print-join-command)
# --config is required: without it kubeadm targets the NAT interface (10.0.2.15)
CERT_KEY=$(kubeadm init phase upload-certs --upload-certs --config /tmp/kubeadm-config.yaml | tail -1)

echo "${JOIN_CMD}" > "${JOIN_DIR}/worker.sh"
echo "${JOIN_CMD} --control-plane --certificate-key ${CERT_KEY}" > "${JOIN_DIR}/master.sh"
cp /etc/kubernetes/admin.conf "${JOIN_DIR}/admin.conf"   # kubectl from the host

echo "cluster initialized — join files written to ${JOIN_DIR}"
