#!/usr/bin/env bash
set -u

echo "=== LOAD & CPU ==="
uptime
echo "cores: $(nproc)"
awk '/^cpu / {
  idle=$5; iow=$6; total=0; for(i=2;i<=NF;i++) total+=$i;
  printf "cpu_idle=%.1f%%  iowait=%.1f%%\n", (idle/total)*100, (iow/total)*100
}' /proc/stat

echo
echo "=== THERMALS ==="
found=0
for z in /sys/class/thermal/thermal_zone*/temp; do
  [ -r "$z" ] || continue
  t=$(cat "$z")
  type=$(cat "$(dirname "$z")/type" 2>/dev/null || echo "zone")
  printf "%-18s %.1fC\n" "$type" "$(awk -v v="$t" 'BEGIN{printf "%.1f", v/1000}')"
  found=1
done
[ "$found" -eq 0 ] && echo "No sysfs thermal zones found"

echo
echo "=== TOP CPU PROCESSES ==="
ps -eo pid,ppid,cmd,%cpu,%mem --sort=-%cpu | head -n 8
