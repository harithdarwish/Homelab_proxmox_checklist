#!/usr/bin/env bash
set -u

to_gib() {
  local val="$1"
  awk -v v="$val" 'BEGIN {
    if (v ~ /^[0-9.]+T$/) { sub(/T$/, "", v); printf "%.1f", v * 1024 }
    else if (v ~ /^[0-9.]+G$/) { sub(/G$/, "", v); printf "%.1f", v }
    else if (v ~ /^[0-9.]+M$/) { sub(/M$/, "", v); printf "%.1f", v / 1024 }
    else if (v ~ /^[0-9.]+K$/) { sub(/K$/, "", v); printf "%.1f", v / (1024*1024) }
    else { print "0.0" }
  }'
}

echo "=== PHYSICAL DISKS (500GB = ~465.8G in GiB) ==="
lsblk -d -o NAME,SIZE,TYPE,MODEL

echo
echo "=== STORAGE POOLS (pvesm status) ==="
pool_metrics=$(mktemp)
lxc_rows=$(mktemp)
vm_rows=$(mktemp)
lxc_sum_file=$(mktemp)
vm_sum_file=$(mktemp)
trap 'rm -f "$pool_metrics" "$lxc_rows" "$vm_rows" "$lxc_sum_file" "$vm_sum_file"' EXIT

pvesm status 2>/dev/null | awk -v out="$pool_metrics" '
  NR==1 {
    printf "%-15s %-8s %-8s %10s %10s %10s %8s\n", $1, $2, $3, "TOTAL", "USED", "AVAIL", "USE%"
    next
  }
  {
    tot = $4 / 1048576
    used = $5 / 1048576
    avail = $6 / 1048576
    printf "%-15s %-8s %-8s %9.1fG %9.1fG %9.1fG %7s\n", $1, $2, $3, tot, used, avail, $7
    all_tot += tot; all_used += used; all_avail += avail
    if ($2 != "nfs" && $2 != "cifs") {
      loc_tot += tot; loc_used += used; loc_avail += avail
    }
    if ($1 == "local-lvm") { lvm_tot = tot; lvm_used = used; lvm_avail = avail; found_lvm = 1 }
    if ($1 == "local")     { loc_pool_tot = tot; loc_pool_used = used; loc_pool_avail = avail; found_loc = 1 }
  }
  END {
    loc_pct = (loc_tot > 0) ? (loc_used / loc_tot) * 100 : 0
    all_pct = (all_tot > 0) ? (all_used / all_tot) * 100 : 0
    printf "%-15s %-8s %-8s %9.1fG %9.1fG %9.1fG %6.2f%%\n", "TOTAL (LOCAL)", "-", "-", loc_tot, loc_used, loc_avail, loc_pct
    printf "%-15s %-8s %-8s %9.1fG %9.1fG %9.1fG %6.2f%%\n", "TOTAL (ALL)", "-", "-", all_tot, all_used, all_avail, all_pct
    if (found_lvm) {
      printf "lvm_tot %.1f\nlvm_used %.1f\nlvm_avail %.1f\n", lvm_tot, lvm_used, lvm_avail > out
    }
    if (found_loc) {
      printf "loc_pool_tot %.1f\nloc_pool_used %.1f\nloc_pool_avail %.1f\n", loc_pool_tot, loc_pool_used, loc_pool_avail >> out
    }
  }
'

declare -A pool_type
while read -r pname ptype _rest; do
  [ -n "${pname:-}" ] && pool_type["$pname"]="$ptype"
done < <(pvesm status 2>/dev/null | awk 'NR>1 {print $1, $2}')

echo
echo "=== LXC CONTAINER STORAGE (USED / TOTAL) ==="
printf "%-14s %-22s %-10s %10s %10s %10s %8s  %-10s %s\n" \
  "VMID" "NAME" "STATUS" "TOTAL" "USED" "AVAIL" "USE%" "STORAGE" "DISKS"

pct list 2>/dev/null | awk 'NR>1 {
  vmid = $1
  status = $2
  name = $NF
  print vmid "\t" status "\t" name
}' | while IFS=$'\t' read -r vmid status name; do
  cfg=$(pct config "$vmid" 2>/dev/null)
  rootfs=$(echo "$cfg" | awk -F': ' '/^rootfs:/{print $2}')
  storage=$(echo "$rootfs" | cut -d':' -f1)
  vol=$(echo "$rootfs" | cut -d':' -f2 | cut -d',' -f1)
  size_cfg=$(echo "$rootfs" | grep -oE 'size=[^,]+' | cut -d'=' -f2)
  [ -z "$storage" ] && storage="-"
  total_g=$(to_gib "${size_cfg:-0G}")

  mps=$(echo "$cfg" | awk -F': ' '/^mp[0-9]+:/{
    key=$1; val=$2; sub(/,.*/,"",val); sub(/.*:/,"",val);
    printf "%s:%s ", key, val
  }' | xargs)
  disks_disp="rootfs:${vol:-?}"
  [ -n "$mps" ] && disks_disp="$disks_disp ($mps)"

  if [ "$status" = "running" ]; then
    df_line=$(pct exec "$vmid" -- df -h / 2>/dev/null | awk 'NR==2{print $3, $4}')
    if [ -n "$df_line" ]; then
      read -r df_used_raw df_avail_raw <<< "$df_line"
      used_g=$(to_gib "$df_used_raw")
      avail_g=$(to_gib "$df_avail_raw")
      used_disp="${used_g}G"
      avail_disp="${avail_g}G"
    else
      used_g="0.0"
      avail_g="$total_g"
      used_disp="?"
      avail_disp="?"
    fi
  else
    used_g="0.0"
    avail_g="$total_g"
    used_disp="0.0G"
    avail_disp="${total_g}G"
  fi

  pct_str=$(awk -v u="$used_g" -v t="$total_g" 'BEGIN {
    if (t > 0) printf "%.2f%%", (u / t) * 100
    else print "0.00%"
  }')

  ptype="${pool_type[$storage]:-unknown}"
  is_remote=0
  if [ "$ptype" = "nfs" ] || [ "$ptype" = "cifs" ]; then
    is_remote=1
  fi

  printf "%-14s %-22s %-10s %9.1fG %10s %10s %8s  %-10s %s\n" \
    "$vmid" "$name" "$status" "$total_g" "$used_disp" "$avail_disp" "$pct_str" "$storage" "$disks_disp"

  printf "%s %s %s %s\n" "$total_g" "$used_g" "$avail_g" "$is_remote" >> "$lxc_rows"
done

awk -v sum_out="$lxc_sum_file" '
  {
    tot += $1; used += $2; avail += $3
    if ($4 == 0) {
      loc_tot += $1; loc_used += $2; loc_avail += $3
    }
  }
  END {
    loc_pct = (loc_tot > 0) ? (loc_used / loc_tot) * 100 : 0
    all_pct = (tot > 0) ? (used / tot) * 100 : 0
    printf "%-14s %-22s %-10s %9.1fG %9.1fG %9.1fG %7.2f%%  %-10s %s\n",
      "TOTAL (LOCAL)", "-", "-", loc_tot, loc_used, loc_avail, loc_pct, "local LXC", "-"
    printf "%-14s %-22s %-10s %9.1fG %9.1fG %9.1fG %7.2f%%  %-10s %s\n",
      "TOTAL (ALL)", "-", "-", tot, used, avail, all_pct, "all LXC", "-"
    printf "SUMMARY lxc_loc=%.1f lxc_all=%.1f\n", loc_tot, tot > sum_out
  }
' "$lxc_rows"

echo
echo "=== VM STORAGE (CONFIGURED TOTAL) ==="
if command -v qm >/dev/null 2>&1; then
  printf "%-14s %-22s %-10s %10s %10s %10s %8s  %-10s %s\n" \
    "VMID" "NAME" "STATUS" "TOTAL" "USED" "AVAIL" "USE%" "STORAGE" "DISKS"

  qm list 2>/dev/null | awk 'NR>1 {print $1, $2, $3}' | while read -r vmid name status; do
    cfg=$(qm config "$vmid" 2>/dev/null)
    disk_lines=$(echo "$cfg" | grep -E '^(scsi|sata|virtio|ide)[0-9]+:' | grep -v 'media=cdrom')

    total_g="0.0"
    storages=""
    disks_disp=""
    is_remote=0

    while IFS= read -r line; do
      [ -z "$line" ] && continue
      slot=$(echo "$line" | awk -F': ' '{print $1}')
      spec=$(echo "$line" | awk -F': ' '{print $2}')
      pool=$(echo "$spec" | cut -d':' -f1)
      vol=$(echo "$spec" | cut -d':' -f2 | cut -d',' -f1)
      sz=$(echo "$spec" | grep -oE 'size=[0-9.]+[KMGTP]?' | cut -d'=' -f2)
      sz_g=$(to_gib "${sz:-0G}")
      total_g=$(awk -v a="$total_g" -v b="$sz_g" 'BEGIN { printf "%.1f", a + b }')

      item="${slot}:${vol}(${sz:-?})"
      disks_disp="${disks_disp:+$disks_disp, }${item}"

      if [[ ",$storages," != *",$pool,"* ]]; then
        storages="${storages:+$storages,}$pool"
      fi

      ptype="${pool_type[$pool]:-unknown}"
      if [ "$ptype" = "nfs" ] || [ "$ptype" = "cifs" ]; then
        is_remote=1
      fi
    done <<< "$disk_lines"

    [ -z "$storages" ] && storages="-"
    [ -z "$disks_disp" ] && disks_disp="-"

    printf "%-14s %-22s %-10s %9.1fG %10s %10s %8s  %-10s %s\n" \
      "$vmid" "$name" "$status" "$total_g" "n/a" "-" "-" "$storages" "$disks_disp"

    printf "%s %s\n" "$total_g" "$is_remote" >> "$vm_rows"
  done

  awk -v sum_out="$vm_sum_file" '
    {
      tot += $1
      if ($2 == 0) loc_tot += $1
    }
    END {
      printf "%-14s %-22s %-10s %9.1fG %10s %10s %8s  %-10s %s\n",
        "TOTAL (LOCAL)", "-", "-", loc_tot, "n/a", "-", "-", "local VM", "-"
      printf "%-14s %-22s %-10s %9.1fG %10s %10s %8s  %-10s %s\n",
        "TOTAL (ALL)", "-", "-", tot, "n/a", "-", "-", "all VM", "-"
      printf "SUMMARY vm_loc=%.1f vm_all=%.1f\n", loc_tot, tot > sum_out
    }
  ' "$vm_rows"
fi

echo
echo "=== CAPACITY & PLANNING CHECK (HOST + LOCAL-LVM) ==="
root_lv_g=$(lvs --noheadings --units g -o lv_size pve/root 2>/dev/null | awk '{gsub(/g/,""); printf "%.1f", $1+0}')
swap_lv_g=$(lvs --noheadings --units g -o lv_size pve/swap 2>/dev/null | awk '{gsub(/g/,""); printf "%.1f", $1+0}')
swap_used_g=$(free -m 2>/dev/null | awk '/^Swap:/{printf "%.1f", $3/1024}')

awk -v root_g="${root_lv_g:-0}" -v swap_g="${swap_lv_g:-0}" -v swap_u="${swap_used_g:-0}" '
  NR==FNR { pool[$1] = $2 + 0; has_pool[$1] = 1; next }
  $1=="SUMMARY" {
    for (i=2; i<=NF; i++) {
      split($i, kv, "="); sum[kv[1]] = kv[2] + 0
    }
    next
  }
  END {
    lxc_loc = sum["lxc_loc"] + 0
    vm_loc  = sum["vm_loc"] + 0
    guest_loc = lxc_loc + vm_loc

    printf "%-28s %10s  %s\n", "METRIC", "VALUE", "FORMULA / MEANING"
    printf "%-28s %9.1fG  %s\n", "Host root LV (pve/root)", root_g, sprintf("%.1fG avail on local pool (ISOs/backups/templates)", pool["loc_pool_avail"])
    printf "%-28s %9.1fG  %s\n", "Host swap (used)", swap_u, sprintf("%.1fG total host swap (host-only, not per-guest)", swap_g)

    if (!has_pool["lvm_tot"]) {
      printf "%-28s %10s  %s\n", "local-lvm pool total", "MISSING", "local-lvm not found in pvesm status"
      exit
    }

    lvm_tot = pool["lvm_tot"]
    lvm_used = pool["lvm_used"]
    lvm_avail = pool["lvm_avail"]
    rem_ceiling = lvm_tot - guest_loc
    overcommit_pct = (lvm_tot > 0) ? (guest_loc / lvm_tot) * 100 : 0

    printf "%-28s %9.1fG  %s\n", "local-lvm pool total", lvm_tot, "Thin pool ceiling"
    printf "%-28s %9.1fG  %s\n", "LXC + VM local ceiling", guest_loc, sprintf("%.1fG LXC + %.1fG VM", lxc_loc, vm_loc)
    printf "%-28s %9.1fG  %s\n", "Remaining ceiling (pool-sub)", rem_ceiling, sprintf("%.1fG - %.1fG (%s)", lvm_tot, guest_loc, (rem_ceiling >= 0 ? "headroom left" : "OVER-PROVISIONED"))
    printf "%-28s %9.1fG  %s\n", "Actual thin blocks used", lvm_used, sprintf("%.1fG free thin blocks in pool", lvm_avail)
    printf "%-28s %9.1f%% %s\n", "Ceiling / pool ratio", overcommit_pct, "above 100% = thin overcommit"
  }
' "$pool_metrics" "$lxc_sum_file" "$vm_sum_file"
