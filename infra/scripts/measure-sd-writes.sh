#!/bin/sh
# Measures what writes to a node's SD card (mmcblk0), to decide which wear
# reduction is worth it. Installs iotop and fatrace if missing; otherwise
# changes nothing.
#
# Usage, from your laptop (default 10 minutes of sampling, here 20):
#   ssh raspberrypi4b 'sudo sh -s 1200' < infra/scripts/measure-sd-writes.sh | tee .local/pi4-writes.txt
set -eu
SECONDS_TO_SAMPLE="${1:-600}"
DEV="${DEV:-mmcblk0}"
sectors_written() { awk '{print $7}' /sys/block/$DEV/stat; }   # field 7: sectors written (512 B)
writes_done()     { awk '{print $5}' /sys/block/$DEV/stat; }   # field 5: write requests completed

echo "===== since boot ====="
up=$(awk '{print int($1)}' /proc/uptime)
awk -v s="$(sectors_written)" -v w="$(writes_done)" -v up="$up" 'BEGIN {
  gb = s*512/1e9; days = up/86400
  printf "uptime %.1f days, written %.2f GB, %.2f GB/day, %d write requests, avg %.1f KiB/request\n",
         days, gb, gb/days, w, (w ? s*512/1024/w : 0) }'
df -h / | tail -1

for pkg in iotop fatrace; do
  command -v "$pkg" >/dev/null || {
    apt-get update -qq >/dev/null; DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "$pkg" >/dev/null; }
done

echo
echo "===== sampling for ${SECONDS_TO_SAMPLE}s ====="
s0=$(sectors_written); w0=$(writes_done)
tmp=$(mktemp -d)
# Which files are written (only on the SD card's filesystem: -c = current mount)
( cd / && timeout "$SECONDS_TO_SAMPLE" fatrace -c -f W > "$tmp/fatrace" 2>/dev/null ) &
# Which processes write, accumulated over the whole sample
timeout "$((SECONDS_TO_SAMPLE + 60))" iotop -b -o -a -P -k -qqq -d "$SECONDS_TO_SAMPLE" -n 2 > "$tmp/iotop" 2>/dev/null || true
wait
s1=$(sectors_written); w1=$(writes_done)
awk -v s="$((s1 - s0))" -v w="$((w1 - w0))" -v t="$SECONDS_TO_SAMPLE" 'BEGIN {
  mb = s*512/1e6
  printf "written %.1f MB in %ds -> %.2f GB/day, %d write requests, avg %.1f KiB/request\n",
         mb, t, mb/t*86400/1000, w, (w ? s*512/1024/w : 0) }'

echo
echo "===== top writing processes (KiB written during the sample) ====="
# Columns: PID PRIO USER READ K WRITE K SWAPIN % IO % COMMAND (accumulated)
sort -k6 -g -r "$tmp/iotop" | awk '!seen[$1]++' | head -15

echo
echo "===== top written directories (write events) ====="
# fatrace lines: "process(pid): W /path/to/file"
sed -n 's/^\([^(]*\)([0-9]*): [A-Z+]* \(.*\)$/\2/p' "$tmp/fatrace" \
  | sed -E 's#/[^/]*$##; s#^(/[^/]+/[^/]+/[^/]+/[^/]+).*#\1#' | sort | uniq -c | sort -rn | head -20

echo
echo "===== top writing processes by file events ====="
sed -n 's/^\([^(]*\)([0-9]*): .*$/\1/p' "$tmp/fatrace" | sort | uniq -c | sort -rn | head -10
rm -rf "$tmp"
