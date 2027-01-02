#!/system/bin/sh
# late-load 重新拿 root 后的兜底：用户之前启用过才拉起
MODDIR=${0%/*}
if [ -f /data/adb/battemp_spoof/enabled ]; then
  sh "$MODDIR/bin/battempd.sh" start >/dev/null 2>&1
fi