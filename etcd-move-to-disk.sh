#!/usr/bin/env bash
#
# etcd-move-to-disk.sh — automate the OCP 4.22 "Move etcd to a different disk"
# procedure (Red Hat etcd guide, Chapter 3.6).
#
# Assumes the target disk is ALREADY attached and detected on the node(s).
# It renders a MachineConfig that, on each node in the pool:
#   1. finds an empty secondary block device and formats it XFS (label var-lib-etcd)
#   2. mounts it at /var/lib/etcd
#   3. rsyncs the existing etcd data from the root filesystem onto the new mount
#   4. restores SELinux security contexts
#
# NOTE: this migrates LIVE etcd data via rsync; it does NOT restore the etcd
# database from a snapshot. An etcd backup is still a hard prerequisite for
# rollback safety.
#
# This procedure is NOT supported when using control plane machine sets.
#
set -euo pipefail

ROLE="master"
MC_NAME="98-var-lib-etcd"
OUT_FILE="etcd-mc.yml"
DEVICE_GLOB=""
APPLY=1
DRY_RUN=0
WAIT=0
WAIT_TIMEOUT="${WAIT_TIMEOUT:-5400}"   # seconds to wait for the pool rollout with --wait

err()  { printf 'error: %s\n' "$*" >&2; }
warn() { printf 'warning: %s\n' "$*" >&2; }
info() { printf '==> %s\n' "$*"; }

usage() {
  cat <<'USAGE'
Usage: etcd-move-to-disk.sh -d <device-glob|path> [options]

Renders (and optionally applies) the MachineConfig that moves /var/lib/etcd to
a dedicated disk. The target disk must already be attached to the node(s).

Options:
  -d, --device-glob  Block-device glob or path (required). Supported types:
                       /dev/sd*                  (SCSI / SATA)
                       /dev/vd*                  (virtual)
                       /dev/nvme*[0-9]*n*        (NVMe)
  -r, --role         MachineConfigPool role label     (default: master)
  -n, --name         MachineConfig name               (default: 98-var-lib-etcd)
  -o, --output       Output YAML file                 (default: etcd-mc.yml)
      --no-apply     Write the YAML but do not apply it to the cluster
      --dry-run      Print the YAML to stdout; do not write or apply
      --wait           After applying, monitor the pool rollout until complete,
                       then print per-node mount verification plus etcd member
                       list and endpoint status (default timeout 5400s;
                       override with WAIT_TIMEOUT=<seconds>)
  -h, --help         Show this help and exit

Examples:
  ./etcd-move-to-disk.sh -d '/dev/sd*'
  ./etcd-move-to-disk.sh -d /dev/sdb --no-apply
  ./etcd-move-to-disk.sh -d '/dev/nvme*[0-9]*n*' -r master
  ./etcd-move-to-disk.sh -d /dev/sdb --wait     # apply, watch rollout, print etcd status
USAGE
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    -d|--device-glob) DEVICE_GLOB="${2:--d requires a value}"; shift 2 ;;
    -r|--role)        ROLE="${2:--r requires a value}";        shift 2 ;;
    -n|--name)        MC_NAME="${2:--n requires a value}";     shift 2 ;;
    -o|--output)      OUT_FILE="${2:--o requires a value}";    shift 2 ;;
    --no-apply)       APPLY=0; shift ;;
    --dry-run)        DRY_RUN=1; APPLY=0; shift ;;
    --wait)           WAIT=1;            shift ;;
    -h|--help)        usage; exit 0 ;;
    *)                err "unknown option: $1"; echo; usage >&2; exit 1 ;;
  esac
done

if [[ -z "$DEVICE_GLOB" ]]; then
  err "a device glob/path is required (-d)."
  echo
  usage >&2
  exit 1
fi

# Soft check against the device types the Red Hat procedure supports.
case "$DEVICE_GLOB" in
  /dev/sd*|/dev/vd*|/dev/nvme*n*) : ;;
  *) warn "'$DEVICE_GLOB' does not look like a supported type (/dev/sd*, /dev/vd*, /dev/nvme*[0-9]*n*)." ;;
esac

# --- on-node finder script (verbatim from the Red Hat procedure; glob substituted) ---
FINDER=$(cat <<'FINDER'
#!/bin/bash
set -uo pipefail

for device in __DEVICE_GLOB__; do
  /usr/sbin/blkid "${device}" &> /dev/null
  if [ $? == 2 ]; then
    echo "secondary device found ${device}"
    echo "creating filesystem for etcd mount"
    mkfs.xfs -L var-lib-etcd -f "${device}" &> /dev/null
    udevadm settle
    touch /etc/var-lib-etcd-mount
    exit
  fi
done
echo "Couldn't find secondary block device!" >&2
exit 77
FINDER
)
FINDER="${FINDER/__DEVICE_GLOB__/$DEVICE_GLOB}"

# --- base64-encode the finder script onto a single line ---
if base64 --help 2>&1 | grep -q -- '-w'; then
  ENCODED=$(printf '%s' "$FINDER" | base64 -w0)
else
  ENCODED=$(printf '%s' "$FINDER" | base64 | tr -d '\n')
fi

# --- render the MachineConfig ---
render_mc() {
  cat <<YAML
apiVersion: machineconfiguration.openshift.io/v1
kind: MachineConfig
metadata:
  labels:
    machineconfiguration.openshift.io/role: ${ROLE}
  name: ${MC_NAME}
spec:
  config:
    ignition:
      version: 3.5.0
    storage:
      files:
        - path: /etc/find-secondary-device
          mode: 0755
          contents:
            source: data:text/plain;charset=utf-8;base64,${ENCODED}
    systemd:
      units:
        - name: find-secondary-device.service
          enabled: true
          contents: |
            [Unit]
            Description=Find secondary device
            DefaultDependencies=false
            After=systemd-udev-settle.service
            Before=local-fs-pre.target
            ConditionPathExists=!/etc/var-lib-etcd-mount

            [Service]
            RemainAfterExit=yes
            ExecStart=/etc/find-secondary-device

            RestartForceExitStatus=77

            [Install]
            WantedBy=multi-user.target
        - name: var-lib-etcd.mount
          enabled: true
          contents: |
            [Unit]
            Before=local-fs.target

            [Mount]
            What=/dev/disk/by-label/var-lib-etcd
            Where=/var/lib/etcd
            Type=xfs
            TimeoutSec=120s

            [Install]
            RequiredBy=local-fs.target
        - name: sync-var-lib-etcd-to-etcd.service
          enabled: true
          contents: |
            [Unit]
            Description=Sync etcd data if new mount is empty
            DefaultDependencies=no
            After=var-lib-etcd.mount var.mount
            Before=crio.service

            [Service]
            Type=oneshot
            RemainAfterExit=yes
            ExecCondition=/usr/bin/test ! -d /var/lib/etcd/member
            ExecStart=/usr/sbin/setsebool -P rsync_full_access 1
            ExecStart=/bin/rsync -ar /sysroot/ostree/deploy/rhcos/var/lib/etcd/ /var/lib/etcd/
            ExecStart=/usr/sbin/semanage fcontext -a -t container_var_lib_t '/var/lib/etcd(/.*)?'
            ExecStart=/usr/sbin/setsebool -P rsync_full_access 0
            TimeoutSec=0

            [Install]
            WantedBy=multi-user.target graphical.target
        - name: restorecon-var-lib-etcd.service
          enabled: true
          contents: |
            [Unit]
            Description=Restore recursive SELinux security contexts
            DefaultDependencies=no
            After=var-lib-etcd.mount
            Before=crio.service

            [Service]
            Type=oneshot
            RemainAfterExit=yes
            ExecStart=/sbin/restorecon -R /var/lib/etcd/
            TimeoutSec=0

            [Install]
            WantedBy=multi-user.target graphical.target
YAML
}

# --- post-apply: optional rollout monitoring + result verification ----------

wait_for_rollout() {
  local old_cfg="$1" deadline=$((SECONDS + WAIT_TIMEOUT)) prev="" line cur cfg upd upding degr total ready
  info "waiting for MachineConfigPool '${ROLE}' rollout (timeout ${WAIT_TIMEOUT}s)..."
  while (( SECONDS < deadline )); do
    line=$(oc get machineconfigpool "$ROLE" --no-headers 2>/dev/null) || { sleep 30; continue; }
    # NAME CONFIG UPDATED UPDATING DEGRADED MACHINECOUNT READYMACHINECOUNT ...
    set -- $line
    [[ $# -ge 7 ]] || { sleep 30; continue; }
    cfg=$2 upd=$3 upding=$4 degr=$5 total=$6 ready=$7
    cur="cfg=${cfg#rendered-} upd=$upd upding=$upding degraded=$degr ready=$ready/$total"
    if [[ "$cur" != "$prev" ]]; then info "state: $cur"; prev="$cur"; fi
    # Complete only once the pool has rolled to a NEW config and settled.
    if [[ "$cfg" != "$old_cfg" && "$upd" == True && "$upding" == False \
          && "$degr" == False && "$ready" == "$total" ]]; then
      return 0
    fi
    sleep 30
  done
  err "timed out after ${WAIT_TIMEOUT}s; last state: ${prev:-unknown}"
  return 1
}

verify_result() {
  local n fst pod nodes
  nodes=$(oc get nodes -l "node-role.kubernetes.io/${ROLE}" -o name 2>/dev/null | cut -d/ -f2)
  if [[ -z "$nodes" ]]; then
    err "no nodes found with label node-role.kubernetes.io/${ROLE}"
    return 1
  fi
  info "verifying mounts on: ${nodes//$'\n'/ }"
  echo
  oc get machineconfigpool "$ROLE" --no-headers
  echo
  for n in $nodes; do
    echo "--- ${n}"
    oc debug "node/${n}" --as-root -q -- sh -c '
      tgt=/host/var/lib/etcd
      src=$(findmnt -rn -o SOURCE "$tgt" 2>/dev/null)
      if [ -z "$src" ]; then echo "  NOT MOUNTED: /var/lib/etcd"; exit 1; fi
      fst=$(findmnt -rn -o FSTYPE "$tgt")
      echo "  mount: $src -> /var/lib/etcd ($fst)"
      echo "  fs:    $(blkid "$src" 2>/dev/null)"
      if [ -d "$tgt/member" ]; then
        echo "  data:  member dir present ($(du -sh "$tgt" 2>/dev/null | cut -f1))"
      else
        echo "  data:  WARNING - no member dir on the new mount"
      fi
    ' 2>&1 | grep -v "^If you don't see\|^Starting maintenance\|^pod/\|^debug pod\|defaulting\|Warning" || true
  done
  echo
  pod="etcd-$(echo "$nodes" | head -1)"
  info "etcd member list (via ${pod}):"
  oc rsh -n openshift-etcd "$pod" etcdctl member list -w table || warn "member list failed on ${pod}"
  echo
  info "etcd endpoint status:"
  oc rsh -n openshift-etcd "$pod" sh -c "etcdctl endpoint status --cluster -w table" || warn "endpoint status failed on ${pod}"
}

if [[ $DRY_RUN -eq 1 ]]; then
  render_mc
  exit 0
fi

render_mc > "$OUT_FILE"
info "wrote MachineConfig to ${OUT_FILE}"

if [[ $APPLY -eq 0 ]]; then
  info "not applying (--no-apply). Apply with: oc create -f ${OUT_FILE}"
  exit 0
fi

command -v oc >/dev/null 2>&1 || { err "oc CLI not found. Install it, or re-run with --no-apply."; exit 1; }

if oc get machineconfig "$MC_NAME" >/dev/null 2>&1; then
  err "MachineConfig '${MC_NAME}' already exists."
  err "Remove it first (oc delete machineconfig ${MC_NAME}) or choose another name with -n."
  exit 1
fi

OLD_CFG=$(oc get machineconfigpool "$ROLE" -o jsonpath='{.spec.configuration.name}' 2>/dev/null || echo "")

info "applying MachineConfig '${MC_NAME}' (role=${ROLE}) ..."
oc create -f "$OUT_FILE"

if [[ $WAIT -eq 1 ]]; then
  wait_for_rollout "$OLD_CFG"
  verify_result
  exit 0
fi

info "done. Watch progress with: oc get machineconfigpool ${ROLE} -w"
echo "Then verify a node's mount with:"
echo "  oc debug node/<node_name> --as-root -q -- sh -c \"findmnt -rn -o SOURCE,TARGET,FSTYPE /host/var/lib/etcd\""