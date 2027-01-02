#!/system/bin/sh
# 正常开机 / late-load 兜底：只有用户之前启用过才拉起
MODDIR=${0%/*}
D=/data/adb/battemp_spoof
i=0
while [ "$(getprop sys.boot_completed 2>/dev/null)" != "1" ] && [ $i -lt 60 ]; do
  sleep 2
  i=$((i+1))
done
[ -f "$D/enabled" ] || exit 0
sh "$MODDIR/bin/battempd.sh" start >/dev/null 2>&1