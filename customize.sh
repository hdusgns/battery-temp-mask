#!/system/bin/sh
MODPATH=${0%/*}
[ -n "$MODPATH" ] || MODPATH=$PWD
chmod 755 "$MODPATH/bin/battempd.sh" 2>/dev/null
chmod 755 "$MODPATH/action.sh" "$MODPATH/service.sh" "$MODPATH/late-load.sh" 2>/dev/null
mkdir -p /data/adb/battemp_spoof 2>/dev/null
if [ ! -f /data/adb/battemp_spoof/config ]; then
  printf 'FAKE_TEMP_C=30\nLOOP_SECONDS=2\n' > /data/adb/battemp_spoof/config
fi
# 后台引导：等 ksud 解压完，把模块内的 promote.sh 复制到持久目录并执行
cat > /data/adb/battemp_spoof/promote_boot.sh <<'BOOT_EOF'
#!/system/bin/sh
D=/data/adb/battemp_spoof
UPD=/data/adb/modules_update/battery_temp_mask
i=0
while [ $i -lt 80 ]; do
  [ -f "$UPD/bin/promote.sh" ] && [ -f "$UPD/module.prop" ] && break
  sleep 0.5
  i=$((i+1))
done
[ -f "$UPD/bin/promote.sh" ] || exit 0
cp -f "$UPD/bin/promote.sh" "$D/promote_run.sh" 2>/dev/null || exit 0
chmod 755 "$D/promote_run.sh" 2>/dev/null
exec sh "$D/promote_run.sh"
BOOT_EOF
chmod 755 /data/adb/battemp_spoof/promote_boot.sh 2>/dev/null
if command -v setsid >/dev/null 2>&1; then
  setsid sh /data/adb/battemp_spoof/promote_boot.sh </dev/null >/dev/null 2>&1 &
else
  nohup sh /data/adb/battemp_spoof/promote_boot.sh </dev/null >/dev/null 2>&1 &
fi
echo "温度伪装已安装；后台会自动生效，无需重启。"