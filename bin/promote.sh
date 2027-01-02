#!/system/bin/sh
# promote.sh - 把 KernelSU 暂存到 modules_update 的本模块文件无重启生效
# KernelSU 安装/更新会把新文件放到 /data/adb/modules_update/<id> 并给旧模块打 update 标记；
# 本脚本由 customize.sh 在安装时后台拉起，等 ksud 解压完成后自动把新目录换到位，
# 并用新脚本重启守护，使管理器刷新后直接显示新版本、不再“待重启”。
ID=battery_temp_mask
MOD=/data/adb/modules/$ID
UPD=/data/adb/modules_update/$ID
D=/data/adb/battemp_spoof
LOG=$D/promote.log
mkdir -p "$D" 2>/dev/null
exec >>"$LOG" 2>&1
log() { echo "$(date '+%m-%d %H:%M:%S') $*"; }

LOCK=$D/promote.lock
if ! mkdir "$LOCK" 2>/dev/null; then
  op=$(cat "$LOCK/pid" 2>/dev/null)
  if [ -n "$op" ] && kill -0 "$op" 2>/dev/null; then
    log "another promote running (pid $op), skip"
    exit 0
  fi
  rm -rf "$LOCK" 2>/dev/null
  mkdir "$LOCK" 2>/dev/null || exit 0
fi
echo $$ > "$LOCK/pid"
trap 'rm -rf "$LOCK" 2>/dev/null' EXIT INT TERM

# 等 ksud 把新模块完整解压到 modules_update（customize.sh 阶段可能还没解压完）
i=0
while [ $i -lt 80 ]; do
  if [ -f "$UPD/module.prop" ] && [ -f "$UPD/bin/battempd.sh" ] && [ -f "$UPD/bin/fanctl.sh" ] && [ -f "$UPD/bin/promote.sh" ] && [ -f "$UPD/webroot/app.js" ] && [ -f "$UPD/conf/cat_map.conf" ] && [ -f "$UPD/conf/keep_real.conf" ]; then
    break
  fi
  sleep 0.5
  i=$((i+1))
done
if [ ! -f "$UPD/module.prop" ] || [ ! -f "$UPD/bin/battempd.sh" ] || [ ! -f "$UPD/bin/promote.sh" ] || [ ! -f "$UPD/conf/cat_map.conf" ] || [ ! -f "$UPD/conf/keep_real.conf" ]; then
  log "no staged update, skip"
  exit 0
fi
# 等 2 秒确保 ksud 写盘收尾完成
sleep 2

log "staged update found: $(grep -E '^(version|versionCode)=' "$UPD/module.prop" | tr '\n' ' ')"

# 记录旧状态
was_running=0
was_enabled=0
[ -f "$D/enabled" ] && was_enabled=1
if [ -f "$MOD/bin/battempd.sh" ]; then
  sh "$MOD/bin/battempd.sh" state 2>/dev/null | grep -q '^running=1' && was_running=1
fi
log "old state: running=$was_running enabled=$was_enabled"

# 停掉旧守护（恢复真实温度/停风扇）
if [ -f "$MOD/bin/battempd.sh" ]; then
  sh "$MOD/bin/battempd.sh" stop >/dev/null 2>&1
fi

# 用暂存目录替换模块目录（旧目录里的 update 标记随之清除）
rm -rf "$MOD.tmp" 2>/dev/null
if mv "$UPD" "$MOD.tmp" 2>/dev/null; then
  rm -rf "$MOD"
  mv "$MOD.tmp" "$MOD" 2>/dev/null
  log "promoted staged update to $MOD"
else
  mkdir -p "$MOD.tmp"
  cp -rf "$UPD/." "$MOD.tmp/" 2>/dev/null
  rm -rf "$MOD"
  mv "$MOD.tmp" "$MOD" 2>/dev/null
  rm -rf "$UPD" 2>/dev/null
  log "promoted staged update to $MOD (copy fallback)"
fi
chmod 755 "$MOD/action.sh" "$MOD/service.sh" "$MOD/late-load.sh" "$MOD/bin/battempd.sh" "$MOD/bin/fanctl.sh" "$MOD/bin/promote.sh" 2>/dev/null
chmod 644 "$MOD/module.prop" "$MOD/webroot/"* 2>/dev/null
rm -f "$MOD/update" 2>/dev/null
rmdir "$UPD" 2>/dev/null

# 之前开着就立刻用新脚本拉起
if [ "$was_running" = "1" ] || [ "$was_enabled" = "1" ]; then
  sh "$MOD/bin/battempd.sh" start >/dev/null 2>&1
  log "restarted daemons: $(sh "$MOD/bin/battempd.sh" state 2>/dev/null | head -2 | tr '\n' ' ')"
else
  log "module was stopped, left stopped"
fi
# 防止 ksud 收尾较慢又把 update 标记写回
sleep 1
rm -f "$MOD/update" 2>/dev/null
rm -rf "$UPD" 2>/dev/null
log "promote done: $(grep -E '^(version|versionCode|author)=' "$MOD/module.prop" 2>/dev/null | tr '\n' ' ')"