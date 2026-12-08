# etcd Disk Migration Test Results — leia Cluster

**Verdict: PASS** — the OCP 4.22 «Move etcd to a different disk» procedure
(Red Hat etcd guide, Chapter 3.6), automated by `etcd-move-to-disk.sh`
(commit `8076f4a`), was executed end-to-end on the leia test cluster with
`/dev/sdb` as the dedicated etcd disk on all three control plane nodes.
Every master ended with `/var/lib/etcd` served from its own XFS-formatted
`sdb`, live etcd data migrated by rsync, and the cluster fully healthy.

- **Date:** 2026-12-08 (all times UTC)
- **Cluster:** leia — OpenShift 4.22.8, kube context `admin`, RHCOS 9.8.20260727-0 (Plow), v1.35.6
- **Topology:** 3 masters (`leia-jnjbs-master-0/1/2`) + 5 workers; worker pool untouched
- **Method:** MachineConfig `98-var-lib-etcd` applied to the **master** pool via
  `./etcd-move-to-disk.sh -d /dev/sdb` (finder script + 4 systemd units per node)

---

## Environment & Preconditions

### Disks attached (surveyed before the change)

| Master | Second disk | State at survey |
|--------|-------------|-----------------|
| leia-jnjbs-master-0 | `sdb` 100G | raw — no partition table, `blkid` exit 2 (no signature) |
| leia-jnjbs-master-1 | `sdb` 100G | attached for this test; same raw state verified |
| leia-jnjbs-master-2 | `sdb` 100G | attached for this test; same raw state verified |

Pre-change etcd data sizes on the root filesystem: master-0 **431M**,
master-1 **435M**, master-2 **464M**. Root-volume usage varied (master-1 was
at **84%** — this migration also relieves that pressure).

Raw-state verification (per node, via `oc debug`):

```
NAME  SIZE TYPE FSTYPE LABEL MOUNTPOINTS
sdb   100G disk
blkid_exit=2        # no filesystem/partition signature -> safe to format
```

### Etcd backup taken before the change

```
snapshot_2026-12-08_192118.db            64M  sha256 4e7a23ea...676b276af9  OK
static_kuberesources_2026-12-08_192118.tar.gz  87K sha256 0ce2202e...f7ba3e4  OK
```

Stored in `~/etcd-backup/pre-diskmove-20261208` (workstation), checksums
verified node-vs-local by `scripts/etcd-backup.sh` (repo `openshift_etcd`).

### Pre-change cluster state (captured 19:22:04Z)

- Rendered master config: `rendered-master-7375238cadc63a2ff38b235ae9add97d`
- Node boots: all three masters up since **2026-09-19 19:14** (no reboot in 80 days)
- etcd pods: `5/5 Running` on all three masters
- MachineConfigPool `master`: UPDATED=True, UPDATING=False, DEGRADED=False, 3/3

---

## Execution

### 1. Dry-run review

```bash
./etcd-move-to-disk.sh -d /dev/sdb --dry-run
```

Rendered MachineConfig reviewed before applying: finder script targeting
exactly `/dev/sdb` (base64-embedded), `find-secondary-device.service`
(`ConditionPathExists=!/etc/var-lib-etcd-mount`), `var-lib-etcd.mount`
(`/dev/disk/by-label/var-lib-etcd`, xfs, `TimeoutSec=120s`),
`sync-var-lib-etcd-to-etcd.service` (`ExecCondition: test ! -d /var/lib/etcd/member`,
rsync from `/sysroot/ostree/deploy/rhcos/var/lib/etcd/`, SELinux handling),
`restorecon-var-lib-etcd.service`. Matches Red Hat procedure §3.6.

### 2. Apply

```bash
./etcd-move-to-disk.sh -d /dev/sdb
==> wrote MachineConfig to etcd-mc.yml
==> applying MachineConfig '98-var-lib-etcd' (role=master) ...
machineconfig.machineconfiguration.openshift.io/98-var-lib-etcd created
```

MCO consolidated the new config as `rendered-master-6f5b095bdfcc6887472034db99fddd3f`
and began the rolling update.

### 3. Rollout timeline (observed)

| Node | Cordoned | Down (NotReady) | Reboot completed (`uptime -s`) | MCD state=Done |
|------|----------|-----------------|--------------------------------|----------------|
| master-0 | 19:22:53 | 19:27:22 | 19:37:38 | ~19:41 (NodeDone event, uncordoned) |
| master-1 | 19:41:39 | 19:49:25 (again 20:00:05*) | 20:01:48 | 20:04:42 |
| master-2 | 20:05:13 | 20:11:11 | 20:20:04 | ≤ 20:22 |

\* master-1 returned Ready at 19:57:34 but MCD was still `Working` with
`currentConfig` on the OLD rendered config — it performed a second apply pass
(one extra reboot cycle) before finishing at 20:04:42. Completed normally;
net effect was a longer rollout, no intervention needed.

**Total rollout: ~60 minutes.** The Kubernetes API stayed available throughout
(`/readyz` → `ok` even during master-1's second episode); etcd quorum was never
at risk because only one master was out of rotation at a time.

Pool state after completion:

```
NAME    CONFIG                                      UPDATED  UPDATING  DEGRADED  MACHINECOUNT  READYMACHINECOUNT
master  rendered-master-6f5b095bdfcc6887472034...   True     False     False     3             3
```

---

## Per-Node Verification (post-rollout)

Collected via `oc debug node/<node> --as-root` on 2026-12-08 ~20:25Z:

| Check | master-0 | master-1 | master-2 |
|-------|----------|----------|----------|
| New boot time | 19:37:38 | 20:01:48 | 20:20:04 |
| Marker `/etc/var-lib-etcd-mount` | present | present | present |
| `blkid /dev/sdb` | `LABEL="var-lib-etcd" TYPE="xfs"` UUID `38abe5bb-b82c-43a2-bd90-6c89dde6b2d0` | `LABEL="var-lib-etcd" TYPE="xfs"` UUID `2389568a-68a4-45cc-acbb-c559e6d3f39a` | `LABEL="var-lib-etcd" TYPE="xfs"` UUID `1bcea94d-f186-4217-b0e0-6cc7d9489383` |
| Mount | `/dev/sdb → /var/lib/etcd` xfs `rw,seclabel,relatime,attr2,inode64,...` | same | same |
| `df` on new mount | 100G, 1.3G used (2%) | 100G, 1.3G used (2%) | 100G, 1.2G used (2%) |
| Data on new mount (`du`) | 510M — `member/{snap 80M, wal 431M}` + `revision.json` | 496M — `member/{snap,wal}` | 474M — `member/{snap,wal}` |
| Old root-FS copy (under mount) | 431M (untouched) | 464M (untouched) | 403M (untouched) |
| systemd units (all 4) | `active active active active` | `active active active active` | `active active active active` |

Unit order confirmed as `find-secondary-device` → `var-lib-etcd.mount` →
`sync-var-lib-etcd-to-etcd` → `restorecon-var-lib-etcd`, all active on every node.

## Cluster-Level Verification

- **Nodes:** 8/8 Ready (3 masters + 5 workers)
- **etcd pods:** `5/5` ready on all masters; per-container restart counts 4–5,
  uniform across containers and in line with pre-test values — no restart storm
- **Cluster operators:** 34/34 `AVAILABLE=True PROGRESSING=False DEGRADED=False`
- **etcd member list:** 3 members, all `started`
  (`9d8d81faa827e2d7` master-0, `2c68999ad6bd94a8` master-1, `1aa37a2dc61c7fc8` master-2)
- **etcd endpoint status** (via `oc rsh` into the master-0 etcd pod):

```
|          ENDPOINT           | VERSION | STORAGE VERSION | DB SIZE | IN USE | QUOTA  | IS LEADER | RAFT TERM | RAFT APPLIED INDEX | ERRORS |
| https://192.168.40.153:2379 |   3.6.5 |       3.6.0     |  102 MB |  58 MB | 8.6 GB |     false |       446 |           62080609 |        |
| https://192.168.40.154:2379 |   3.6.5 |       3.6.0     |  102 MB |  59 MB | 8.6 GB |      true |       446 |           62080609 |        |
| https://192.168.40.152:2379 |   3.6.5 |       3.6.0     |   73 MB |  59 MB | 8.6 GB |     false |       446 |           62080609 |        |
```

Consistent raft term/index across all three members, no errors — etcd consensus
is healthy running entirely from the dedicated disks.

---

## Observations & Gotchas

1. **Debug-pod path artifact.** Inside an `oc debug` pod the host filesystem is
   bind-mounted at `/host`, so the etcd mount appears as `/host/var/lib/etcd`.
   Consequently `grep -w /var/lib/etcd /proc/mounts` does **not** match inside
   the pod (the match would be preceded by the word character `t` in
   `/host/var/lib/etcd`). Use `findmnt -rn -o SOURCE,TARGET,FSTYPE
   /host/var/lib/etcd` or plain `grep 'var/lib/etcd' /proc/mounts` instead.
   On the host itself, the documented `grep -w /var/lib/etcd /proc/mounts` works.
2. **`lsblk` fs probing is unreliable inside debug pods** (reported empty
   FSTYPE/LABEL for a correctly formatted sdb). `blkid` and `findmnt` are
   authoritative.
3. **`df` vs `du` gap** (~1.3G vs ~500M): filesystem overhead plus rotated WAL
   files that are deleted-but-still-open (space reclaimed when the holding
   process exits). Functional health is proven by endpoint status, not by these
   numbers.
4. **master-1 needed two apply passes** (see timeline footnote). If a node shows
   Ready→NotReady again while MCD `state=Working` and `currentConfig` still on
   the old rendered config, it is mid-update, not failed. Check:
   `oc get node <n> -o jsonpath='{.metadata.annotations.machineconfiguration\.openshift\.io/state}'`.
5. **Old root-FS copies remain underneath the mount** (431M/464M/403M), frozen
   at rsync time. They are **stale** after migration: simply deleting the
   MachineConfig would revert etcd to that stale copy and lose all writes made
   since the migration. Proper rollback = restore from the pre-change backup
   (`~/etcd-backup/pre-diskmove-20261208`) or re-sync current data first.
6. Rollout pace: ~18–23 min per master (reboot + MCD apply); plan maintenance
   windows accordingly. Workers were not touched at all.

---

## Rollback Assets

- Pre-change etcd snapshot + static resources (checksum-verified):
  `~/etcd-backup/pre-diskmove-20261208/` on the workstation.
- MachineConfig is removable: `oc delete machineconfig 98-var-lib-etcd`
  (with the stale-copy caveat in Observation 5).
- Raw-disk guarantee: the finder only formats devices with **no** blkid
  signature, so nothing else on `sdb` could have been touched.