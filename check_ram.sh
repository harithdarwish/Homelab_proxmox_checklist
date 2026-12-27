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

lxc_rows=$(mktemp)
vm_rows=$(mktemp)
trap 'rm -f "$lxc_rows" "$vm_rows"' EXIT

echo
echo "=== LXC CONTAINER RAM (ALLOCATED / LIVE) ==="
printf "%-14s %-22s %-10s %10s %10s %10s %8s  %-10s %s\n" \
  "VMID" "NAME" "STATUS" "ALLOC" "LIVE" "SWAP_CFG" "USE%" "SCOPE" "NOTES"

pct list 2>/dev/null | awk 'NR>1 {
  vmid = $1; status = $2; name = $NF
  print vmid "\t" status "\t" name
}' | while IFS=$'\t' read -r vmid status name; do
  cfg=$(pct config "$vmid" 2>/dev/null)
  mem_mib=$(echo "$cfg" | awk '/^memory:/{print $2}')
  swap_mib=$(echo "$cfg" | awk '/^swap:/{print $2}')
  mem_mib=${mem_mib:-0}
  swap_mib=${swap_mib:-0}

  if [ "$status" = "running" ]; then
    live_mib=$(pct exec "$vmid" -- awk '/^MemTotal:/{t=$2} /^MemAvailable:/{a=$2} END{if(t>0) printf "%.0f", (t-a)/1024; else print 0}' 2>/dev/null || echo "0")
    [ -z "$live_mib" ] && live_mib="0"
    live_disp=$(awk -v m="$live_mib" 'BEGIN{printf "%.1fG", m/1024}')
    pct_str=$(awk -v l="$live_mib" -v a="$mem_mib" 'BEGIN{if(a>0) printf "%.2f%%", (l/a)*100; else print "0.00%"}')
  else
    live_mib="0"
    live_disp="0.0G"
    pct_str="0.00%"
  fi

  alloc_g=$(awk -v m="$mem_mib" 'BEGIN{printf "%.1f", m/1024}')
  swap_g=$(awk -v s="$swap_mib" 'BEGIN{printf "%.1f", s/1024}')

  printf "%-14s %-22s %-10s %9.1fG %10s %9.1fG %8s  %-10s %s\n" \
    "$vmid" "$name" "$status" "$alloc_g" "$live_disp" "$swap_g" "$pct_str" "lxc-cfg" "cgroup-mem"

  printf "%s %s %s\n" "$mem_mib" "$live_mib" "$status" >> "$lxc_rows"
done

awk '
  {
    all_alloc += $1; all_live += $2
    if ($3 == "running") { run_alloc += $1; run_live += $2 }
  }
  END {
    run_pct = (run_alloc > 0) ? (run_live / run_alloc) * 100 : 0
    all_pct = (all_alloc > 0) ? (all_live / all_alloc) * 100 : 0
    printf "%-14s %-22s %-10s %9.1fG %9.1fG %9.1fG %7.2f%%  %-10s %s\n",
      "TOTAL (RUNNING)", "-", "running", run_alloc/1024, run_live/1024, 0, run_pct, "run LXC", "-"
    printf "%-14s %-22s %-10s %9.1fG %9.1fG %9.1fG %7.2f%%  %-10s %s\n",
      "TOTAL (ALL)", "-", "-", all_alloc/1024, all_live/1024, 0, all_pct, "all LXC", "-"
  }
' "$lxc_rows"

lxc_alloc_mib=$(awk '{t+=$1} END{print t+0}' "$lxc_rows")
lxc_run_mib=$(awk '$3=="running"{t+=$1} END{print t+0}' "$lxc_rows")

echo
echo "=== VM RAM (CONFIGURED ALLOCATION) ==="
if command -v qm >/dev/null 2>&1; then
  printf "%-14s %-22s %-10s %10s %10s %10s %8s  %-10s %s\n" \
    "VMID" "NAME" "STATUS" "ALLOC" "BALLOON" "AVAIL" "USE%" "SOURCE" "NOTES"

  qm list 2>/dev/null | awk 'NR>1 {print $1, $2, $3}' | while read -r vmid name status; do
    cfg=$(qm config "$vmid" 2>/dev/null)
    mem_mib=$(echo "$cfg" | awk '/^memory:/{print $2}')
    balloon_mib=$(echo "$cfg" | awk '/^balloon:/{print $2}')
    mem_mib=${mem_mib:-0}
    balloon_disp="${balloon_mib:-default}"

    alloc_g=$(awk -v m="$mem_mib" 'BEGIN{printf "%.1f", m/1024}')
    printf "%-14s %-22s %-10s %9.1fG %10s %10s %8s  %-10s %s\n" \
      "$vmid" "$name" "$status" "$alloc_g" "$balloon_disp" "-" "-" "qm-cfg" "pinned-guest"

    printf "%s %s\n" "$mem_mib" "$status" >> "$vm_rows"
  done

  awk '
    {
      all_alloc += $1
      if ($2 == "running") run_alloc += $1
    }
    END {
      printf "%-14s %-22s %-10s %9.1fG %10s %10s %8s  %-10s %s\n",
        "TOTAL (RUNNING)", "-", "running", run_alloc/1024, "-", "-", "-", "run VM", "-"
      printf "%-14s %-22s %-10s %9.1fG %10s %10s %8s  %-10s %s\n",
        "TOTAL (ALL)", "-", "-", all_alloc/1024, "-", "-", "-", "all VM", "-"
    }
  ' "$vm_rows"

  vm_alloc_mib=$(awk '{t+=$1} END{print t+0}' "$vm_rows")
  vm_run_mib=$(awk '$2=="running"{t+=$1} END{print t+0}' "$vm_rows")
else
  vm_alloc_mib=0
  vm_run_mib=0
fi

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
