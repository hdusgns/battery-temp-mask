#!/system/bin/sh
# fanctl.sh —— 风扇守护：滑块位置 → /dev/fanpwm 占空比，同时同步系统三档设置
#
# 滑块位置 p 取 0~100，分三段处理：
#   p <= 40         静音段：占空比随 p 线性从 0 升到 35%，系统档位记为 sel=0
#   40 < p <= 60    智能段：按实时温度曲线换算，系统档位记为 sel=50
#   p > 60          极速段：从曲线值线性拉到 100%，系统档位记为 sel=100
# 系统侧（设置/游戏空间）改动档位时，滑块会被重置到与该档对应的刻度（40 / 60 / 100）。
D=/data/adb/battemp_spoof
RT=$D/realtemps
SECCACHE=$D/fan.settings
SLIDER=$D/fan.slider
SELW=$D/fan.sel_written
PIDF=$D/fanctl.pid
STF=$D/fan.status
FAN=/dev/fanpwm
LOG=$D/fan.log
# CPU/GPU 主曲线（温度°C:占空比%）：约 40.2°C 起转，70°C 满转
CURVE_SOC="40:0,44:25,50:45,56:65,64:85,70:100"
# 主板余热曲线（real_board）：CPU/GPU 回落后继续按主板真实温度低速散热，封顶 70%
CURVE_BOARD="40:0,44:25,48:40,52:55,56:70"
HEAT_MIN=25        # 智能档运行中最低占空比 %
STOP_SOC=380       # CPU/GPU 回落阈值（0.1°C）
STOP_BOARD=380     # 主板回落阈值（0.1°C）
BATT_FLOOR_ON=400  # 电池 ≥40.0°C 起安全兜底
BATT_FLOOR_OFF=370 # 电池 ≤37.0°C 解除兜底
BATT_FLOOR=35      # 兜底最低占空比 %
SEC_FAN_ON=vivo_cooling_fan_switch_state
SEC_FAN_GEAR=vivo_cooling_fan_mode_selection
SEC_FAN_PROGRESS=vivo_cooling_fan_mode_progress
TICK=0.25

log() { printf '%s %s\n' "$(date '+%m-%d %H:%M:%S')" "$*" >> "$LOG" 2>/dev/null; }

# 温度曲线求值：$1 为 0.1°C 单位的温度，$2 省略时用主曲线。
# 曲线点之间做整数线性插值；低于首点取首点、高于末点取末点，无有效点返回 0。
duty_at() {
  _t_m=$(( $1 * 100 ))
  _series=${2:-$CURVE_SOC}
  _lo_t=""
  _lo_d=""
  _left="$_series"
  while [ -n "$_left" ]; do
    _seg=${_left%%,*}
    if [ "$_seg" = "$_left" ]; then
      _left=""
    else
      _left=${_left#*,}
    fi
    _hi_t=${_seg%%:*}
    _hi_d=${_seg##*:}
    case "$_hi_t" in ''|*[!0-9]*) continue ;; esac
    case "$_hi_d" in ''|*[!0-9]*) continue ;; esac
    _hi_t=$(( _hi_t * 1000 ))
    if [ "$_t_m" -le "$_hi_t" ]; then
      if [ -z "$_lo_t" ]; then
        echo "$_hi_d"
      else
        echo $(( _lo_d + (_hi_d - _lo_d) * (_t_m - _lo_t) / (_hi_t - _lo_t) ))
      fi
      return 0
    fi
    _lo_t=$_hi_t
    _lo_d=$_hi_d
  done
  if [ -n "$_lo_d" ]; then echo "$_lo_d"; else echo 0; fi
}

# 滑块位置 → 系统档位：<=40 → 0，41~60 → 50，>60 → 100
gear_for_slider() {
  if [ "$1" -gt 60 ]; then echo 100
  elif [ "$1" -gt 40 ]; then echo 50
  else echo 0; fi
}

# 系统档位 → 滑块刻度：<=25 → 40，26~74 → 60，>=75 → 100
slider_for_gear() {
  if [ "$1" -le 25 ]; then echo 40
  elif [ "$1" -lt 75 ]; then echo 60
  else echo 100; fi
}

# 读滑块文件：去掉空白与换行后只接受数字，超出 100 按 100 处理；读不到或非法返回 1
read_slider() {
  _v=""
  [ -r "$SLIDER" ] && _v=$(tr -d ' \r\n' < "$SLIDER" 2>/dev/null)
  case "$_v" in ''|*[!0-9]*) return 1 ;; esac
  [ "$_v" -gt 100 ] && _v=100
  echo "$_v"
  return 0
}

# 停转起扇：短暂给 45% 的脉冲越过静摩擦，再交给正常占空比流程
kick_spin() {
  if ! printf 45 >&3 2>/dev/null; then
    exec 3>&- 2>/dev/null
    exec 3>"$FAN" 2>/dev/null && printf 45 >&3 2>/dev/null
  fi
  sleep 1
}

# 把目标占空比写到风扇：数值变化时写，或每 5 轮强制写一次；
# 句柄失效（写失败）时关闭再重新打开设备重试。写入后记录 last，无论成败。
apply_duty() {
  _want=$1
  [ "$_want" = "$last" ] && [ $((loop % 5)) -ne 0 ] && return 0
  if [ "$last" -le 0 ] && [ "$_want" -gt 0 ]; then kick_spin; fi
  if ! printf '%d' "$_want" >&3 2>/dev/null; then
    exec 3>&- 2>/dev/null
    exec 3>"$FAN" 2>/dev/null && printf '%d' "$_want" >&3 2>/dev/null
  fi
  last=$_want
}

# --- 原厂 thermal-engine-v2 也写 /dev/fanpwm（看到伪装的 28°C 会 60→20→0 拉停风扇）---
# 模块接管风扇期间冻结它，关闭/退出时恢复；记录被我们冻结的 pid，避免误恢复别人停的进程
ENGF="$D/fan.engine_stopped"
engine_stop() {
  ep=$(pidof thermal-engine-v2 2>/dev/null | awk '{print $1}')
  [ -n "$ep" ] || return 0
  st=$(awk '{print $3}' "/proc/$ep/stat" 2>/dev/null)
  case "$st" in
    T|t) return 0 ;;
    '') return 0 ;;
  esac
  if kill -STOP "$ep" 2>/dev/null; then echo "$ep" > "$ENGF"; fi
}
engine_resume() {
  [ -f "$ENGF" ] || return 0
  ep=$(cat "$ENGF" 2>/dev/null | tr -d ' \r\n')
  rm -f "$ENGF"
  case "$ep" in ''|*[!0-9]*) return 0 ;; esac
  st=$(awk '{print $3}' "/proc/$ep/stat" 2>/dev/null)
  case "$st" in T|t) kill -CONT "$ep" 2>/dev/null ;; esac
}

en=$(cat "$D/fan.enabled" 2>/dev/null | tr -d ' \r\n')
if [ "$en" = "0" ]; then engine_resume; exit 0; fi
engine_stop
exec 3>"$FAN" 2>/dev/null || { echo "duty=0 mode=off rpm=0 t=0 daemon=0 pos=60" > "$STF" 2>/dev/null; exit 1; }
echo $$ > "$PIDF" 2>/dev/null
rm -f "$D/fan_manual" 2>/dev/null

# 系统设置缓存：启动先同步取一次，之后后台每秒刷新
settings list secure 2>/dev/null > "$SECCACHE.tmp" 2>/dev/null && mv -f "$SECCACHE.tmp" "$SECCACHE" 2>/dev/null
(
  while kill -0 $$ 2>/dev/null; do
    sleep 1
    settings list secure 2>/dev/null > "$SECCACHE.tmp" 2>/dev/null && mv -f "$SECCACHE.tmp" "$SECCACHE" 2>/dev/null
  done
) &
SECPID=$!

trap 'kill $SECPID 2>/dev/null; engine_resume; rm -f "$SECCACHE.tmp"; printf 0 >&3 2>/dev/null; exec 3>&-; rm -f "$PIDF"; echo "duty=0 mode=off rpm=0 t=0 sw=0 sel=50 pro=100 daemon=0 pos=60" > "$STF.tmp" 2>/dev/null && mv -f "$STF.tmp" "$STF" 2>/dev/null; exit 0' TERM INT

last=-1
sd=-1
last_tgt=""
last_rpm=0
last_tmax=0
last_board=0
last_batt=0
heat_on=0
batt_floor=0
zero_cnt=0
loop=0
sw=1
sel=50
pro=100
rpm=0
last_seen_sel=""
last_sent_sel=""
last_seen_sw=""
last_sw_sent=""
last_p=-1
selw_exists=0
if [ -f "$SELW" ]; then
  last_sent_sel=$(cat "$SELW" 2>/dev/null | tr -d ' \r\n')
  case "$last_sent_sel" in ''|*[!0-9]*) last_sent_sel="" ;; *) selw_exists=1 ;; esac
fi

while :; do
  en=$(cat "$D/fan.enabled" 2>/dev/null | tr -d ' \r\n')
  [ "$en" = "0" ] && { engine_resume; kill -TERM $$ 2>/dev/null; exit 0; }
  # 每秒确认一次原厂温控仍被冻结（它若被系统重新拉起，重新冻结新 pid）
  if [ $((loop % 4)) -eq 0 ]; then engine_stop; fi
  rt_cpu=""; rt_gpu=""; rt_board=""; rt_batt=""
  # 温度伪装守护在跑 → 用绕开伪装的真实读数；否则直接读 sysfs（没有伪装时就是真值）
  use_rt=0
  if [ -f "$D/uistate" ] && grep -q '^running=1' "$D/uistate" 2>/dev/null; then use_rt=1; fi
  if [ "$use_rt" = "1" ] && [ -f "$RT" ]; then
    while IFS='=' read -r k v; do
      case "$k" in
        cpu) rt_cpu="$v" ;;
        gpu) rt_gpu="$v" ;;
        board) rt_board="$v" ;;
        batt) rt_batt="$v" ;;
      esac
    done < "$RT"
  elif [ -f "$D/realzones.conf" ]; then
    while read -r k z; do
      case "$k" in
        cpu) v=$(cat "$z/temp" 2>/dev/null); case "$v" in ''|*[!0-9-]*) ;; *) rt_cpu=$((v / 100)) ;; esac ;;
        gpu) v=$(cat "$z/temp" 2>/dev/null); case "$v" in ''|*[!0-9-]*) ;; *) rt_gpu=$((v / 100)) ;; esac ;;
      esac
    done < "$D/realzones.conf"
    # 电池 sysfs 本身就是 0.1°C 单位，直接用作电池兜底
    v=$(cat /sys/class/power_supply/battery/temp 2>/dev/null)
    case "$v" in ''|*[!0-9-]*) ;; *) rt_batt="$v" ;; esac
  fi

  if [ -f "$SECCACHE" ]; then
    nsw=""; nsel=""; npro=""
    while IFS='=' read -r k v; do
      case "$k" in
        "$SEC_FAN_ON") nsw="$v" ;;
        "$SEC_FAN_GEAR") nsel="$v" ;;
        "$SEC_FAN_PROGRESS") npro="$v" ;;
      esac
    done < "$SECCACHE"
    case "$nsw" in ''|null|*[!0-9]*) ;; *) sw="$nsw" ;; esac
    case "$nsel" in ''|null|*[!0-9]*) ;; *) sel="$nsel" ;; esac
    case "$npro" in ''|null|*[!0-9]*) ;; *) pro="$npro" ;; esac
  fi

  # --- 系统风扇开关(sw)与滑块联动 ---
  if [ -z "$last_seen_sw" ]; then
    last_seen_sw="$sw"
    last_sw_sent="$sw"
    if [ "$sw" = "0" ]; then
      # 启动时系统风扇开关是关的：尊重系统，滑块归 0
      printf '0\n' > "$SLIDER"
      last_sent_sel="$sel"; echo "$last_sent_sel" > "$SELW"
    fi
  elif [ "$sw" != "$last_seen_sw" ]; then
    if [ "$sw" = "$last_sw_sent" ]; then
      last_seen_sw="$sw"   # 模块自己写出去的值回读
    else
      last_seen_sw="$sw"
      last_sw_sent="$sw"
      if [ "$sw" = "1" ]; then
        # 外部（系统/游戏空间）打开系统风扇开关：跳到智能档 60，并同步 sel=50
        printf '60\n' > "$SLIDER"
        settings put secure "$SEC_FAN_GEAR" 50 >/dev/null 2>&1
        last_sent_sel=50; echo "$last_sent_sel" > "$SELW"
      else
        # 外部关闭系统风扇开关：滑块归 0
        printf '0\n' > "$SLIDER"
        last_sent_sel="$sel"; echo "$last_sent_sel" > "$SELW"
      fi
      # 吸收同一次外部变更带来的 sel 变化，避免又把滑块拉走
      last_seen_sel="$sel"
    fi
  fi

  # --- 滑块位置与系统三档同步 ---
  if [ -z "$last_seen_sel" ]; then
    last_seen_sel="$sel"
    if [ "$sw" = "1" ] && [ "$selw_exists" = "1" ] && [ "$sel" != "$last_sent_sel" ]; then
      # 模块停止期间系统侧改过档位：以系统为准重置滑块
      p=$(slider_for_gear "$sel"); echo "$p" > "$SLIDER"
      last_sent_sel="$sel"; echo "$last_sent_sel" > "$SELW"
    elif [ "$sw" = "0" ]; then
      last_sent_sel="$sel"; echo "$last_sent_sel" > "$SELW"
    fi
  elif [ "$sel" != "$last_seen_sel" ]; then
    if [ "$sel" = "$last_sent_sel" ]; then
      last_seen_sel="$sel"   # 我们自己写出去的值回读
    elif [ "$sw" = "1" ]; then
      # 外部（系统设置/游戏空间）改了档位：滑块归位到对应档位
      last_seen_sel="$sel"
      p=$(slider_for_gear "$sel"); echo "$p" > "$SLIDER"
      last_sent_sel="$sel"; echo "$last_sent_sel" > "$SELW"
    else
      # 系统开关关闭时只记录档位，不拉走滑块（滑块保持 0）
      last_seen_sel="$sel"
      last_sent_sel="$sel"; echo "$last_sent_sel" > "$SELW"
    fi
  fi
  p=$(read_slider) || { p=$(slider_for_gear "$sel"); echo "$p" > "$SLIDER"; }
  want_sel=$(gear_for_slider "$p")
  if [ "$sw" = "1" ] && [ "$want_sel" != "$sel" ] && [ "$sel" = "$last_seen_sel" ] && [ "$want_sel" != "$last_sent_sel" ]; then
    settings put secure "$SEC_FAN_GEAR" "$want_sel" >/dev/null 2>&1
    last_sent_sel="$want_sel"; echo "$last_sent_sel" > "$SELW"
  fi

  # --- 滑块 0 与系统风扇开关联动 ---
  if [ "$p" -le 0 ]; then
    if [ "$sw" = "1" ] && [ "$last_sw_sent" != "0" ]; then
      # 滑块拖到 0%：模块仍接管，但关闭系统风扇开关并停转
      settings put secure "$SEC_FAN_ON" 0 >/dev/null 2>&1
      last_sw_sent=0
    fi
  else
    if [ "$sw" = "0" ] && [ "$last_sw_sent" != "1" ] && [ "$last_p" = "0" ]; then
      # 滑块从 0% 拖离：模块负责把系统风扇开关重新打开
      settings put secure "$SEC_FAN_ON" 1 >/dev/null 2>&1
      last_sw_sent=1
    fi
  fi
  last_p="$p"

  # --- 按滑块位置计算占空比 ---
  d=0
  mode="smart"
  tmax=0
  if [ "$sw" = "0" ]; then
    d=0; mode="off"; heat_on=0; batt_floor=0
  else
    tmax=$rt_cpu
    [ -z "$tmax" ] && tmax=0
    if [ -n "$rt_gpu" ] && [ "$rt_gpu" -gt "$tmax" ]; then tmax=$rt_gpu; fi
    if [ "$tmax" -gt 0 ]; then last_tmax="$tmax"; else tmax="$last_tmax"; fi
    if [ "$tmax" -gt 0 ]; then raw=$(duty_at "$tmax"); else raw=0; fi
    if [ "$p" -le 40 ]; then
      d=$(( (p * 35 + 20) / 40 ))
      mode="silent"
      heat_on=0; batt_floor=0
    elif [ "$p" -le 60 ]; then
      # 智能档：CPU/GPU 主曲线 + 主板余热曲线 + 电池安全兜底
      board_t=$rt_board
      case "$board_t" in ''|*[!0-9]*) board_t=0 ;; esac
      if [ "$board_t" -gt 0 ]; then last_board="$board_t"; else board_t="$last_board"; fi
      batt_t=$rt_batt
      case "$batt_t" in ''|*[!0-9]*) batt_t=0 ;; esac
      if [ "$batt_t" -gt 0 ]; then last_batt="$batt_t"; else batt_t="$last_batt"; fi
      # 电池兜底带回差：>=40.0°C 生效，<=37.0°C 解除
      if [ "$batt_t" -ge "$BATT_FLOOR_ON" ]; then batt_floor=1
      elif [ "$batt_t" -le "$BATT_FLOOR_OFF" ]; then batt_floor=0
      fi
      braw=0
      if [ "$board_t" -gt 0 ]; then braw=$(duty_at "$board_t" "$CURVE_BOARD"); fi
      # 起转：CPU/GPU 或主板曲线出值（约 40.2°C），或电池兜底生效
      if [ "$raw" -gt 0 ] || [ "$braw" -gt 0 ] || [ "$batt_floor" = "1" ]; then heat_on=1; fi
      # 停转带回差：三路都回落到阈值以下才停
      if [ "$tmax" -le "$STOP_SOC" ] && [ "$board_t" -le "$STOP_BOARD" ] && [ "$batt_t" -le "$BATT_FLOOR_OFF" ]; then heat_on=0; fi
      if [ "$heat_on" = "1" ]; then
        d=$raw
        [ "$braw" -gt "$d" ] && d=$braw
        [ "$d" -lt "$HEAT_MIN" ] && d=$HEAT_MIN
        if [ "$batt_floor" = "1" ] && [ "$d" -lt "$BATT_FLOOR" ]; then d=$BATT_FLOOR; fi
      else
        d=0
      fi
      mode="smart"
    else
      d=$(( raw + ((100 - raw) * (p - 60) + 20) / 40 ))
      mode="boost"
      heat_on=0; batt_floor=0
    fi
  fi
  [ "$d" -lt 0 ] && d=0
  [ "$d" -gt 100 ] && d=100

  # 智能档平滑：每 0.25s 最多升 4、最多降 1；手动档/关闭直接跟随
  if [ "$mode" = "smart" ]; then
    if [ "$last" -le 0 ] && [ "$d" -gt 0 ]; then
      # 停转起转：45% 轻踢同时作为平滑起点，避免起转后回落再慢慢升
      sd=45
    else
      [ "$sd" -lt 0 ] && sd=$d
      if [ "$d" -gt $(( sd + 4 )) ]; then
        sd=$(( sd + 4 ))
      elif [ "$d" -lt $(( sd - 1 )) ]; then
        sd=$(( sd - 1 ))
      else
        sd=$d
      fi
    fi
    d=$sd
  else
    sd=$d
  fi

  loop=$((loop + 1))
  apply_duty "$d"

  # RPM 传感器约 6 秒才更新一次；每圈（0.25 秒）用 cat 读一次（read 内建读 /proc/pem 会卡住），值一变就跟着走
  rpm_line=$(cat /proc/pem/thml_fan_type 2>/dev/null)
  rpm=${rpm_line#*,}
  rpm=${rpm%%[!0-9]*}
  case "$rpm" in ''|*[!0-9]*) rpm=0 ;; esac
  # 传感器瞬间报 0 时短暂保持上次非零读数，避免图标转一下停一下
  if [ "$rpm" -gt 0 ]; then last_rpm="$rpm"; zero_cnt=0
  else
    zero_cnt=$((zero_cnt + 1))
    if [ "$zero_cnt" -lt 6 ] && [ "${last_rpm:-0}" -gt 0 ]; then rpm="$last_rpm"; fi
  fi

  echo "duty=$d mode=$mode rpm=$rpm t=$tmax sw=$sw sel=$sel pro=$pro daemon=1 pos=$p" > "$STF.tmp" 2>/dev/null && mv -f "$STF.tmp" "$STF" 2>/dev/null
  tgt="$d:$mode:$sw:$sel"
  if [ "$tgt" != "$last_tgt" ]; then
    log "占空比=${d}% 模式=${mode} 系统开关=${sw} 档位=${sel} 主温=${tmax} 滑块=${p}"
    last_tgt="$tgt"
  fi
  sleep "$TICK"
done
