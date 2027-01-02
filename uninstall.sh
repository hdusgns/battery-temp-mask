#!/system/bin/sh
MODDIR=${0%/*}
[ -f "$MODDIR/bin/battempd.sh" ] && sh "$MODDIR/bin/battempd.sh" stop >/dev/null 2>&1
rm -rf /data/adb/battemp_spoof