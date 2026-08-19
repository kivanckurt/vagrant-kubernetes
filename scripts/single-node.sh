#!/usr/bin/env bash
# Brings up a complete single-node cluster: kubeadm init + Cilium CNI +
# removal of the control-plane taint so workloads can actually schedule.
#
# Re-runnable: every step is guarded, so `vagrant provision` repairs a partial
# build instead of failing on a half-configured node.
set -euo pipefail

NODE_IP=$1
POD_CIDR="192.168.56.0/24"        # pod IPs (nodes live on 192.168.57.0/24)
ARTIFACT_DIR=/vagrant/.artifacts  # synced folder — kubectl from the host
KUBECTL="kubectl --kubeconfig /etc/kubernetes/admin.conf"
export KUBECONFIG=/etc/kubernetes/admin.conf

# Empty = track whatever Cilium currently calls stable (same spirit as the
# `latest` flannel manifest this replaced). Set either to a version like
# "v1.17.4" / "v0.18.3" for a reproducible build.
CILIUM_VERSION="${CILIUM_VERSION:-}"
CILIUM_CLI_VERSION="${CILIUM_CLI_VERSION:-}"

# Replace kube-proxy with Cilium's eBPF implementation. Off by default: this is
# an *init-time* decision (kube-proxy is installed by `kubeadm init`, and the
# only way to not have it is to skip that phase), so flipping it on an existing
# cluster means rebuilding — see the guard further down.
KUBE_PROXY_REPLACEMENT="${KUBE_PROXY_REPLACEMENT:-false}"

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
    #
    # Cilium is told to honour this allocation (ipam.mode=kubernetes below);
    # left to itself it would ignore kubeadm entirely and hand out 10.0.0.0/8.
    - name: node-cidr-mask-size
      value: "24"
EOF

# --- control plane -----------------------------------------------------------
if [ ! -f /etc/kubernetes/admin.conf ]; then
  INIT_ARGS=(--config /tmp/kubeadm-config.yaml)
  if [ "${KUBE_PROXY_REPLACEMENT}" = true ]; then
    # Nothing to remove later this way; kube-proxy is simply never installed.
    INIT_ARGS+=(--skip-phases=addon/kube-proxy)
  fi
  kubeadm init "${INIT_ARGS[@]}"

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

# --- refuse to install on top of another CNI ---------------------------------
# Provisioning an existing flannel VM from this branch would otherwise leave two
# CNIs fighting over the same pods. Swapping a CNI in place also strands the old
# datapath (cni0/flannel.1 links, stale /etc/cni/net.d), so the honest fix is a
# rebuild rather than a half-migration.
if $KUBECTL -n kube-flannel get daemonset kube-flannel-ds >/dev/null 2>&1 \
   || [ -f /etc/cni/net.d/10-flannel.conflist ]; then
  echo "ERROR: this node already runs flannel." >&2
  echo "       Cilium will not be installed on top of it. Rebuild instead:" >&2
  echo "         vagrant destroy -f && vagrant up" >&2
  exit 1
fi

# The kube-proxy setting is baked in at init; a provision cannot change it.
if [ "${KUBE_PROXY_REPLACEMENT}" = true ] \
   && $KUBECTL -n kube-system get daemonset kube-proxy >/dev/null 2>&1; then
  echo "ERROR: KUBE_PROXY_REPLACEMENT=true, but this cluster was initialized" >&2
  echo "       with kube-proxy. That is decided by 'kubeadm init', so it needs" >&2
  echo "       a rebuild: vagrant destroy -f && vagrant up" >&2
  exit 1
fi

# --- Cilium CLI --------------------------------------------------------------
# One binary that installs the Helm chart, and afterwards gives you
# `cilium status` and `cilium connectivity test` for free.
if ! command -v cilium >/dev/null 2>&1; then
  [ -n "${CILIUM_CLI_VERSION}" ] || CILIUM_CLI_VERSION=$(curl -fsSL \
    https://raw.githubusercontent.com/cilium/cilium-cli/main/stable.txt)
  CLI_ARCH=amd64
  [ "$(uname -m)" = aarch64 ] && CLI_ARCH=arm64
  BASE="https://github.com/cilium/cilium-cli/releases/download/${CILIUM_CLI_VERSION}"
  curl -fsSL --remote-name-all \
    "${BASE}/cilium-linux-${CLI_ARCH}.tar.gz" \
    "${BASE}/cilium-linux-${CLI_ARCH}.tar.gz.sha256sum"
  sha256sum --check "cilium-linux-${CLI_ARCH}.tar.gz.sha256sum"
  tar -C /usr/local/bin -xzf "cilium-linux-${CLI_ARCH}.tar.gz"
  rm -f "cilium-linux-${CLI_ARCH}.tar.gz" "cilium-linux-${CLI_ARCH}.tar.gz.sha256sum"
else
  echo "cilium CLI already installed"
fi

# --- Cilium CNI --------------------------------------------------------------
if ! $KUBECTL -n kube-system get daemonset cilium >/dev/null 2>&1; then
  # Vagrant's first NIC is NAT (10.0.2.15) and unreachable from the host. Pin
  # Cilium to the host-only device so NodePort and the eBPF datapath attach
  # there — the same trap flannel needed --iface for. (The VXLAN endpoint
  # itself already comes out right: it follows the node's InternalIP, which
  # kubelet pins with --node-ip in common.sh.)
  IFACE=$(ip -o -4 addr show | awk -v ip="${NODE_IP}" '$4 ~ "^"ip"/" {print $2}')

  CILIUM_ARGS=(
    # Honour the /24 kubeadm allocated to this node instead of Cilium's own
    # 10.0.0.0/8 cluster pool, so pod IPs stay where the README says they are.
    --set ipam.mode=kubernetes
    # VXLAN overlay: works without touching host routing, like flannel did.
    --set routingMode=tunnel
    --set tunnelProtocol=vxlan
    --set devices="${IFACE}"
    # The default is 2 replicas with pod anti-affinity — on a single node the
    # second one sits Pending forever. This is the one Cilium value that a
    # one-machine cluster genuinely has to change.
    --set operator.replicas=1
    # Let the agents reach the API server directly rather than through a
    # Service VIP, which is what makes the kube-proxy-free mode below possible
    # and costs nothing when kube-proxy is present.
    --set k8sServiceHost="${NODE_IP}"
    --set k8sServicePort=6443
  )
  if [ "${KUBE_PROXY_REPLACEMENT}" = true ]; then
    CILIUM_ARGS+=(--set kubeProxyReplacement=true)
  fi
  [ -n "${CILIUM_VERSION}" ] && CILIUM_ARGS+=(--version "${CILIUM_VERSION}")

  cilium install "${CILIUM_ARGS[@]}"
else
  echo "cilium already installed"
fi

echo "waiting for Cilium to come up..."
cilium status --wait --wait-duration 5m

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
echo "single-node cluster ready (CNI: Cilium)."
echo "  from the VM:   vagrant ssh k8s -c 'kubectl get nodes'"
echo "  from the VM:   vagrant ssh k8s -c 'cilium status'"
echo "  from the host: kubectl --kubeconfig .artifacts/admin.conf get nodes"
