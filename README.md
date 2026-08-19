# vagrant-lab — single-node kubeadm cluster

One Ubuntu 22.04 VM (4 GB RAM / 2 vCPU) that is both control plane and worker.
Plain kubeadm, **Cilium** CNI (eBPF), public registries. One command brings
it up.

| node | IP            | role                          |
|------|---------------|-------------------------------|
| k8s  | 192.168.57.11 | control plane **and** worker  |

**Pod network: `192.168.56.0/24`**, assigned entirely to this one node —
254 pod IPs. Because pods own that subnet, the node IP lives on
`192.168.57.0/24`; nodes and pods cannot share a subnet.

For the same layout with flannel instead, see the `claude/single-node-cluster`
branch. For the multi-node version (1 master + 1 worker, with join tokens and
room to grow), see the `main` branch. Its build log, including the one failure hit
along the way, is in [SETUP-STEPS.md](SETUP-STEPS.md) and still applies to
everything here except the join step.

## Cilium instead of flannel

Cilium replaces flannel wholesale — there is no flannel manifest, no `cni0` /
`flannel.1`, no VXLAN daemon in userspace. `scripts/single-node.sh` downloads
the Cilium CLI and runs `cilium install`, which is a Helm install underneath;
every `--set` in that script is an ordinary Helm value from the Cilium chart.

Four values are not defaults, and each is here for a reason:

| value | why |
|---|---|
| `ipam.mode=kubernetes` | Cilium's default IPAM ignores kubeadm and hands out `10.0.0.0/8`. This makes it honour the `192.168.56.0/24` that `podSubnet` + `node-cidr-mask-size` allocated, so pod IPs stay where this README says. |
| `operator.replicas=1` | The default is 2 replicas with pod anti-affinity, so on one node the second sits `Pending` forever. **This is the one value a single-node cluster genuinely must change.** |
| `devices=<host-only NIC>` | Vagrant's first NIC is NAT (`10.0.2.15`) and unreachable from the host. Pins the eBPF datapath and NodePort to the host-only interface — the same trap flannel needed `--iface` for. |
| `routingMode=tunnel`, `tunnelProtocol=vxlan` | Explicitly the same overlay flannel used, so nothing depends on host routing. |

`k8sServiceHost` / `k8sServicePort` are also set, pointing the agents straight
at the API server rather than through a Service VIP. It costs nothing here and
is what makes the kube-proxy-free mode below possible.

### Optional: drop kube-proxy

Cilium can do service load-balancing in eBPF and replace kube-proxy entirely.
Set it in the `Vagrantfile`:

```ruby
KUBE_PROXY_REPLACEMENT = true
```

This is an **init-time** decision — kube-proxy is installed by `kubeadm init`,
and the only way not to have it is `--skip-phases=addon/kube-proxy`. So it must
be chosen before the first `vagrant up`; flipping it later needs
`vagrant destroy -f && vagrant up`. The script checks and fails with that
message rather than producing a half-migrated cluster.

### Swapping CNI on a cluster that is already up

You can't, usefully. A running cluster keeps the old CNI's interfaces and
`/etc/cni/net.d` entries, and pods keep their old IPs until they are recreated.
`scripts/single-node.sh` refuses to install Cilium on a node where flannel is
present and tells you to rebuild:

```
vagrant destroy -f && vagrant up
```

## What makes a single node different

Two things, and only two:

1. **The control-plane taint has to go.** kubeadm taints control planes
   `NoSchedule`, which is right when workers exist to take the load. Here there
   is nowhere else for a pod to go, so without removing it everything you
   deploy sits `Pending` forever. `scripts/single-node.sh` removes it.
2. **There is no join step.** No tokens, no certificate keys, no `.join/`
   folder to share between machines — which is most of the moving parts in the
   multi-node layout, and all of its expiry problems.

Everything else — swap off, kernel modules, sysctls, containerd with systemd
cgroups, the pinned `--node-ip` — is per-machine prep that does not depend on
cluster size, and is unchanged from the multi-node version.

## Prerequisites

- VirtualBox + Vagrant
- ~4 GB free RAM

## Usage

```
vagrant up
```

That is the whole build. Verify (allow a minute or two after `up` for
everything to settle):

```
vagrant ssh k8s -c "kubectl get nodes -o wide"
vagrant ssh k8s -c "kubectl get pods -A"
```

The node should report `Ready` with roles `control-plane,worker`.

Cilium's own status and a full datapath test (the connectivity test creates
its own namespace and takes several minutes — it is thorough, not quick):

```
vagrant ssh k8s -c "cilium status --wait"
vagrant ssh k8s -c "cilium connectivity test"
```

kubectl from the host:

```
kubectl --kubeconfig .artifacts/admin.conf get nodes
```

Quick check that pods actually schedule — this is the thing that fails on a
single node if the taint is still in place:

```
vagrant ssh k8s -c "kubectl create deployment ping --image=busybox --replicas=2 -- sleep infinity"
vagrant ssh k8s -c "kubectl get pods -o wide"   # Running, with 192.168.56.x IPs
```

If those pods sit `Pending`, check
`kubectl describe node k8s | grep -i taint`.

Re-running is safe:

```
vagrant provision        # repairs a partial build; skips what is already done
```

Teardown:

```
vagrant destroy -f
```

Then delete `.artifacts/` — it holds a cluster-admin kubeconfig.

## Design notes / simplifications

- **This layout does not grow.** The whole pod `/24` is assigned to the single
  node (`node-cidr-mask-size: 24`), so there is no second block to hand out.
  The pod CIDR is fixed at `kubeadm init`, so adding a node means rebuilding —
  use the multi-node layout on `main` instead.
- **`controlPlaneEndpoint` is set anyway**, to the node's own IP. It costs one
  line, is also fixed at init time, and leaves the door open for a second
  control plane if the pod CIDR is ever widened.
- **Not highly available, by construction.** One node means one etcd and one
  API server. That is the point of this layout, not an oversight — but do not
  grow it to *two* control planes, which is strictly worse: a 2-member etcd
  needs both members for quorum.
- **Why `--node-ip` and `devices`**: Vagrant's first NIC is NAT (`10.0.2.15`)
  and unreachable from the host. kubelet is pinned to the host-only address
  (`/etc/default/kubelet`) and Cilium to the host-only interface, so the node
  registers under an address the API server certificate covers and the host can
  reach. Cilium's VXLAN endpoint needs no separate setting — it follows the
  node's `InternalIP`, which `--node-ip` already fixed.
- **Hubble is off.** `cilium install --set hubble.relay.enabled=true --set
  hubble.ui.enabled=true` turns on flow visibility and the UI if you want it;
  it is left out here to keep the default build lean.
- Kubernetes comes from the `pkgs.k8s.io` v1.34 apt repo; containerd is the
  Ubuntu distro package. Cilium and its CLI track whatever upstream currently
  calls stable — set `CILIUM_VERSION` / `CILIUM_CLI_VERSION` in
  `scripts/single-node.sh` if you need a reproducible build.

## Layout

```
Vagrantfile              one VM, 4 GB / 2 vCPU
scripts/common.sh        node prep: swap, modules, sysctl, containerd, kube pkgs
scripts/single-node.sh   kubeadm init + Cilium + remove the control-plane taint
```
