# 1 master + 1 worker kubeadm cluster, 2GB RAM each.
# Node IPs:  192.168.57.0/24 (host-only)  |  Pod IPs: 192.168.56.0/24 (flannel)
# `vagrant up` provisions machines in order; master1 initializes the cluster
# and shares join commands with the others through the synced folder (.join/).
#
# To grow the cluster later, add entries here (the pod network fits 4 nodes):
#   { name: "master2", ip: "192.168.57.12", script: "master-join" },
#   { name: "worker2", ip: "192.168.57.22", script: "worker-join" },

NODES = [
  { name: "master1", ip: "192.168.57.11", script: "master-init" },
  { name: "worker1", ip: "192.168.57.21", script: "worker-join" },
]

Vagrant.configure("2") do |config|
  config.vm.box = "bento/ubuntu-22.04"

  NODES.each do |n|
    config.vm.define n[:name] do |node|
      node.vm.hostname = n[:name]
      node.vm.network "private_network", ip: n[:ip]

      node.vm.provider "virtualbox" do |vb|
        vb.name   = "k8s-#{n[:name]}"
        vb.memory = 2048
        vb.cpus   = 2   # kubeadm preflight requires 2 CPUs on control planes
      end

      node.vm.provision "shell", path: "scripts/common.sh",          args: [n[:ip]]
      node.vm.provision "shell", path: "scripts/#{n[:script]}.sh",   args: [n[:ip]]
    end
  end
end
