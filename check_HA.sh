#!/usr/bin/env bash
set -u

NFS_STORAGE="nfs-ha"
NFS_MOUNT="/mnt/pve/${NFS_STORAGE}"
HA_CT="107"

echo "=== BATTERY ==="
bat_path=$(find /sys/class/power_supply -maxdepth 1 -name 'BAT*' 2>/dev/null | head -n 1 || true)
if [[ -n "$bat_path" ]]; then
  status=$(cat "$bat_path/status" 2>/dev/null || echo "Unknown")
  cap=$(cat "$bat_path/capacity" 2>/dev/null || echo "?")
  full_now=$(cat "$bat_path/energy_full" "$bat_path/charge_full" 2>/dev/null | head -n 1 || true)
  full_des=$(cat "$bat_path/energy_full_design" "$bat_path/charge_full_design" 2>/dev/null | head -n 1 || true)
  if [[ -n "$full_now" && -n "$full_des" && "$full_des" -gt 0 ]]; then
    health=$(awk -v n="$full_now" -v d="$full_des" 'BEGIN { printf "%.2f%%", (n / d) * 100 }')
  else
    health="N/A"
  fi
  printf '%s | Charge: %s.00%% | Health: %s\n' "$status" "$cap" "$health"
else
  echo "AC / No battery detected"
fi

echo ""
echo "=== CLUSTER ==="
cluster_name=$(awk -F'cluster_name:' '/cluster_name:/ {gsub(/^[ \t]+|[ \t]+$/, "", $2); print $2; exit}' /etc/pve/corosync.conf 2>/dev/null || true)
echo "Cluster: ${cluster_name:-Cluster1}"

online_list=$(
  { pvecm nodes 2>/dev/null; pvecm status 2>/dev/null; } | tr '[:upper:]' '[:lower:]'
)

declare -A NODE_IPS=()
if [[ -f /etc/pve/corosync.conf ]]; then
  while IFS=$'\t' read -r node ip; do
    [[ -z "$node" ]] && continue
    NODE_IPS["$node"]="$ip"
    if grep -qE "(^|[^a-z0-9_-])${node}([^a-z0-9_-]|$)" <<< "$online_list" || grep -qF "$ip" <<< "$online_list"; then
      printf 'ONLINE:  %-10s %s\n' "$node" "$ip"
    else
      printf 'OFFLINE: %-10s %s\n' "$node" "$ip"
    fi
  done < <(
    awk '
      /node[[:space:]]*\{/ {in_node=1; name=""; addr=""; next}
      in_node && /name:[[:space:]]*/ {
        gsub(/.*name:[[:space:]]*|#.*/, "")
        gsub(/[[:space:]]/, "")
        name=$0
      }
      in_node && /ring0_addr:[[:space:]]*/ {
        gsub(/.*ring0_addr:[[:space:]]*|#.*/, "")
        gsub(/[[:space:]]/, "")
        addr=$0
      }
      in_node && /\}/ {
        if (name != "") print name "\t" (addr != "" ? addr : "no-ip")
        in_node=0
      }
    ' /etc/pve/corosync.conf | awk '!seen[$1]++'
  )
else
  local_ip=$(hostname -I 2>/dev/null | awk '{print $1}')
  NODE_IPS["$(hostname -s)"]="${local_ip:-no-ip}"
  printf 'ONLINE:  %-10s %s\n' "$(hostname -s)" "${local_ip:-no-ip}"
fi

echo ""
echo "=== LXC & VM (CLUSTER-WIDE) ==="
ha_services=$(awk -F'[: ]+' '/^(ct|vm):/ {print $2}' /etc/pve/ha/resources.cfg 2>/dev/null || true)
ha_status_raw=$(ha-manager status 2>&1 || true)
resources_json=$(pvesh get /cluster/resources --output-format json 2>/dev/null || true)

# Build live status map from local pct/qm and HA status
declare -A LIVE_STATUS=()
while read -r vmid status rest; do
  [[ "$vmid" =~ ^[0-9]+$ ]] && LIVE_STATUS["$vmid"]="$status"
done < <(pct list 2>/dev/null | awk 'NR>1 {print $1, $2}')

while read -r vmid status; do
  [[ "$vmid" =~ ^[0-9]+$ ]] && LIVE_STATUS["$vmid"]="$status"
done < <(qm list 2>/dev/null | awk 'NR>1 {print $1, $3}')

while read -r svc_id svc_state; do
  [[ -n "$svc_id" ]] || continue
  case "$svc_state" in
    started|running) LIVE_STATUS["$svc_id"]="running" ;;
    stopped)         LIVE_STATUS["$svc_id"]="stopped" ;;
  esac
done < <(
  printf '%s\n' "$ha_status_raw" | awk '
    /^service (ct|vm):/ {
      id=$2; gsub(/^(ct|vm):/, "", id)
      state=$NF; gsub(/[(),]/, "", state)
      print id, state
    }
  '
)

# Optional SSH live status for remote cluster nodes (if key-based SSH works)
local_node=$(hostname -s)
for node in "${!NODE_IPS[@]}"; do
  [[ "$node" == "$local_node" ]] && continue
  ip="${NODE_IPS[$node]}"
  [[ "$ip" == "no-ip" ]] && continue
  remote_out=$(ssh -o BatchMode=yes -o ConnectTimeout=2 "root@${ip}" 'pct list 2>/dev/null | awk "NR>1 {print \$1, \$2}"; qm list 2>/dev/null | awk "NR>1 {print \$1, \$3}"' 2>/dev/null || true)
  while read -r vmid status; do
    [[ "$vmid" =~ ^[0-9]+$ && -n "$status" ]] && LIVE_STATUS["$vmid"]="$status"
  done <<< "$remote_out"
done

render_table() {
  local target_type="$1"
  local label="$2"
  echo "--- ${label} ---"
  printf '%-6s %-13s %-10s %-6s %s\n' "VMID" "NODE" "STATUS" "HA" "NAME"

  if [[ -n "$resources_json" ]] && printf '%s' "$resources_json" | python3 - "$ha_services" "$target_type" << 'PYEOF' 2>/dev/null
import json, sys

ha_ids = set(sys.argv[1].splitlines()) if len(sys.argv) > 1 and sys.argv[1] else set()
target_type = sys.argv[2]

raw = sys.stdin.read().strip()
if not raw:
    sys.exit(1)

data = json.loads(raw)
if not isinstance(data, list) or not data:
    sys.exit(1)

rows = [r for r in data if r.get("type") == target_type]
if not rows:
    sys.exit(1)

rows.sort(key=lambda r: int(r.get("vmid", 0)))
for r in rows:
    vmid = str(r.get("vmid", ""))
    node = f"[{r.get('node', '?')}]"
    status = str(r.get("status", "?"))
    ha = "YES" if vmid in ha_ids else "no"
    name = str(r.get("name", ""))
    print(f"{vmid:<6} {node:<13} {status:<10} {ha:<6} {name}")
PYEOF
  then
    return 0
  fi

  # Fallback using Proxmox config files + LIVE_STATUS (pct/qm/ha-manager)
  local subdir="lxc"
  [[ "$target_type" == "qemu" ]] && subdir="qemu-server"
  for conf in /etc/pve/nodes/*/"${subdir}"/*.conf; do
    [[ -e "$conf" ]] || continue
    local node vmid name ha="no" status
    node=$(basename "$(dirname "$(dirname "$conf")")")
    vmid=$(basename "$conf" .conf)
    name=$(awk -F': ' '/^name:|^hostname:/ {print $2; exit}' "$conf")
    grep -qx "$vmid" <<< "$ha_services" && ha="YES"
    status="${LIVE_STATUS[$vmid]:-unknown}"
    printf '%-6s %-13s %-10s %-6s %s\n' "$vmid" "[$node]" "$status" "$ha" "$name"
  done | sort -n -k1,1
}

render_table "lxc" "LXC"
echo ""
render_table "qemu" "VM"

echo ""
echo "=== HA STATUS ==="
printf '%s\n' "$ha_status_raw" | grep -v '^=== HA STATUS ===' || true

echo ""
echo "=== NFS HA ==="
if pvesm status 2>/dev/null | awk -v s="$NFS_STORAGE" 'NR==1 {next} $1==s {found=1; exit} END {exit !found}'; then
  pvesm status 2>/dev/null | awk -v s="$NFS_STORAGE" 'NR==1 || $1==s {printf "%-10s %-6s %-8s %12s %12s %12s %7s\n", $1, $2, $3, $4, $5, $6, $7}'
else
  echo "Storage ${NFS_STORAGE}: not found in pvesm status"
fi

mount_info=$(findmnt -rn -T "$NFS_MOUNT" -o TARGET,SOURCE,FSTYPE 2>/dev/null | head -n 1 || true)
if [[ -n "$mount_info" ]]; then
  read -r m_target m_source m_fstype <<< "$mount_info"
  printf "Mount: %s <- %s (%s)\n" "$m_target" "$m_source" "$m_fstype"

  nfs_ip="${m_source%%:*}"
  proxmox_ip="${NODE_IPS[proxmox]:-}"
  match_msg="MATCH=no"
  if [[ -n "$proxmox_ip" && "$nfs_ip" == "$proxmox_ip" ]]; then
    match_msg="MATCH=yes (corosync proxmox)"
  elif [[ -n "$proxmox_ip" ]]; then
    match_msg="MATCH=no (corosync proxmox=${proxmox_ip})"
  fi

  if timeout 2 bash -c "</dev/tcp/${nfs_ip}/2049" 2>/dev/null; then
    nfs_port="tcp/2049=OPEN"
  else
    nfs_port="tcp/2049=CLOSED/TIMEOUT"
  fi

  if [[ -d "$NFS_MOUNT" && -r "$NFS_MOUNT" ]]; then
    dir_state="readable"
  else
    dir_state="unreadable"
  fi

  printf "Verify: %s | %s | mount=%s\n" "$match_msg" "$nfs_port" "$dir_state"
else
  echo "Mount: ${NFS_MOUNT} (NOT MOUNTED)"
fi

disk_file="${NFS_MOUNT}/images/${HA_CT}/vm-${HA_CT}-disk-0.raw"
if [[ -e "$disk_file" ]]; then
  ls -lh "$disk_file" | awk '{printf "Disk:  %s (%s, %s %s %s)\n", $9, $5, $6, $7, $8}'
else
  echo "Disk:  ${disk_file} (not present locally)"
fi

# Verify remote cluster nodes also mount the shared NFS storage and see the disk
for node in "${!NODE_IPS[@]}"; do
  [[ "$node" == "$local_node" ]] && continue
  ip="${NODE_IPS[$node]}"
  [[ "$ip" == "no-ip" ]] && continue
  r_mount=$(ssh -o BatchMode=yes -o ConnectTimeout=2 "root@${ip}" \
    "findmnt -rn -T '${NFS_MOUNT}' -o SOURCE,FSTYPE 2>/dev/null | head -n 1 || echo 'NOT_MOUNTED'" 2>/dev/null || echo "SSH_FAILED")
  r_disk=$(ssh -o BatchMode=yes -o ConnectTimeout=2 "root@${ip}" \
    "test -e '${disk_file}' && echo 'OK' || echo 'MISSING'" 2>/dev/null || echo "?")
  printf "Peer:  %-10s (%s) mount=%s | disk=%s\n" "$node" "$ip" "$r_mount" "$r_disk"
done
