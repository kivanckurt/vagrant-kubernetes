#!/usr/bin/env bash
# Brings up a complete single-node cluster: kubeadm init + flannel CNI +
# removal of the control-plane taint so workloads can actually schedule.
#
# Re-runnable: every step is guarded, so `vagrant provision` repairs a partial
# build instead of failing on a half-configured node.
set -euo pipefail

NODE_IP=$1
POD_CIDR="192.168.56.0/24"        # pod IPs (nodes live on 192.168.57.0/24)
ARTIFACT_DIR=/vagrant/.artifacts  # synced folder — kubectl from the host
KUBECTL="kubectl --kubeconfig /etc/kubernetes/admin.conf"

cat <<EOF > /tmp/kubeadm-config.yaml
apiVersion: kubeadm.k8s.io/v1beta4
kind: InitConfiguration
localAPIEndpoint:
  advertiseAddress: ${NODE_IP}
---
apiVersion: kubeadm.k8s.io/v1beta4
kind: ClusterConfiguration
# Set even though nothing will join: it costs one line and is fixed at init
# time, so having it means a second control plane *could* be added later
# without rebuilding. The pod CIDR below is the thing that actually pins this
# to one node.
controlPlaneEndpoint: "${NODE_IP}:6443"
networking:
  podSubnet: "${POD_CIDR}"
controllerManager:
  extraArgs:
    # The whole /24 goes to this one node: 254 pod IPs, versus the 62 it would
    # get from the /26 blocks the multi-node layout carves out. The flip side
    # is that there is no second block to hand out, so this cluster cannot grow.
    - name: node-cidr-mask-size
      value: "24"
EOF

# --- control plane -----------------------------------------------------------
if [ ! -f /etc/kubernetes/admin.conf ]; then
  kubeadm init --config /tmp/kubeadm-config.yaml

  # kubeconfig for root and the vagrant user
  mkdir -p /root/.kube /home/vagrant/.kube
  cp /etc/kubernetes/admin.conf /root/.kube/config
  cp /etc/kubernetes/admin.conf /home/vagrant/.kube/config
  chown -R vagrant:vagrant /home/vagrant/.kube
else
  echo "control plane already initialized — continuing with post-init steps"
fi

# Everything below is idempotent and runs on every provision, so an interrupted
# first run can be finished by re-provisioning.

echo "waiting for the API server..."
until $KUBECTL get --raw /healthz >/dev/null 2>&1; do sleep 3; done

# --- flannel CNI -------------------------------------------------------------
# (the default manifest assumes 10.244.0.0/16 and would pick the NAT interface)
if ! $KUBECTL -n kube-flannel get daemonset kube-flannel-ds >/dev/null 2>&1; then
  IFACE=$(ip -o -4 addr show | awk -v ip="${NODE_IP}" '$4 ~ "^"ip"/" {print $2}')
  curl -fsSL https://github.com/flannel-io/flannel/releases/latest/download/kube-flannel.yml \
    -o /tmp/kube-flannel.yml
  sed -i "s|10.244.0.0/16|${POD_CIDR}|" /tmp/kube-flannel.yml
  sed -i "/- --kube-subnet-mgr/a\\        - --iface=${IFACE}" /tmp/kube-flannel.yml
  $KUBECTL apply -f /tmp/kube-flannel.yml
else
  echo "flannel already installed"
fi

# --- make the control plane schedulable --------------------------------------
# THIS is what turns a one-machine control plane into a usable cluster. kubeadm
# taints control planes NoSchedule; on a multi-node cluster that is correct,
# because workers exist to take the load. Here there is nowhere else for a pod
# to go, so without removing it everything you deploy sits Pending forever.
#
# Checked before removing: `kubectl taint ... -` exits non-zero when the taint
# is already gone, which under `set -e` would abort a re-provision.
if $KUBECTL get node "$(hostname)" \
     -o jsonpath='{.spec.taints[*].key}' 2>/dev/null \
     | grep -q 'node-role.kubernetes.io/control-plane'; then
  $KUBECTL taint nodes --all node-role.kubernetes.io/control-plane-
  echo "control-plane taint removed — pods can now schedule here"
else
  echo "control-plane taint already removed"
fi

# Cosmetic, but it makes `kubectl get nodes` state plainly that this one machine
# is both roles.
$KUBECTL label node "$(hostname)" node-role.kubernetes.io/worker= --overwrite

# --- kubeconfig for the host -------------------------------------------------
# The synced folder is the only "sharing" this layout needs; with no second
# node there are no join tokens or certificate keys to pass around.
mkdir -p "${ARTIFACT_DIR}"
cp /etc/kubernetes/admin.conf "${ARTIFACT_DIR}/admin.conf"
chmod 600 "${ARTIFACT_DIR}/admin.conf"

echo
echo "single-node cluster ready."
echo "  from the VM:   vagrant ssh k8s -c 'kubectl get nodes'"
echo "  from the host: kubectl --kubeconfig .artifacts/admin.conf get nodes"
