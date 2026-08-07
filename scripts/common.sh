#!/usr/bin/env bash
# Node prep: OS settings + containerd + kubeadm/kubelet/kubectl.
# Identical to the multi-node version except for the /etc/hosts entry — the
# prerequisites are per-machine and do not depend on cluster size.
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive

NODE_IP=$1
K8S_REPO_MINOR="v1.34"   # apt repo track; installs the latest 1.34.x

# --- name resolution ---------------------------------------------------------
# Only one entry: there are no peers to resolve. kubelet still wants the node's
# own name to resolve to its cluster address rather than to 127.0.1.1.
grep -q "${NODE_IP} k8s" /etc/hosts || echo "${NODE_IP} k8s" >> /etc/hosts

# --- swap off (kubelet requirement) ------------------------------------------
swapoff -a
sed -i '/^[^#].*[[:space:]]swap[[:space:]]/ s/^/#/' /etc/fstab

# --- kernel modules + sysctl for container networking ------------------------
cat <<EOF > /etc/modules-load.d/k8s.conf
overlay
br_netfilter
EOF
modprobe overlay
modprobe br_netfilter

cat <<EOF > /etc/sysctl.d/99-k8s.conf
net.bridge.bridge-nf-call-iptables  = 1
net.bridge.bridge-nf-call-ip6tables = 1
net.ipv4.ip_forward                 = 1
EOF
sysctl --system >/dev/null

# --- containerd (Ubuntu package) with systemd cgroups ------------------------
apt-get update -q
apt-get install -yq containerd apt-transport-https ca-certificates curl gpg

mkdir -p /etc/containerd
containerd config default \
  | sed -e 's/SystemdCgroup = false/SystemdCgroup = true/' \
        -e 's|sandbox_image = ".*"|sandbox_image = "registry.k8s.io/pause:3.10"|' \
  > /etc/containerd/config.toml
systemctl enable containerd
systemctl restart containerd

# --- kubeadm / kubelet / kubectl from pkgs.k8s.io ----------------------------
mkdir -p /etc/apt/keyrings
rm -f /etc/apt/keyrings/kubernetes.gpg
curl -fsSL "https://pkgs.k8s.io/core:/stable:/${K8S_REPO_MINOR}/deb/Release.key" \
  | gpg --dearmor -o /etc/apt/keyrings/kubernetes.gpg
echo "deb [signed-by=/etc/apt/keyrings/kubernetes.gpg] https://pkgs.k8s.io/core:/stable:/${K8S_REPO_MINOR}/deb/ /" \
  > /etc/apt/sources.list.d/kubernetes.list

apt-get update -q
apt-get install -yq kubelet kubeadm kubectl
apt-mark hold kubelet kubeadm kubectl

# Vagrant's first NIC is NAT (10.0.2.15) and is not reachable from the host.
# Pin kubelet to the host-only address so the node registers under an IP that
# the API server certificate covers and that `kubectl` from the host can reach.
echo "KUBELET_EXTRA_ARGS=--node-ip=${NODE_IP}" > /etc/default/kubelet
systemctl enable kubelet
