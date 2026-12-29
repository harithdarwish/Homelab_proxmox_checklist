#!/usr/bin/env bash
set -u

echo "=== PHYSICAL RAM & HARDWARE ==="
if command -v dmidecode >/dev/null 2>&1; then
  mem_info=$(dmidecode -t memory 2>/dev/null | awk -F': ' '
    /Memory Device/{in_dev=1; size=""; type=""; speed=""; part=""; next}
    in_dev && /Size:/ && $2 !~ /No Module/ {size=$2}
    in_dev && /Type:/ && $2 !~ /Unknown/ {type=$2}
    in_dev && /Speed:/ && $2 !~ /Unknown/ && speed=="" {speed=$2}
    in_dev && /Part Number:/ && $2 !~ /Unknown/ && part=="" {part=$2}
    in_dev && /^$/ {
      if (size != "") printf "SLOT: %s | %s | %s | %s\n", size, type, speed, part
      in_dev=0
    }
  ')
  [ -n "$mem_info" ] && printf "%s\n" "$mem_info" || echo "SLOT: 4GB (fallback: DDR3L-1600 / check BIOS)"
else
  echo "SLOT: 4GB (fallback: DDR3L-1600; dmidecode not installed)"
fi

echo
echo "=== HOST RAM & SWAP (free -m) ==="
free -m | awk '
  NR==1 {
    printf "%-15s %-8s %-8s %10s %10s %10s %8s\n", "TYPE", "SOURCE", "STATE", "TOTAL", "USED", "AVAIL", "USE%"
    next
  }
  /^Mem:/ {
    pct = ($2 > 0) ? ($3 / $2) * 100 : 0
    printf "%-15s %-8s %-8s %9.1fG %9.1fG %9.1fG %7.2f%%\n",
      "RAM", "host", "active", $2/1024, $3/1024, $7/1024, pct
  }
  /^Swap:/ {
    pct = ($2 > 0) ? ($3 / $2) * 100 : 0
    printf "%-15s %-8s %-8s %9.1fG %9.1fG %9.1fG %7.2f%%\n",
      "SWAP", "host", "active", $2/1024, $3/1024, $4/1024, pct
  }
'

host_ram_mib=$(free -m | awk '/^Mem:/{print $2}')
host_avail_mib=$(free -m | awk '/^Mem:/{print $7}')
host_swap_tot_mib=$(free -m | awk '/^Swap:/{print $2}')
host_swap_used_mib=$(free -m | awk '/^Swap:/{print $3}')

local_node=$(hostname -s)
resources_json=$(pvesh get /cluster/resources --output-format json 2>/dev/null || true)

get_guest_status() {
  local gtype="$1" vmid="$2" fallback_node="$3"
  if [[ -n "$resources_json" ]]; then
    local parsed
    parsed=$(printf '%s' "$resources_json" | python3 -c '
import json, sys
gtype, vmid = sys.argv[1], sys.argv[2]
try:
    data = json.load(sys.stdin)
except Exception:
    sys.exit(0)
for r in data:
    if r.get("type") == gtype and str(r.get("vmid")) == vmid:
        print(f"{r.get(\"status\", \"unknown\")}\t{r.get(\"node\", \"\")}")
        break
' "$gtype" "$vmid" 2>/dev/null || true)
    if [[ -n "$parsed" ]]; then
      printf '%s\n' "$parsed"
      return
    fi
  fi
  if [[ "$gtype" == "lxc" ]]; then
    pct status "$vmid" 2>/dev/null | awk -v n="$fallback_node" '{print ($2 != "" ? $2 : "unknown") "\t" n}'
  else
    qm status "$vmid" 2>/dev/null | awk -v n="$fallback_node" '{print ($2 != "" ? $2 : "unknown") "\t" n}'
  fi
}

get_lxc_live_mib() {
  local vmid="$1"
  local bytes=""

  # cgroup v2 (Proxmox 8/9+)
  if [[ -r "/sys/fs/cgroup/lxc/${vmid}/memory.current" ]]; then
    bytes=$(cat "/sys/fs/cgroup/lxc/${vmid}/memory.current" 2>/dev/null || true)
  elif [[ -r "/sys/fs/cgroup/system.slice/lxc-${vmid}.scope/memory.current" ]]; then
    bytes=$(cat "/sys/fs/cgroup/system.slice/lxc-${vmid}.scope/memory.current" 2>/dev/null || true)
  fi

  if [[ "$bytes" =~ ^[0-9]+$ && "$bytes" -gt 0 ]]; then
    awk -v b="$bytes" 'BEGIN{printf "%.0f", b/1048576}'
    return
  fi

  # cgroup v1 fallback
  if [[ -r "/sys/fs/cgroup/memory/lxc/${vmid}/memory.usage_in_bytes" ]]; then
    bytes=$(cat "/sys/fs/cgroup/memory/lxc/${vmid}/memory.usage_in_bytes" 2>/dev/null || true)
    if [[ "$bytes" =~ ^[0-9]+$ && "$bytes" -gt 0 ]]; then
      awk -v b="$bytes" 'BEGIN{printf "%.0f", b/1048576}'
      return
    fi
  fi

  # Guest /proc/meminfo fallback
  local live_mib
  live_mib=$(pct exec "$vmid" -- awk '/^MemTotal:/{t=$2} /^MemAvailable:/{a=$2} END{if(t>0) printf "%.0f", (t-a)/1024; else print 0}' 2>/dev/null || echo "0")
  [[ "$live_mib" =~ ^[0-9]+$ ]] && echo "$live_mib" || echo "0"
}

lxc_rows=$(mktemp)
vm_rows=$(mktemp)
trap 'rm -f "$lxc_rows" "$vm_rows"' EXIT

echo
echo "=== LXC CONTAINER RAM (CLUSTER-WIDE: ALLOCATED / LIVE) ==="
printf "%-8s %-10s %-20s %-10s %9s %10s %9s %8s  %-12s\n" \
  "VMID" "NODE" "NAME" "STATUS" "ALLOC" "LIVE" "SWAP_CFG" "USE%" "NOTES"

lxc_confs=$(ls /etc/pve/nodes/*/lxc/*.conf 2>/dev/null | sort -t/ -k6,6n || true)
if [[ -z "$lxc_confs" ]]; then
  lxc_confs=$(pct list 2>/dev/null | awk 'NR>1 {print $1}')
fi

while IFS= read -r entry; do
  [[ -z "$entry" ]] && continue
  if [[ -f "$entry" ]]; then
    conf="$entry"
    vmid=$(basename "$conf" .conf)
    cfg_node=$(basename "$(dirname "$(dirname "$conf")")")
    name=$(awk -F': ' '/^hostname:/{print $2; exit}' "$conf")
    mem_mib=$(awk '/^memory:/{print $2; exit}' "$conf")
    swap_mib=$(awk '/^swap:/{print $2; exit}' "$conf")
  else
    vmid="$entry"
    cfg_node="$local_node"
    cfg=$(pct config "$vmid" 2>/dev/null || true)
    name=$(echo "$cfg" | awk -F': ' '/^hostname:/{print $2; exit}')
    mem_mib=$(echo "$cfg" | awk '/^memory:/{print $2; exit}')
    swap_mib=$(echo "$cfg" | awk '/^swap:/{print $2; exit}')
  fi

  name=${name:-ct-$vmid}
  mem_mib=${mem_mib:-0}
  swap_mib=${swap_mib:-0}

  IFS=$'\t' read -r status live_node <<< "$(get_guest_status "lxc" "$vmid" "$cfg_node")"
  node_disp="${live_node:-$cfg_node}"

  if [[ "$status" == "running" && "$node_disp" == "$local_node" ]]; then
    live_mib=$(get_lxc_live_mib "$vmid")
    live_disp=$(awk -v m="$live_mib" 'BEGIN{printf "%.1fG", m/1024}')
    pct_str=$(awk -v l="$live_mib" -v a="$mem_mib" 'BEGIN{if(a>0) printf "%.2f%%", (l/a)*100; else print "0.00%"}')
    notes="local-cgroup"
  elif [[ "$status" == "running" ]]; then
    live_mib="0"
    live_disp="n/a"
    pct_str="-"
    notes="remote-node"
  else
    live_mib="0"
    live_disp="0.0G"
    pct_str="0.00%"
    notes="stopped"
  fi

  alloc_g=$(awk -v m="$mem_mib" 'BEGIN{printf "%.1f", m/1024}')
  swap_g=$(awk -v s="$swap_mib" 'BEGIN{printf "%.1f", s/1024}')

  printf "%-8s %-10s %-20s %-10s %8.1fG %10s %8.1fG %8s  %-12s\n" \
    "$vmid" "$node_disp" "$name" "$status" "$alloc_g" "$live_disp" "$swap_g" "$pct_str" "$notes"

  printf "%s %s %s\n" "$mem_mib" "$live_mib" "$status" >> "$lxc_rows"
done <<< "$lxc_confs"

awk '
  {
    all_alloc += $1; all_live += $2
    if ($3 == "running") { run_alloc += $1; run_live += $2 }
  }
  END {
    run_pct = (run_alloc > 0) ? (run_live / run_alloc) * 100 : 0
    all_pct = (all_alloc > 0) ? (all_live / all_alloc) * 100 : 0
    printf "%-8s %-10s %-20s %-10s %8.1fG %9.1fG %8.1fG %7.2f%%  %-12s\n",
      "RUN_TOT", "-", "-", "running", run_alloc/1024, run_live/1024, 0, run_pct, "local-live"
    printf "%-8s %-10s %-20s %-10s %8.1fG %9.1fG %8.1fG %7.2f%%  %-12s\n",
      "ALL_TOT", "-", "-", "-", all_alloc/1024, all_live/1024, 0, all_pct, "cluster-cfg"
  }
' "$lxc_rows"

lxc_alloc_mib=$(awk '{t+=$1} END{print t+0}' "$lxc_rows")
lxc_run_mib=$(awk '$3=="running"{t+=$1} END{print t+0}' "$lxc_rows")

echo
echo "=== VM RAM (CLUSTER-WIDE: CONFIGURED ALLOCATION) ==="
printf "%-8s %-10s %-20s %-10s %9s %10s %12s\n" \
  "VMID" "NODE" "NAME" "STATUS" "ALLOC" "BALLOON" "NOTES"

vm_confs=$(ls /etc/pve/nodes/*/qemu-server/*.conf 2>/dev/null | sort -t/ -k6,6n || true)
if [[ -n "$vm_confs" ]]; then
  while IFS= read -r conf; do
    [[ -z "$conf" ]] && continue
    vmid=$(basename "$conf" .conf)
    cfg_node=$(basename "$(dirname "$(dirname "$conf")")")
    name=$(awk -F': ' '/^name:/{print $2; exit}' "$conf")
    mem_mib=$(awk '/^memory:/{print $2; exit}' "$conf")
    balloon_mib=$(awk '/^balloon:/{print $2; exit}' "$conf")
    name=${name:-vm-$vmid}
    mem_mib=${mem_mib:-0}
    balloon_disp="${balloon_mib:-default}"

    IFS=$'\t' read -r status live_node <<< "$(get_guest_status "qemu" "$vmid" "$cfg_node")"
    node_disp="${live_node:-$cfg_node}"
    alloc_g=$(awk -v m="$mem_mib" 'BEGIN{printf "%.1f", m/1024}')

    printf "%-8s %-10s %-20s %-10s %8.1fG %10s %12s\n" \
      "$vmid" "$node_disp" "$name" "$status" "$alloc_g" "$balloon_disp" "qm-cfg"

    printf "%s %s\n" "$mem_mib" "$status" >> "$vm_rows"
  done <<< "$vm_confs"
fi

awk '
  {
    all_alloc += $1
    if ($2 == "running") run_alloc += $1
  }
  END {
    printf "%-8s %-10s %-20s %-10s %8.1fG %10s %12s\n",
      "RUN_TOT", "-", "-", "running", run_alloc/1024, "-", "run-VM"
    printf "%-8s %-10s %-20s %-10s %8.1fG %10s %12s\n",
      "ALL_TOT", "-", "-", "-", all_alloc/1024, "-", "all-VM"
  }
' "$vm_rows"

vm_alloc_mib=$(awk '{t+=$1} END{print t+0}' "$vm_rows")
vm_run_mib=$(awk '$2=="running"{t+=$1} END{print t+0}' "$vm_rows")

echo
echo "=== CAPACITY & PLANNING CHECK (HOST + RAM) ==="
awk \
  -v h_tot="${host_ram_mib:-0}" \
  -v h_avail="${host_avail_mib:-0}" \
  -v s_tot="${host_swap_tot_mib:-0}" \
  -v s_used="${host_swap_used_mib:-0}" \
  -v lxc_all="${lxc_alloc_mib:-0}" \
  -v lxc_run="${lxc_run_mib:-0}" \
  -v vm_all="${vm_alloc_mib:-0}" \
  -v vm_run="${vm_run_mib:-0}" \
  'BEGIN {
    all_commit = lxc_all + vm_all
    run_commit = lxc_run + vm_run
    rem_all = h_tot - all_commit
    rem_run = h_tot - run_commit
    ratio_all = (h_tot > 0) ? (all_commit / h_tot) * 100 : 0
    ratio_run = (h_tot > 0) ? (run_commit / h_tot) * 100 : 0

    printf "%-28s %10s  %s\n", "METRIC", "VALUE", "FORMULA / MEANING"
    printf "%-28s %9.1fG  %s\n", "Physical host RAM", h_tot/1024, sprintf("%.1fG currently available", h_avail/1024)
    printf "%-28s %9.1fG  %s\n", "Host swap used", s_used/1024, sprintf("%.1fG total host swap (fallback overflow)", s_tot/1024)
    printf "%-28s %9.1fG  %s\n", "LXC + VM all configured", all_commit/1024, sprintf("%.1fG LXC + %.1fG VM", lxc_all/1024, vm_all/1024)
    printf "%-28s %9.1fG  %s\n", "Remaining (host - all cfg)", rem_all/1024, sprintf("%.1fG - %.1fG (%s)", h_tot/1024, all_commit/1024, (rem_all >= 0 ? "headroom left" : "OVER-COMMITTED"))
    printf "%-28s %9.1fG  %s\n", "Running guests RAM cfg", run_commit/1024, sprintf("%.1fG left vs host RAM", rem_run/1024)
    printf "%-28s %9.1f%% %s\n", "All-cfg / host ratio", ratio_all, "above 100% = RAM overcommit"
    printf "%-28s %9.1f%% %s\n", "Running-cfg / host ratio", ratio_run, "live pressure if started guests peak"
  }'
