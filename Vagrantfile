# Single-node kubeadm cluster: one VM that is both control plane and worker.
# Node IP: 192.168.57.11 (host-only)  |  Pod IPs: 192.168.56.0/24 (Cilium)
#
# `vagrant up` does everything — there is no join step, because there is
# nothing to join. The one thing that makes a single-node cluster work is
# removing the control-plane taint so workloads can schedule on it; that
# happens in scripts/single-node.sh.
#
# This layout does NOT grow. The whole pod /24 is assigned to the one node
# (see node-cidr-mask-size in scripts/single-node.sh), and the pod CIDR is
# fixed at `kubeadm init`. To run more than one node, use the multi-node
# layout on `main` instead of adding to this.

NODE = { name: "k8s", ip: "192.168.57.11" }

# Drop kube-proxy and let Cilium do service load-balancing in eBPF instead.
# Decided at `kubeadm init` time, so changing it means `vagrant destroy` +
# `vagrant up`, not `vagrant provision`.
KUBE_PROXY_REPLACEMENT = false

Vagrant.configure("2") do |config|
  config.vm.box = "bento/ubuntu-22.04"

  config.vm.define NODE[:name] do |node|
    node.vm.hostname = NODE[:name]
    node.vm.network "private_network", ip: NODE[:ip]

    node.vm.provider "virtualbox" do |vb|
      vb.name   = "k8s-#{NODE[:name]}"
      # More RAM than the two-node layout gave each machine: this VM runs the
      # full control plane (etcd, apiserver, controller-manager, scheduler)
      # AND every workload, which on a multi-node cluster would be spread out.
      # Cilium's agent is heavier than flannel's, and 4 GB leaves comfortable
      # room for it alongside the control plane.
      vb.memory = 4096
      vb.cpus   = 2   # kubeadm preflight requires 2 CPUs on a control plane
    end

    node.vm.provision "shell", path: "scripts/common.sh",      args: [NODE[:ip]]
    node.vm.provision "shell", path: "scripts/single-node.sh", args: [NODE[:ip]],
      env: { "KUBE_PROXY_REPLACEMENT" => KUBE_PROXY_REPLACEMENT.to_s }
  end
end
