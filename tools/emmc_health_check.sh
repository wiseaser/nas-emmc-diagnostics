#!/bin/bash
# emmc_health_check.sh - read-only eMMC health & write-rate check.
#
# Works on any Linux device with an eMMC (mmcblk*). Makes no changes.
#
# Usage:  sudo ./emmc_health_check.sh [device]      (default: mmcblk0)
#
# Requires:  /sys mounted (always), optionally mmc-utils for the raw EXT_CSD dump.

set -u
DEV="${1:-mmcblk0}"
SYS="/sys/block/${DEV}"
[ -d "$SYS" ] || { echo "no such block device: $SYS" >&2; exit 1; }

hr() { printf '%s\n' "------------------------------------------------------------"; }
hd() { printf '\n== %s ==\n' "$1"; }

# --- 1. lifetime ------------------------------------------------------------
hd "1. eMMC lifetime (JEDEC EXT_CSD via sysfs)"
if [ -r "$SYS/device/life_time" ]; then
    lt=$(cat "$SYS/device/life_time")
    echo "  life_time      : $lt"
    echo "    TYP_A (user area) = $(echo "$lt" | awk '{print $1}')"
    echo "    TYP_B (sys area)  = $(echo "$lt" | awk '{print $2}')"
    echo "    meaning: 0x01=0-10%  0x02=10-20%  0x03=20-30% ... 0x0A=90-100%  0x0B=over"
    pe=$(cat "$SYS/device/pre_eol_info" 2>/dev/null || echo "?")
    echo "  pre_eol_info   : $pe   (0x01=Normal, 0x02=Warning >=80% spare used, 0x03=Urgent)"
else
    echo "  (life_time not exported by this kernel)"
fi
for f in name date manfid; do
    [ -r "$SYS/device/$f" ] && printf '  %-14s : %s\n' "$f" "$(cat "$SYS/device/$f")"
done

# --- 2. cumulative writes ---------------------------------------------------
hd "2. Cumulative writes"
sw=$(awk '{print $7}' "$SYS/stat")
echo "  device sectors_written (since last boot): $sw  = $(awk -v s="$sw" 'BEGIN{printf "%.2f GB", s*512/1073741824}')"
up=$(awk '{print $1}' /proc/uptime)
awk -v s="$sw" -v u="$up" 'BEGIN{
  gb=s*512/1073741824; d=u/86400;
  printf "  uptime %.2f days -> average %.2f GB/day\n", d, gb/d;
  printf "  projected per year: %.0f GB (%.2f TB)\n", gb/d*365, gb/d*365/1024;
}'

# --- 3. per-partition -------------------------------------------------------
hd "3. Per-partition write distribution (since last boot)"
for p in "$SYS"/${DEV}p* "$SYS"/${DEV}boot*; do
    [ -f "$p/stat" ] || continue
    n=$(basename "$p"); s=$(awk '{print $7}' "$p/stat")
    [ -z "$s" ] && continue
    m=$(findmnt -no TARGET "$p" 2>/dev/null || echo "-")
    printf '  %-16s %10.2f GB   %s\n' "$n" "$(awk -v x="$s" 'BEGIN{print x*512/1073741824}')" "$m"
done

# --- 4. live rate -----------------------------------------------------------
hd "4. Live write rate (60s sample)"
sw0=$(awk '{print $7}' "$SYS/stat"); t0=$(date +%s)
sleep 60
sw1=$(awk '{print $7}' "$SYS/stat"); t1=$(date +%s)
awk -v a="$sw0" -v b="$sw1" -v d="$((t1-t0))" 'BEGIN{
  w=(b-a)*512;
  printf "  %.2f MB in %d s -> %.4f MB/s -> %.2f GB/day -> %.0f GB/year\n",
         w/1048576, d, w/d/1048576, w/d/1048576*86400/1024, w/d/1048576*86400*365/1024;
}'

# --- 5. per-second burst profile -------------------------------------------
hd "5. Per-second burst profile (30s, shows periodic jobs)"
prev=$(awk '{print $7}' "$SYS/stat")
for i in $(seq 1 30); do
    cur=$(awk '{print $7}' "$SYS/stat")
    d=$(( (cur - prev) * 512 ))
    if [ "$d" -gt 5242880 ]; then
        printf '  %s  %8.1f MB\n' "$(date +%H:%M:%S)" "$(awk -v x="$d" 'BEGIN{print x/1048576}')"
    fi
    prev=$cur
    sleep 1
done
echo "  (nothing above 5 MB/s means no large burst tasks)"

# --- 6. hardware errors -----------------------------------------------------
hd "6. eMMC hardware errors"
n=$(dmesg 2>/dev/null | grep -i "mmc" | grep -viE 'EXT4-fs|intel_hid|pmt_class|int3400' \
      | grep -icE 'error|timeout|reset|crc|uncorrect|fail')
echo "  matching dmesg lines: $n"
if [ "$n" != "0" ]; then
    dmesg | grep -i "mmc" | grep -viE 'EXT4-fs|intel_hid|pmt_class|int3400' \
           | grep -iE 'error|timeout|reset|crc|uncorrect|fail' | head -20
fi

# --- 7. device age ----------------------------------------------------------
hd "7. Device age cross-check"
if [ -r /etc/machine-id ]; then
    printf '  /etc/machine-id (created on first boot) : %s\n' "$(stat -c %y /etc/machine-id)"
fi
if [ -r /var/log/wtmp ]; then
    echo "  wtmp first record: $(last -F 2>/dev/null | tail -1)"
fi
for d in /dev/sd? /dev/nvme?n1; do
    [ -b "$d" ] || continue
    command -v smartctl >/dev/null || break
    out=$(smartctl -A "$d" 2>/dev/null | awk -F: '/Power_On_Hours/{gsub(/^ +/,"",$2); print $2; exit}')
    [ -n "$out" ] && printf '  %-12s power-on hours: %s\n' "$d" "$out"
done

# --- 8. filesystem-level counter (optional) --------------------------------
hd "8. Filesystem lifetime counters (ext4, survives reboot)"
for p in "$SYS"/${DEV}p*; do
    [ -b "$p" ] || continue
    v=$(dumpe2fs -h "$p" 2>/dev/null | awk -F': *' '/Lifetime writes/{print $2}')
    [ -n "$v" ] && printf '  %-16s lifetime writes: %s\n' "$(basename "$p")" "$v"
done

# --- 9. raw EXT_CSD (optional) ---------------------------------------------
hd "9. Raw EXT_CSD (needs mmc-utils)"
if command -v mmc >/dev/null 2>&1; then
    mmc extcsd read "/dev/${DEV}" 2>/dev/null | grep -iE 'LIFE_TIME|PRE_EOL|CID|CACHE_SIZE' | sed 's/^/  /'
else
    echo "  (mmc-utils not installed - sysfs above is equivalent)"
fi

echo
echo "Reminder: the 'Lifetime writes' filesystem counter only sees writes that"
echo "go through the filesystem. Raw block I/O and page-cache writeback are NOT"
echo "counted there - always cross-check against the block device counter."
