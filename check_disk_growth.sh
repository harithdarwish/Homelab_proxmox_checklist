#!/usr/bin/env bash
set -u

VMID="${VMID:-111}"
SNAP_DIR="/root/checklist"
SNAP_FILE="${SNAP_DIR}/disk_growth_${VMID}.snap"

to_gib() {
  awk -v v="${1:-0}" 'BEGIN { printf "%.2f", v / 1073741824 }'
}

collect() {
  local vmid="$1"
  local status cfg size_cfg tot_b used_b avail_b use_pct
  local pool_tot_k pool_used_k pool_avail_k ts

  status=$(pct status "$vmid" 2>/dev/null | awk '{print $2}')
  if [ -z "$status" ]; then
    echo "VMID ${vmid} not found" >&2
    return 1
  fi

  cfg=$(pct config "$vmid" 2>/dev/null)
  size_cfg=$(echo "$cfg" | awk -F': ' '/^rootfs:/{print $2}' | grep -oE 'size=[^,]+' | cut -d= -f2)

  if [ "$status" = "running" ]; then
    read -r tot_b used_b avail_b use_pct < <(pct exec "$vmid" -- df -B1 / 2>/dev/null | awk 'NR==2{print $2, $3, $4, $5}')
  else
    tot_b=$(numfmt --from=iec "${size_cfg:-0G}" 2>/dev/null || echo 0)
    used_b=0
    avail_b="$tot_b"
    use_pct="0%"
  fi

  tot_g=$(to_gib "${tot_b:-0}")
  used_g=$(to_gib "${used_b:-0}")
  avail_g=$(to_gib "${avail_b:-0}")

  read -r pool_tot_k pool_used_k pool_avail_k < <(pvesm status 2>/dev/null | awk '$1=="local-lvm"{print $4, $5, $6}')
  lvm_tot_g=$(awk -v v="${pool_tot_k:-0}" 'BEGIN{printf "%.1f", v/1048576}')
  lvm_used_g=$(awk -v v="${pool_used_k:-0}" 'BEGIN{printf "%.1f", v/1048576}')
  lvm_avail_g=$(awk -v v="${pool_avail_k:-0}" 'BEGIN{printf "%.1f", v/1048576}')

  ts=$(date "+%Y-%m-%d %H:%M:%S %Z")
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
    "$ts" "$status" "${size_cfg:-?}" "$tot_g" "$used_g" "$avail_g" "$use_pct" \
    "$lvm_tot_g" "$lvm_used_g" "$lvm_avail_g"
}

show_row() {
  local label="$1" line="$2"
  local ts status size_cfg tot_g used_g avail_g use_pct lvm_tot_g lvm_used_g lvm_avail_g
  IFS=$'\t' read -r ts status size_cfg tot_g used_g avail_g use_pct lvm_tot_g lvm_used_g lvm_avail_g <<< "$line"
  printf '%-10s %-19s %-8s %-8s %9s %9s %9s %8s %10s %10s %10s\n' \
    "$label" "$ts" "$status" "$size_cfg" "${tot_g}G" "${used_g}G" "${avail_g}G" "$use_pct" \
    "${lvm_tot_g}G" "${lvm_used_g}G" "${lvm_avail_g}G"
}

header() {
  printf '%-10s %-19s %-8s %-8s %9s %9s %9s %8s %10s %10s %10s\n' \
    "SNAPSHOT" "TIME" "STATUS" "CFG" "ROOT_TOT" "USED" "AVAIL" "USE%" "LVM_TOT" "LVM_USED" "LVM_AVAIL"
}

action="${1:-compare}"
current=$(collect "$VMID") || exit 1

case "$action" in
  save|--save)
    mkdir -p "$SNAP_DIR"
    printf '%s\n' "$current" > "$SNAP_FILE"
    echo "=== SAVED BEFORE SNAPSHOT: CT ${VMID} ==="
    header
    show_row "BEFORE" "$current"
    ;;
  reset|--reset)
    rm -f "$SNAP_FILE"
    echo "Snapshot ${SNAP_FILE} cleared"
    ;;
  compare|--compare)
    echo "=== DISK SPACE CHECK: CT ${VMID} (test1) ==="
    header
    if [ -f "$SNAP_FILE" ]; then
      show_row "BEFORE" "$(head -n 1 "$SNAP_FILE")"
    else
      echo "No saved before-snapshot yet (run: $0 --save)"
    fi
    show_row "NOW" "$current"

    if [ -f "$SNAP_FILE" ]; then
      echo
      echo "=== DELTA (NOW - BEFORE) ==="
      IFS=$'\t' read -r _ _ _ b_tot b_used b_avail _ _ _ b_lvm_avail <<< "$(head -n 1 "$SNAP_FILE")"
      IFS=$'\t' read -r _ _ _ n_tot n_used n_avail _ _ _ n_lvm_avail <<< "$current"
      printf '%-14s %10s %10s %10s\n' "METRIC" "BEFORE" "NOW" "DELTA"
      awk -v bt="$b_tot" -v bu="$b_used" -v ba="$b_avail" -v nt="$n_tot" -v nu="$n_used" -v na="$n_avail" -v la="$b_lvm_avail" -v ca="$n_lvm_avail" \
        'BEGIN {
          printf "%-14s %9.1fG %9.1fG %+9.1fG\n", "Root total", bt, nt, nt-bt
          printf "%-14s %9.1fG %9.1fG %+9.1fG\n", "Root used", bu, nu, nu-bu
          printf "%-14s %9.1fG %9.1fG %+9.1fG\n", "Root avail", ba, na, na-ba
          printf "%-14s %9.1fG %9.1fG %+9.1fG\n", "LVM avail", la, ca, ca-la
        }'
    fi
    ;;
  *)
    echo "Usage: $0 [--save|--compare|--reset] (VMID env override, default 111)" >&2
    exit 1
    ;;
esac
