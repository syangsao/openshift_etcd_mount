# openshift_etcd_mount

Automates the OpenShift Container Platform **4.22** procedure to *move etcd to a
dedicated disk*, fixing or pre-empting etcd performance problems caused by shared
I/O on control-plane nodes.

Source: Red Hat etcd guide —
[«Move etcd to a different disk»](https://docs.redhat.com/en/documentation/openshift_container_platform/4.22/html/etcd/index)
(Chapter 3.6).

---

## Key finding: this does **not** require an etcd restore

Moving etcd to a different disk does **not** restore the etcd database from a
snapshot. The procedure migrates the **live** etcd data in place with `rsync`
(see `sync-var-lib-etcd-to-etcd.service` below). There is no
`cluster-restore.sh` / `etcdctl snapshot restore` anywhere in the flow.

> **You still need an etcd backup first.** It is a hard prerequisite for rollback
> safety — but the move itself is a data migration, not a restore.

---

## Prerequisites

- An **etcd backup** of the cluster (required, for rollback).
- The target disk **already attached** and detected on the control-plane node(s)
  (`lsblk` shows it). This script assumes that.
- `oc` CLI installed and logged in with `cluster-admin` (only needed to apply).
- ⚠️ **Not supported** when using *control plane machine sets*.

---

## Quick start

```bash
# SCSI / SATA disk:
./etcd-move-to-disk.sh -d '/dev/sd*'

# a specific device:
./etcd-move-to-disk.sh -d /dev/sdb

# NVMe:
./etcd-move-to-disk.sh -d '/dev/nvme*[0-9]*n*'

# generate the YAML without applying:
./etcd-move-to-disk.sh -d /dev/sdb --no-apply

# preview the YAML:
./etcd-move-to-disk.sh -d /dev/sdb --dry-run

# apply, watch the rollout to completion, then print mount + etcd endpoint status:
./etcd-move-to-disk.sh -d /dev/sdb --wait
```

The script renders a `MachineConfig` (`etcd-mc.yml` by default) and, unless
`--no-apply` / `--dry-run` is set, applies it with `oc create -f`.

---

## Procedure at a glance

End-to-end flow: the admin-side steps, the MCO rollout, and the per-node boot sequence.

```mermaid
flowchart TD
    subgraph ADMIN["Admin side (once)"]
        A["Take etcd backup (prerequisite)"] --> B["Target disk already attached,<br/>detected with lsblk"]
        B --> C["Run etcd-move-to-disk.sh -d '/dev/sd*'"]
        C --> D["Render MachineConfig:<br/>finder script + 4 systemd units"]
        D --> E["oc create -f etcd-mc.yml"]
    end

    E --> R["MachineConfig Operator rolls the config<br/>out to every node in the pool"]

    subgraph NODE["On each node (systemd boot order)"]
        R --> F["find-secondary-device.service"]
        F --> G{"Device with no filesystem<br/>signature? (blkid exit 2)"}
        G -->|yes| H["mkfs.xfs -L var-lib-etcd<br/>+ touch /etc/var-lib-etcd-mount"]
        G -->|"no: exit 77"| X["no secondary device found<br/>(systemd retries the unit)"]
        H --> M["var-lib-etcd.mount:<br/>/dev/disk/by-label/var-lib-etcd<br/>mounted at /var/lib/etcd"]
        M --> S{"New mount empty?<br/>! -d /var/lib/etcd/member"}
        S -->|yes| T["rsync live etcd data from the root<br/>filesystem onto the new mount"]
        S -->|no| U["skip rsync (data already present)"]
        T --> RC["restorecon -R /var/lib/etcd<br/>(SELinux contexts)"]
        U --> RC
        RC --> CRI["crio.service starts etcd<br/>on the dedicated disk"]
    end

    CRI --> V["Verify the mount:<br/>oc debug node/NODE --<br/>grep -w /var/lib/etcd /proc/mounts"]
```

---

## What the MachineConfig installs

On every node in the pool, four systemd units are added:

| Unit | Purpose |
|------|---------|
| `find-secondary-device.service` | Runs `/etc/find-secondary-device`, which scans the device glob, picks the first device with **no filesystem signature** (`blkid` exit `2`), formats it `xfs` with label `var-lib-etcd`, and drops a `/etc/var-lib-etcd-mount` marker so it only runs once. |
| `var-lib-etcd.mount` | Mounts `/dev/disk/by-label/var-lib-etcd` at `/var/lib/etcd`. |
| `sync-var-lib-etcd-to-etcd.service` | If the new mount is empty (`! -d /var/lib/etcd/member`), `rsync`s the existing etcd data from `/sysroot/ostree/deploy/rhcos/var/lib/etcd/` onto it and sets SELinux contexts. |
| `restorecon-var-lib-etcd.service` | Restores recursive SELinux security contexts on `/var/lib/etcd`. |

The finder script only formats an **empty** device, so it will not clobber a disk
that already holds data.

---

## Caveats

- **Not supported with control plane machine sets.**
- Only these device types are supported by the finder: `/dev/sd*`, `/dev/vd*`,
  `/dev/nvme*[0-9]*n*`.
- It moves only the etcd data directory; it does **not** relocate `/var/` or other
  parts of the root filesystem.
- Applying the MachineConfig triggers a node rollout; expect control-plane nodes
  to reload/reboot as the MCO rolls it out.

---

## Verification

After the rollout completes, confirm the mount on a node:

```bash
# Inside an `oc debug` pod the host filesystem appears under `/host`, and
# `grep -w` will not match `/host/var/lib/etcd` — use findmnt (or plain grep):
oc debug node/<node_name> --as-root -q -- sh -c \
  "findmnt -rn -o SOURCE,TARGET,FSTYPE /host/var/lib/etcd"
# expected: /dev/sdb  /host/var/lib/etcd  xfs
```

---

## Test results: leia cluster (2026-12-08)

The procedure above was executed end-to-end on the **leia** test cluster
(OCP 4.22.8, 3 masters): a raw 100 G `/dev/sdb` attached to every master, then
`./etcd-move-to-disk.sh -d /dev/sdb`. All three masters rolling-rebooted onto
the new config (~60 min total; API and etcd quorum held throughout). Every
master ended with `/var/lib/etcd` mounted from its own XFS-formatted `sdb`
(label `var-lib-etcd`), live data rsync'd over, all four systemd units active,
and etcd healthy: 3/3 members started, consistent raft index across endpoints,
34/34 cluster operators available.

Full timeline, per-node verification tables, observed output, and gotchas:
[LEIA-DISK-MOVE-TEST-RESULTS.md](LEIA-DISK-MOVE-TEST-RESULTS.md)

---

## Files

- `etcd-move-to-disk.sh` — the automation script (renders + applies the MachineConfig).
- `etcd-mc.yml` — generated output (git-ignored).
- `LEIA-DISK-MOVE-TEST-RESULTS.md` — detailed results of the verified leia cluster run (2026-12-08).