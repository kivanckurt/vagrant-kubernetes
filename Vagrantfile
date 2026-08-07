# Single-node kubeadm cluster: one VM that is both control plane and worker.
# Node IP: 192.168.57.11 (host-only)  |  Pod IPs: 192.168.56.0/24 (flannel)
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
      vb.memory = 4096
      vb.cpus   = 2   # kubeadm preflight requires 2 CPUs on a control plane
    end

    node.vm.provision "shell", path: "scripts/common.sh",      args: [NODE[:ip]]
    node.vm.provision "shell", path: "scripts/single-node.sh", args: [NODE[:ip]]
  end
end
