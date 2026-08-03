#!/usr/bin/env bash
# Runs on every node: OS prep + containerd + kubeadm/kubelet/kubectl.
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive

NODE_IP=$1
K8S_REPO_MINOR="v1.34"   # apt repo track; installs the latest 1.34.x

# --- name resolution between nodes -------------------------------------------
grep -q "192.168.57.11 master1" /etc/hosts || cat <<'EOF' >> /etc/hosts
192.168.57.11 master1
192.168.57.21 worker1
EOF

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

# Vagrant's first NIC is NAT and has 10.0.2.15 on EVERY VM — pin kubelet to
# the host-only address so nodes get unique, routable IPs.
echo "KUBELET_EXTRA_ARGS=--node-ip=${NODE_IP}" > /etc/default/kubelet
systemctl enable kubelet
