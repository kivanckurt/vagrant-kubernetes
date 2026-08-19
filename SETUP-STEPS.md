# Setup steps — from scratch to the two-node cluster

> **Note:** this is the build log of the original **two-node, flannel** cluster,
> kept as written. On this branch, sections 1–4 and 7 still describe what
> happens *except* for the CNI — step 4.4 is now a `cilium install` rather than
> a patched flannel manifest. Section 5 (the worker join) does not apply, and
> the `upload-certs` failure in section 6 cannot occur, because nothing joins.
> See [README.md](README.md) for the single-node Cilium layout.

What was done, in order, to go from an empty Windows machine to the working
1 master + 1 worker kubeadm cluster (2026-08-03/04).

## 1. Host machine (Windows)

- Installed Vagrant 2.4.9 and VirtualBox 7.2.14 (the first attempt failed
  because VirtualBox wasn't actually installed — Vagrant had no provider to
  create VMs with).
- Wrote the `vagrant-lab/` folder: one `Vagrantfile` defining both VMs, and
  three provisioning scripts under `scripts/`. Everything else flows from
  `vagrant up` — there are no manual steps inside the VMs.

## 2. VM creation (`Vagrantfile`)

`vagrant up` downloaded the `bento/ubuntu-22.04` box (~700 MB, one time) and
created two VirtualBox VMs, each 2 GB RAM / 2 vCPU:

- **master1** — 192.168.57.11, **worker1** — 192.168.57.21, on a host-only
  network. (Node IPs are on 192.168.57.x because pods own 192.168.56.0/24 —
  a subnet can't serve both.)
- Every Vagrant VM also has a NAT adapter with the **same** IP (10.0.2.15) —
  this matters twice below.

## 3. Common setup, both nodes (`common.sh`)

This is the manual node prep that kind/k3s would otherwise hide from you:

1. `/etc/hosts` entries so nodes resolve each other by name.
2. Swap off (+ fstab edit) — kubelet requires it.
3. Kernel prerequisites: `overlay` and `br_netfilter` modules, plus sysctls
   (`ip_forward`, `bridge-nf-call-iptables`) so pod traffic can be routed and
   filtered.
4. containerd installed from Ubuntu's repo; its config regenerated with
   `SystemdCgroup = true` (must match kubelet's cgroup driver).
5. kubeadm / kubelet / kubectl installed from the public `pkgs.k8s.io` v1.34
   apt repo, then `apt-mark hold` so upgrades don't drift.
6. kubelet pinned to the host-only IP with `--node-ip` — otherwise both nodes
   would advertise the identical NAT address 10.0.2.15.

## 4. Control plane (`master-init.sh`, master1 only)

1. Wrote a small kubeadm config: advertise address 192.168.57.11,
   `controlPlaneEndpoint` = master1:6443, `podSubnet: 192.168.56.0/24`, and
   `node-cidr-mask-size: 26` so the /24 splits into per-node /26 blocks.
2. `kubeadm init` with that config — this pulls the control-plane images
   (etcd, apiserver, controller-manager, scheduler, coredns) from public
   registries and starts the cluster.
3. Copied `admin.conf` as the kubeconfig for root and the vagrant user.
4. Installed flannel as the CNI: downloaded the official manifest, patched its
   network to `192.168.56.0/24` and added `--iface=<host-only interface>`
   (again dodging the NAT adapter), applied it.
5. Generated join material into `.join/` in the Vagrant synced folder — a
   worker join command (`kubeadm token create --print-join-command`), a
   control-plane join command with a certificate key, and a copy of
   `admin.conf` for host-side kubectl.

## 5. Worker (`worker-join.sh`, worker1)

Read `.join/worker.sh` and executed it — a plain
`kubeadm join 192.168.57.11:6443 --token ... --discovery-token-ca-cert-hash ...`
— then labeled itself `node-role.kubernetes.io/worker` using the shared admin
kubeconfig. The synced folder is the whole "orchestration": master1 writes,
later nodes read, no SSH between VMs needed.

## 6. The one failure and fix

The first run died after `kubeadm init`: `kubeadm init phase upload-certs` was
called without `--config`, so it auto-detected the NAT address 10.0.2.15,
which the API server cert doesn't cover. Fixed by passing the config file (the
old `6-init-cluster.sh` did this correctly), made the script re-runnable, then
`vagrant provision master1` + `vagrant up worker1` completed the build without
recreating anything.

## 7. Verification

Both nodes `Ready`; deployed 2 busybox pods (landed on worker1 with pod IPs
192.168.56.66/.67); pinged from a worker1 pod to a CoreDNS pod on master1
(192.168.56.2) across the VXLAN — 0% loss; resolved
`kubernetes.default.svc.cluster.local` through cluster DNS; deleted the test
deployment.

---

So conceptually: **VMs → node prep → container runtime → kubeadm init on one
node → CNI → token-based join for everyone else** — the same skeleton as the
baremetal runbook, minus the private-registry, kube-vip, and cert-trust
machinery that public access made unnecessary.
