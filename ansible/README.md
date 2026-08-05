# Baremetal kubeadm cluster — Ansible

The same flow as the Vagrant lab in the repo root — node prep → containerd →
`kubeadm init` → CNI → token join — rebuilt for real hardware in an airgapped
network, with every artifact served from an internal Nexus.

No Kubespray. `ansible.builtin` modules only, so there is nothing to install
from Ansible Galaxy and no `requirements.yml` — which matters when the control
machine has no internet either.

## What is different from the bash version

| | Vagrant + bash | this |
|---|---|---|
| join credentials | written to `.join/` in a synced folder and left on disk | registered in memory on the bootstrap node, passed as a variable, never written down |
| `admin.conf` | copied to the synced folder, readable by every VM and the host | stays on control planes; one copy fetched to the operator's machine at `0600` |
| node list | `NODES` array in the `Vagrantfile` | `inventory/hosts.yml` |
| `/etc/hosts` | two-line heredoc, guarded by a grep that never fires again | generated from the inventory on every run |
| flannel manifest | `curl` from GitHub, then two `sed` edits | rendered from a template, nothing fetched |
| flannel interface | one name detected on master1, applied cluster-wide | `--iface-can-reach`, resolved per node |
| re-running | hand-rolled `[ -f ... ] && exit 0` guards per script | idempotent by construction; `--check --diff` shows a dry run |
| package versions | whatever apt resolves that day | pinned and held |

The interface change is worth calling out. The bash version ran
`ip -o -4 addr show | awk ...` on master1 and baked that single name into the
DaemonSet for the whole cluster. Identical VMs made that safe. Real servers do
not cooperate — one box has `eno1`, the next `enp3s0f0`, a third `bond0` — and
the mismatched nodes come up with flannel bound to the wrong NIC, which
presents as pods that schedule fine and then silently cannot talk across nodes.
`--iface-can-reach` lets each node resolve its own interface by reachability.

## Prerequisites

**Control machine** — `ansible-core` (2.15+), SSH reachability to every node,
and an account with passwordless `sudo`. No internet needed.

**Nodes** — Ubuntu 22.04, Python 3 present (Ansible needs it; a minimal image
may not have it, in which case bootstrap with
`ansible -m raw -a 'apt-get install -y python3'`), and a unique
`/sys/class/dmi/id/product_uuid` per machine. That last one bites when servers
are imaged from one golden template; the playbook checks it and fails early
rather than letting you discover it as nodes overwriting each other later.

## Nexus repositories you need

Create these before the first run. Every URL is configurable in
`inventory/group_vars/all.yml` under `nexus:`.

| Nexus repo type | proxies | used for |
|---|---|---|
| apt (proxy) | `archive.ubuntu.com` | base OS packages, containerd, chrony |
| apt (proxy) | `security.ubuntu.com` | security updates |
| apt (proxy) | `https://pkgs.k8s.io/core:/stable:/v1.34/deb/` | kubeadm, kubelet, kubectl |
| docker (proxy) | `registry.k8s.io` | control-plane images, pause |
| docker (proxy) | `ghcr.io` | flannel |
| docker (proxy) | `docker.io` | anything you deploy later |
| raw (hosted) | — | optional: signing keys, curated manifests |

`pkgs.k8s.io` publishes a **separate repository per minor version**, so the URL
contains `v1.34`. Upgrading to 1.35 later means creating another Nexus proxy,
not editing this one.

### Two ways to serve images

Docker proxies get exposed either on their own port or under a repository path,
and containerd needs to be told which:

- **own port** (`https://nexus:8082`) — leave `override_path` unset
- **repository path** (`https://nexus/repository/docker-registry-k8s`) — set
  `override_path: true`

Getting this wrong is the single most common Nexus mirror failure: containerd
appends the image path to the repository path and every pull returns 404.

Images are redirected with containerd's mirror mechanism
(`/etc/containerd/certs.d/<host>/hosts.toml`) rather than by rewriting image
names, so upstream manifests apply unmodified and nothing has to be undone if
the cluster ever regains internet access. If instead you push retagged images
into a *hosted* Nexus repo, set `kubeadm_image_repository`, `pause_image` and
`flannel_image` to the Nexus paths and leave `registry_mirrors` empty.

### Internal CA

Airgapped Nexus almost always presents a private certificate. Point
`nexus.ca_cert_src` at the PEM on your control machine; it is installed into
the system trust store before anything tries to use it. Without it, apt,
containerd and `get_url` all fail with unhelpful TLS errors.

## Before the first run

Two settings are effectively permanent — both are fixed at `kubeadm init` and
changing them later means rebuilding the cluster:

- **`pod_subnet`** — defaults to `10.244.0.0/16`. The Vagrant lab used a `/24`
  because the exercise required it, which capped it at four nodes.
- **`control_plane_endpoint`** — make this a VIP (kube-vip, keepalived) or a
  DNS name in front of all control planes. If you point it at one node's IP,
  that node becomes a single point of failure no matter how many control
  planes you run.

Also note that a two-member etcd is *less* available than one: quorum is 2, so
either failure stops the cluster. Run one control plane or three, never two.

## Usage

```bash
ansible-playbook site.yml                    # build or converge everything
ansible-playbook site.yml --check --diff     # dry run — show what would change
ansible-playbook site.yml --tags prep        # node prep only
ansible-playbook site.yml --limit worker7    # add one node to a live cluster
```

`--check --diff` is worth using on machines that already have a history. The
old scripts assumed a pristine box; these converge whatever they find, and
check mode lets you see the delta before committing to it.

Verify:

```bash
export KUBECONFIG=./.artifacts/admin.conf
kubectl get nodes -o wide
kubectl -n kube-flannel get pods -o wide
```

## Adding nodes

Add the host to `inventory/hosts.yml` with its `node_ip`, then:

```bash
ansible-playbook site.yml
```

Existing nodes are left alone — their guards are already satisfied — and the
new one is prepped and joined. Every other node's `/etc/hosts` picks up the new
entry on the same run. `--limit <newhost>` narrows the run, but note that the
`/etc/hosts` refresh on the *other* nodes then waits until the next full run.

Join tokens are minted per run and only when something actually needs to join,
so a converged cluster creates no credentials at all. This also sidesteps the
expiry problem that made the bash flow fragile: the bootstrap token lasts 24h
and the certificate key only 2h, so `vagrant up master2` a day later would fail
until you re-ran `vagrant provision master1`.

## Idempotency

Every role converges rather than executes. What that rests on:

- `kubeadm init` is guarded on `/etc/kubernetes/admin.conf`; both joins on
  `/etc/kubernetes/kubelet.conf`.
- containerd's `config.toml` is regenerated from `containerd config default`
  and patched, so it tracks whatever defaults the installed version has instead
  of a template that drifts. The CRI plugin path differs between containerd 1.x
  and 2.x and is detected, not assumed.
- `kubectl apply` output decides whether the CNI task reports a change —
  `unchanged` means no change.
- The swap/fstab edit uses a negative lookahead, so re-runs do not stack
  comment markers.
- Node labelling checks the current label before writing.

The one deliberate exception: `kubeadm token create` and
`kubeadm init phase upload-certs` report `changed` when they run, because they
genuinely mutate cluster state. They only run when a node is actually pending.

## Security notes

`admin.conf` is cluster-admin. One copy is fetched to
`ansible/.artifacts/admin.conf` (gitignored, mode `0600`) so you can run
kubectl from outside; nothing else leaves the control planes. Workers never
receive it — the bash version put it on every worker via the synced folder just
to run one `kubectl label`, which this does by delegating to a control plane
instead.

Tasks handling the certificate key and join commands are marked `no_log`. If
you set `nexus.username`/`nexus.password`, keep them in Ansible Vault rather
than in `all.yml`.

## Troubleshooting an airgapped build

Most failures are the mirror, and they surface as image pulls. Check from a
node:

```bash
crictl pull registry.k8s.io/pause:3.10        # exercises the mirror redirect
journalctl -u containerd -n 50
cat /etc/containerd/certs.d/registry.k8s.io/hosts.toml
```

- **404 on every pull** — missing `override_path: true` for a path-served repo.
- **TLS / x509 errors** — the internal CA is not in the trust store; set
  `nexus.ca_cert_src`. containerd only reads the bundle at start, so it must be
  restarted after the CA lands (the role does this).
- **`kubeadm init` hangs at preflight** — usually DNS or a route to the
  internet timing out. Control-plane images are pre-pulled as a separate step
  precisely so this fails loudly instead.
- **apt cannot find `kubelet=<version>`** — the pinned version is not in the
  Nexus proxy; check with `apt-cache madison kubelet`.

## Layout

```
site.yml                     play order: prep -> init -> CNI -> joins
inventory/hosts.yml          the node list (was the Vagrantfile NODES array)
inventory/group_vars/all.yml versions, CIDRs, and all Nexus/airgap settings
roles/
  mirror_trust               internal CA + Nexus apt sources
  node_prep                  hostname, hosts, swap, modules, sysctl, time, firewall
  containerd                 runtime + registry mirrors
  kube_binaries              kubeadm/kubelet/kubectl, pinned and held
  control_plane_init         kubeadm init (bootstrap node only)
  cni_flannel                flannel, rendered from template
  join_credentials           mints token + cert key on demand
  control_plane_join         kubeadm join --control-plane
  worker_join                kubeadm join + worker label
  admin_kubeconfig           places admin.conf for root and the login user
```
