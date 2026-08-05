# vagrant-lab — 1 master + 1 worker kubeadm cluster

Two Ubuntu 22.04 VMs (2 GB RAM / 2 vCPU each), plain kubeadm, flannel CNI,
public registries. One command brings up the whole cluster.

A step-by-step account of how this cluster was actually built (including the
one failure hit along the way) is in [SETUP-STEPS.md](SETUP-STEPS.md).

For the same flow on **real hardware in an airgapped network**, with all
artifacts served from an internal Nexus, see [`ansible/`](ansible/) — same
skeleton, no Vagrant, no Kubespray.

| node    | IP            | role                              |
|---------|---------------|-----------------------------------|
| master1 | 192.168.57.11 | control plane (runs kubeadm init) |
| worker1 | 192.168.57.21 | worker                            |

**Pod network: `192.168.56.0/24`** (per requirement), split into a /26 block
per node (max 4 nodes, 62 pod IPs each). Because pods own that subnet, the
node IPs live on `192.168.57.0/24` — nodes and pods cannot share a subnet.

To grow the cluster later, add node entries in the `Vagrantfile` (`master2`
joins via `master-join.sh`, extra workers via `worker-join.sh`) and run
`vagrant up <name>`.

## Prerequisites

- VirtualBox + Vagrant
- ~4 GB free RAM

## Usage

```
vagrant up
```

Machines provision in order: master1 initializes the cluster and writes join
commands into `.join/` (the synced folder); the other nodes consume them.

Verify (takes a minute or two after `up` for everything to be Ready):

```
vagrant ssh master1 -c "kubectl get nodes -o wide"
vagrant ssh master1 -c "kubectl get pods -A"
```

Quick pod-network test:

```
vagrant ssh master1 -c "kubectl create deployment ping --image=busybox --replicas=2 -- sleep infinity"
vagrant ssh master1 -c "kubectl get pods -o wide"   # note the 192.168.56.x IPs
```

kubectl from the host (after first `up`):

```
kubectl --kubeconfig .join/admin.conf get nodes
```

Teardown:

```
vagrant destroy -f
```

Then delete `.join/` (it holds a join token + certificate key).

## Design notes / simplifications

- **No VIP**: `controlPlaneEndpoint` is master1's IP. That still lets extra
  control planes join later (the join flow is HA-shaped even with one master).
  For a floating VIP, see the kube-vip template in `../new/templates/`.
- **Why `--node-ip` and `--iface`**: Vagrant's first NIC is NAT with the same
  `10.0.2.15` on every VM. kubelet is pinned to the host-only IP
  (`/etc/default/kubelet`) and flannel to the host-only interface, otherwise
  all nodes advertise identical addresses.
- Kubernetes comes from the `pkgs.k8s.io` v1.34 apt repo (same minor as the
  baremetal fleet); containerd is the Ubuntu distro package. Flannel is
  `latest` — pin the URL in `scripts/master-init.sh` if you need
  reproducibility.
