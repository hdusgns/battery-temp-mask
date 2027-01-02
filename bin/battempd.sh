#!/system/bin/sh
# battempd.sh - 温度伪装守护（KernelSU 模块）
# 用法: battempd.sh start|stop|status|toggle|state|set cats <...>|__daemon

D=/data/adb/battemp_spoof
L=$D/labels
TARGETS=$D/targets.list
PIDF=$D/battempd.pid
CONF=$D/config
ENF=$D/enabled
LOG=$D/battemp.log
CATS=$D/cats.conf
CATMAP=$D/cat_map.conf
KEEPMAP=$D/keep_real.conf
CONF_SRC=${0%/*}/../conf
[ -d "$CONF_SRC" ] || CONF_SRC=/data/adb/modules/battery_temp_mask/conf
REAL_SRC=/sys/class/power_supply/battery/temp
FIXED_TEMP=/sys/class/cms_class/fixed_temp
FIXED_BAK=$D/backup/fixed_temp.orig

mkdir -p "$D" "$L" 2>/dev/null

# 映射表与保留表以模块 conf/ 为准，启动时同步到数据目录。
# 内容不同才更新；先写临时文件再 mv 原子替换，避免并发读表读到半截。
sync_tables() {
  for _tbl in cat_map.conf keep_real.conf; do
    [ -f "$CONF_SRC/$_tbl" ] || continue
    cmp -s "$CONF_SRC/$_tbl" "$D/$_tbl" 2>/dev/null && continue
    _tmp="$D/.$_tbl.tmp.$$"
    if cat "$CONF_SRC/$_tbl" > "$_tmp" 2>/dev/null && mv -f "$_tmp" "$D/$_tbl" 2>/dev/null; then
      :
    else
      rm -f "$_tmp" 2>/dev/null
    fi
  done
  [ -f "$CATS" ] || printf 'cpu\ngpu\nchg\nbattery\n' > "$CATS"
}
sync_tables

log() {
  printf '%s %s\n' "$(date '+%m-%d %H:%M:%S')" "$*" >> "$LOG" 2>/dev/null
}

load_conf() {
  FAKE_TEMP_C=30
  LOOP_SECONDS=0.5
  [ -f "$CONF" ] && . "$CONF"
  case "$FAKE_TEMP_C" in ''|*[!0-9]*) FAKE_TEMP_C=30 ;; esac
  if [ "$FAKE_TEMP_C" -lt 15 ] || [ "$FAKE_TEMP_C" -gt 45 ]; then FAKE_TEMP_C=30; fi
  case "$LOOP_SECONDS" in
    0.5|1|2|3|4|5|6|7|8|9|10|15|20|30|60) ;;
    *) LOOP_SECONDS=0.5 ;;
  esac
  SPOOF_CATS="cpu gpu chg battery"
  [ -f "$CATS" ] && SPOOF_CATS=$(tr '\n' ' ' < "$CATS" 2>/dev/null)
  SPOOF_CATS=$(echo "$SPOOF_CATS" | tr -s ' ' | sed 's/^ //;s/ $//')
  [ -n "$SPOOF_CATS" ] || SPOOF_CATS="cpu gpu chg battery"
}

running() {
  [ -f "$PIDF" ] || return 1
  p=$(cat "$PIDF" 2>/dev/null)
  [ -n "$p" ] || return 1
  kill -0 "$p" 2>/dev/null || return 1
  tr '\0' ' ' < "/proc/$p/cmdline" 2>/dev/null | grep -q 'battempd' || return 1
  return 0
}

add_target() {
  src="$1"; unit="$2"
  [ -e "$src" ] || return 0
  case "$src" in
    /sys/devices/virtual/thermal/thermal_zone*/temp) rp="$src" ;;
    *) rp=$(readlink -f "$src" 2>/dev/null) ;;
  esac
  [ -n "$rp" ] && [ -e "$rp" ] || return 0
  ctx=""
  case "$rp" in
    /sys/devices/virtual/thermal/thermal_zone*/temp) ctx=sysfs_thermal ;;
    /sys/devices/platform/*/power_supply/battery/temp) ctx=vendor_sysfs_battery_supply ;;
    /sys/devices/platform/*/power_supply/usb/temp|/sys/devices/platform/*/power_supply/wireless/temp) ctx=vendor_sysfs_usb_supply ;;
    *power_supply/bq_bms/temp|*power_supply/fg_sh366101/temp) ctx=sysfs ;;
    /sys/class/cms_class/*) ctx=debugfs_fuelsummary ;;
    *) ctx=$(ls -Z "$rp" 2>/dev/null | awk '{print $1}' | sed -n 's/^u:object_r:\([^:]*\):s0$/\1/p') ;;
  esac
  [ -n "$ctx" ] || ctx=sysfs
  printf '%s %s %s\n' "$rp" "$unit" "$ctx" >> "$TF"
}

# 保留表：第一个命中的 glob 模式即视为保留项。
# 表缺失或为空时按「全部保留」处理：宁可停止伪装，也不误伪装有保护意义的热区。
is_keep() {
  if [ ! -r "$KEEPMAP" ] || [ ! -s "$KEEPMAP" ]; then return 0; fi
  while read -r _pat || [ -n "$_pat" ]; do
    case "$_pat" in ''|'#'*) continue ;; esac
    case "$1" in
      $_pat) return 0 ;;
    esac
  done < "$KEEPMAP"
  return 1
}

# 分类表：逐行读 <分类> <glob 模式>，未命中归 misc。
cat_of() {
  [ -r "$CATMAP" ] || { echo misc; return 0; }
  while read -r _cls _pat || [ -n "$_cls" ]; do
    case "$_cls" in ''|'#'*) continue ;; esac
    case "$_cls" in
      *'|'*)
        # 兜底：兼容旧数据目录遗留的「分类|前缀」单行格式（前缀语义）
        _pat="${_cls#*\|}*"
        _cls="${_cls%%\|*}" ;;
    esac
    [ -n "$_pat" ] || continue
    case "$1" in
      $_pat) echo "$_cls"; return 0 ;;
    esac
  done < "$CATMAP"
  echo misc
}

discover() {
  TF="$TARGETS.tmp"
  : > "$TF"
  case " $SPOOF_CATS " in
    *" battery "*)
      add_target /sys/class/cms_class/main_batt_temp deci
      add_target /sys/class/cms_class/bat_therm deci
      add_target /sys/class/cms_class/masterbq27426_temp deci
      add_target /sys/class/power_supply/battery/temp deci
      add_target /sys/class/power_supply/bq_bms/temp deci
      add_target /sys/class/power_supply/fg_sh366101/temp deci
      ;;
  esac
  case " $SPOOF_CATS " in
    *" board "*|*" chg "*|*" usb "*)
      add_target /sys/class/cms_class/usb_conn_temp deci
      add_target /sys/class/cms_class/parallel_board_temp deci
      add_target /sys/class/cms_class/fbon_discharge_temp deci
      add_target /sys/class/power_supply/battery/parallel_board_temp deci
      add_target /sys/class/power_supply/usb/temp deci
      add_target /sys/class/power_supply/wireless/temp deci
      ;;
  esac
  for z in /sys/class/thermal/thermal_zone*; do
    [ -e "$z/type" ] || continue
    t=$(cat "$z/type" 2>/dev/null) || continue
    if is_keep "$t"; then continue; fi
    c=$(cat_of "$t")
    [ -n "$c" ] || continue
    case " $SPOOF_CATS " in *" $c "*) ;; *) continue ;; esac
    add_target "/sys/devices/virtual/thermal/${z##*/}/temp" milli
  done
  mv -f "$TF" "$TARGETS" 2>/dev/null
}

setup_labels() {
  awk '{print $3}' "$TARGETS" | sort -u | while read ctx; do
    d="$L/$ctx"
    mkdir -p "$d" 2>/dev/null
    grep -Fq " $d " /proc/mounts && continue
    mount -t tmpfs -o size=1m,context=u:object_r:$ctx:s0 tmpfs "$d" 2>/dev/null \
      || log "tmpfs mount failed: $d ($ctx)"
  done
}

write_fakes() {
  n=0
  while read rp unit ctx; do
    [ -n "$rp" ] || continue
    n=$((n+1))
    f="$L/$ctx/f$n"
    if [ "$unit" = milli ]; then
      v=$((FAKE_TEMP_C * 1000))
      printf '%s\n' "$v" > "$f" 2>/dev/null
      e="${rp%/*}/emul_temp"
      [ -e "$e" ] && printf '%s\n' "$v" > "$e" 2>/dev/null
    else
      v=$((FAKE_TEMP_C * 10))
      printf '%s\n' "$v" > "$f" 2>/dev/null
    fi
  done < "$TARGETS"
  case " $SPOOF_CATS " in *" battery "*) [ -e "$FIXED_TEMP" ] && echo $((FAKE_TEMP_C * 10)) > "$FIXED_TEMP" 2>/dev/null ;; esac
}

ensure_binds() {
  mps=" $(awk '{printf "%s ", $2}' /proc/mounts 2>/dev/null)"
  n=0
  while read rp unit ctx; do
    [ -n "$rp" ] || continue
    n=$((n+1))
    f="$L/$ctx/f$n"
    case "$mps" in *" $rp "*) continue ;; esac
    mount --bind "$f" "$rp" 2>/dev/null || log "bind failed: $rp"
  done < "$TARGETS"
}

cleanup_mounts() {
  mps=" $(awk '{printf "%s ", $2}' /proc/mounts 2>/dev/null)"
  if [ -f "$TARGETS" ]; then
    while read rp unit ctx; do
      [ -n "$rp" ] || continue
      case "$mps" in *" $rp "*) umount "$rp" 2>/dev/null || umount -l "$rp" 2>/dev/null ;; esac
      if [ "$unit" = milli ]; then
        e="${rp%/*}/emul_temp"
        [ -e "$e" ] && echo 0 > "$e" 2>/dev/null
      fi
    done < "$TARGETS"
  fi
  for p in /sys/class/cms_class/main_batt_temp /sys/class/cms_class/bat_therm /sys/class/cms_class/masterbq27426_temp; do
    case "$mps" in *" $p "*) umount "$p" 2>/dev/null || umount -l "$p" 2>/dev/null ;; esac
  done
  for d in "$L"/*; do
    [ -d "$d" ] || continue
    case "$mps" in *" $d "*) umount "$d" 2>/dev/null || umount -l "$d" 2>/dev/null ;; esac
  done
  restore_fixed
}

update_desc() {
  mp="${0%/*}/../module.prop"
  [ -f "$mp" ] || return 0
  if running; then d="🟢 运行中 · ${FAKE_TEMP_C}°C"; else d="⏸️ 已停止"; fi
  cur=$(sed -n 's/^description=//p' "$mp" 2>/dev/null)
  [ "$cur" = "$d" ] && return 0
  sed -i "s/^description=.*/description=$d/" "$mp" 2>/dev/null
}

backup_fixed() {
  [ -e "$FIXED_TEMP" ] || return 0
  [ -f "$FIXED_BAK" ] && return 0
  mkdir -p "$D/backup" 2>/dev/null
  cat "$FIXED_TEMP" > "$FIXED_BAK" 2>/dev/null
}

restore_fixed() {
  [ -e "$FIXED_TEMP" ] || return 0
  if [ -f "$FIXED_BAK" ]; then
    cat "$FIXED_BAK" > "$FIXED_TEMP" 2>/dev/null
    rm -f "$FIXED_BAK"
  fi
}

daemon() {
  # 先登记 pid 并装好 trap：start 能立刻返回，不阻塞 UI 等整个挂载初始化
  echo $$ > "$PIDF"
  trap 'log "daemon stopping"; cleanup_mounts; rm -f "$PIDF"; update_desc; exit 0' TERM INT
  load_conf
  cleanup_mounts
  { exec 8< "$REAL_SRC"; } 2>/dev/null
  # 一次遍历收集所有需要的热区（原来找 6 路要遍历 6 遍，启动很慢）
  ZC=""; ZG=""; ZH=""; ZS=""; BQ=""; BA=""
  for z in /sys/class/thermal/thermal_zone*; do
    case "$(cat "$z/type" 2>/dev/null)" in
      cpu-1-0-0) ZC="$z" ;;
      gpuss-0) ZG="$z" ;;
      chg_ic_therm) ZH="$z" ;;
      tz_shell) ZS="$z" ;;
      quiet_therm) BQ="$z" ;;
      ap_therm) BA="$z" ;;
    esac
  done
  [ -n "$ZC" ] && { exec 9< "$ZC/temp"; } 2>/dev/null
  [ -n "$ZG" ] && { exec 6< "$ZG/temp"; } 2>/dev/null
  [ -n "$ZH" ] && { exec 7< "$ZH/temp"; } 2>/dev/null
  [ -n "$ZS" ] && { exec 5< "$ZS/temp"; } 2>/dev/null
  # 主板真实温度：quiet_therm、ap_therm 两路（只占 fd 3、4），取较大值
  BZ_LIST=""
  if [ -n "$BQ" ]; then { exec 3< "$BQ/temp"; } 2>/dev/null && BZ_LIST="$BZ_LIST $BQ:3"; fi
  if [ -n "$BA" ]; then { exec 4< "$BA/temp"; } 2>/dev/null && BZ_LIST="$BZ_LIST $BA:4"; fi
  printf 'cpu %s\ngpu %s\nchg %s\nshell %s\n' "$ZC" "$ZG" "$ZH" "$ZS" > "$D/realzones.conf" 2>/dev/null
  LAST_CATS=""
  LAST_TEMP=""
  while :; do
    load_conf
    update_desc
    if [ "$SPOOF_CATS" != "$LAST_CATS" ]; then
      cleanup_mounts
      case " $SPOOF_CATS " in *" battery "*) backup_fixed ;; esac
      discover
      setup_labels
      LAST_CATS="$SPOOF_CATS"
      LAST_TEMP=""
      log "cats applied: $SPOOF_CATS"
    fi
    if [ "$FAKE_TEMP_C" != "$LAST_TEMP" ]; then
      write_fakes
      ensure_binds
      LAST_TEMP="$FAKE_TEMP_C"
    fi
    sample_reals
    state > "$D/uistate.tmp" 2>/dev/null && mv -f "$D/uistate.tmp" "$D/uistate" 2>/dev/null
    sleep "$LOOP_SECONDS"
  done
}

start_fan() {
  fe=$(cat "$D/fan.enabled" 2>/dev/null | tr -d ' \r\n')
  [ "$fe" = "0" ] && return 0
  fp="$D/fanctl.pid"
  fsh="${0%/*}/fanctl.sh"
  [ -f "$fsh" ] || return 0
  if [ -f "$fp" ]; then
    p=$(cat "$fp" 2>/dev/null)
    if [ -n "$p" ] && kill -0 "$p" 2>/dev/null && tr '\0' ' ' < "/proc/$p/cmdline" 2>/dev/null | grep -q fanctl; then
      # 通过脚本 inode 判断正在运行的 fanctl 是否就是当前文件：模块更新替换目录后，
      # 旧进程仍持有已删除的旧脚本 inode，必须重启才能用上新逻辑，不能直接复用。
      cur_id=$(stat -L -c %d:%i "$fsh" 2>/dev/null)
      [ -z "$cur_id" ] && return 0
      same=0
      for fd in 0 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
        rid=$(stat -L -c %d:%i "/proc/$p/fd/$fd" 2>/dev/null)
        if [ "$rid" = "$cur_id" ]; then same=1; break; fi
      done
      [ "$same" = "1" ] && return 0
      kill -TERM "$p" 2>/dev/null
      i=0
      while [ $i -lt 15 ] && kill -0 "$p" 2>/dev/null; do sleep 0.1; i=$((i+1)); done
      kill -0 "$p" 2>/dev/null && kill -9 "$p" 2>/dev/null
      rm -f "$fp" 2>/dev/null
    fi
  fi
  if command -v setsid >/dev/null 2>&1; then
    setsid sh "$fsh" </dev/null >/dev/null 2>&1 &
  else
    nohup sh "$fsh" </dev/null >/dev/null 2>&1 &
  fi
}

stop_fan() {
  fp="$D/fanctl.pid"
  if [ -f "$fp" ]; then
    p=$(cat "$fp" 2>/dev/null)
    [ -n "$p" ] && kill -TERM "$p" 2>/dev/null
    i=0
    while [ $i -lt 10 ] && kill -0 "$p" 2>/dev/null; do sleep 0.1; i=$((i+1)); done
  fi
  # fanctl 可能已被强杀，兜底恢复被它冻结的原厂温控
  ef="$D/fan.engine_stopped"
  if [ -f "$ef" ]; then
    ep=$(cat "$ef" 2>/dev/null | tr -d ' \r\n'); rm -f "$ef"
    case "$ep" in ''|*[!0-9]*) ;; *) st=$(awk '{print $3}' "/proc/$ep/stat" 2>/dev/null); case "$st" in T|t) kill -CONT "$ep" 2>/dev/null ;; esac ;; esac
  fi
  rm -f "$fp"
  [ -e /dev/fanpwm ] && printf 0 > /dev/fanpwm 2>/dev/null
  echo "duty=0 mode=off rpm=0 t=0 daemon=0" > "$D/fan.status" 2>/dev/null
}

fanstate() {
  if [ -f "$D/fan.status" ]; then cat "$D/fan.status" 2>/dev/null; fi
  sw=$(settings get secure vivo_cooling_fan_switch_state 2>/dev/null | tr -d '\r\n')
  sel=$(settings get secure vivo_cooling_fan_mode_selection 2>/dev/null | tr -d '\r\n')
  case "$sw" in ''|null|*[!0-9]*) sw=1 ;; esac
  case "$sel" in ''|null|*[!0-9]*) sel=50 ;; esac
  echo "sw=$sw sel=$sel"
}

# 模块风扇开关：on=模块接管（启动 fanctl），off=停止 fanctl 把风扇交还系统
fan_ctl() {
  case "$1" in
    on)
      echo 1 > "$D/fan.enabled"
      # 打开模块风扇控制：滑块默认回到智能档 60%，系统开关打开、档位设为智能(50)
      printf '60\n' > "$D/fan.slider.tmp" 2>/dev/null && mv -f "$D/fan.slider.tmp" "$D/fan.slider" 2>/dev/null
      echo 50 > "$D/fan.sel_written" 2>/dev/null
      settings put secure vivo_cooling_fan_switch_state 1 >/dev/null 2>&1
      settings put secure vivo_cooling_fan_mode_selection 50 >/dev/null 2>&1
      start_fan ;;
    off) echo 0 > "$D/fan.enabled"; stop_fan ;;
    *) echo "usage: $0 fan on|off"; return 1 ;;
  esac
  if [ "$1" = "on" ]; then
    i=0
    while [ $i -lt 15 ]; do
      fp="$D/fanctl.pid"
      if [ -f "$fp" ] && kill -0 "$(cat "$fp" 2>/dev/null)" 2>/dev/null; then break; fi
      sleep 0.1; i=$((i+1))
    done
  fi
  if [ -f "$D/fanctl.pid" ] && kill -0 "$(cat "$D/fanctl.pid" 2>/dev/null)" 2>/dev/null; then
    echo "fan=on daemon=1"
  else
    echo "fan=off daemon=0"
  fi
}

start() {
  load_conf
  if running; then
    echo "already running (pid $(cat "$PIDF"))"
    echo 1 > "$ENF"
    update_desc
    start_fan
    return 0
  fi
  update_desc
  rm -f "$PIDF"
  if command -v setsid >/dev/null 2>&1; then
    setsid sh "$0" __daemon >/dev/null 2>&1 < /dev/null &
  else
    nohup sh "$0" __daemon >/dev/null 2>&1 < /dev/null &
  fi
  i=0
  while [ $i -lt 25 ]; do
    sleep 0.2
    running && break
    i=$((i+1))
  done
  if running; then
    echo 1 > "$ENF"
    state > "$D/uistate.tmp" 2>/dev/null && mv -f "$D/uistate.tmp" "$D/uistate" 2>/dev/null
    echo "已启用：温度伪装为 ${FAKE_TEMP_C}.0°C（cats=${SPOOF_CATS}，pid $(cat "$PIDF")）"
    update_desc
    start_fan
    return 0
  else
    echo "启动失败，请查看 $LOG"
    return 1
  fi
}

stop() {
  if running; then
    p=$(cat "$PIDF" 2>/dev/null)
    kill -TERM "$p" 2>/dev/null
    i=0
    while [ $i -lt 25 ] && kill -0 "$p" 2>/dev/null; do sleep 0.2; i=$((i+1)); done
    kill -0 "$p" 2>/dev/null && kill -9 "$p" 2>/dev/null
    sleep 0.2
  fi
  cleanup_mounts
  rm -f "$PIDF" "$ENF" "$D/uistate"
  update_desc
  echo "已停止：温度恢复真实值"
}

find_zone() {
  for z in /sys/class/thermal/thermal_zone*; do
    [ "$(cat "$z/type" 2>/dev/null)" = "$1" ] && { echo "$z"; return 0; }
  done
  return 1
}

sample_reals() {
  _out=""
  for spec in "cpu:$ZC:9" "gpu:$ZG:6" "chg:$ZH:7" "shell:$ZS:5"; do
    k=${spec%%:*}; rest=${spec#*:}; z=${rest%%:*}; fd=${rest#*:}
    v=""
    if [ -n "$z" ]; then
      on=0
      case " $SPOOF_CATS " in *" $k "*) on=1 ;; esac
      if [ "$on" = "1" ] && [ -e "$z/emul_temp" ]; then
        echo 0 > "$z/emul_temp" 2>/dev/null
        v=$(cat "/proc/$$/fd/$fd" 2>/dev/null)
        [ -z "$v" ] && v=$(cat "$z/temp" 2>/dev/null)
        echo $((FAKE_TEMP_C * 1000)) > "$z/emul_temp" 2>/dev/null
      else
        v=$(cat "$z/temp" 2>/dev/null)
      fi
    fi
    [ -z "$v" ] && v=0
    _out="${_out}${k}=$((v / 100))
"
  done
  vb=$(cat "/proc/$$/fd/8" 2>/dev/null)
  case "$vb" in ''|*[!0-9]*) vb=0 ;; esac
  _out="${_out}batt=$vb
"
  bmax=0
  for spec in $BZ_LIST; do
    z=${spec%:*}; fd=${spec##*:}
    on=0
    case " $SPOOF_CATS " in *" board "*) on=1 ;; esac
    if [ "$on" = "1" ] && [ -e "$z/emul_temp" ]; then
      echo 0 > "$z/emul_temp" 2>/dev/null
      v=$(cat "/proc/$$/fd/$fd" 2>/dev/null)
      [ -z "$v" ] && v=$(cat "$z/temp" 2>/dev/null)
      echo $((FAKE_TEMP_C * 1000)) > "$z/emul_temp" 2>/dev/null
    else
      v=$(cat "/proc/$$/fd/$fd" 2>/dev/null)
      [ -z "$v" ] && v=$(cat "$z/temp" 2>/dev/null)
    fi
    case "$v" in ''|*[!0-9-]*) v=0 ;; esac
    if [ "$v" -gt "$bmax" ]; then bmax=$v; fi
  done
  _out="${_out}board=$((bmax / 100))
"
  printf '%s' "$_out" > "$D/realtemps.tmp" 2>/dev/null && mv -f "$D/realtemps.tmp" "$D/realtemps" 2>/dev/null
}

state() {
  load_conf
  if running; then echo "running=1"; else echo "running=0"; fi
  echo "temp=$FAKE_TEMP_C"
  echo "cats=$SPOOF_CATS"
  v=$(cat /sys/class/power_supply/battery/temp 2>/dev/null)
  echo "battery=${v:-0}"
  real="$v"
  if running; then
    p=$(cat "$PIDF" 2>/dev/null)
    r2=$(cat "/proc/$p/fd/8" 2>/dev/null)
    [ -n "$r2" ] && real="$r2"
  fi
  echo "real=${real:-0}"
  RC=""; RG=""; RH=""; RS=""; RB=""
  if [ -f "$D/realtemps" ]; then
    while IFS='=' read -r k v; do
      case "$k" in cpu) RC="$v";; gpu) RG="$v";; chg) RH="$v";; shell) RS="$v";; board) RB="$v";; esac
    done < "$D/realtemps"
  fi
  echo "real_cpu=${RC:-0}"
  echo "real_gpu=${RG:-0}"
  echo "real_chg=${RH:-0}"
  echo "real_shell=${RS:-0}"
  echo "real_board=${RB:-0}"
  v=$(cat /sys/class/cms_class/main_batt_temp 2>/dev/null)
  echo "cms=${v:-0}"
  n=$(wc -l < "$TARGETS" 2>/dev/null | tr -d ' ')
  echo "nodes=${n:-0}"
}

set_cats() {
  [ -n "$1" ] || { load_conf; echo "cats=$SPOOF_CATS"; return 0; }
  tmps="$CATS.tmp.$$"
  : > "$tmps"
  for c in "$@"; do
    printf '%s\n' "$c" >> "$tmps"
  done
  mv -f "$tmps" "$CATS" 2>/dev/null
  load_conf
  echo "cats=$SPOOF_CATS"
}

case "$1" in
  state) state ;;
  fanstate) fanstate ;;
  fan) fan_ctl "$2" ;;
  start) start ;;
  stop) stop ;;
  status)
    if running; then echo "running (pid $(cat "$PIDF"))"; else echo "stopped"; fi
    ;;
  toggle) if running; then stop; else start; fi ;;
  set)
    if [ "$2" = "cats" ]; then shift 2; set_cats "$@"; else echo "usage: $0 set cats <c1 c2 ...>"; fi
    ;;
  __daemon) daemon ;;
  *) echo "usage: $0 start|stop|status|toggle|state|set cats" ;;
esac