#!/system/bin/sh
# ============================================================
# lib/common.sh —— 自动旁路供电核心公共库
#
# 单一事实来源（Single Source of Truth）：
#   - 路径定义与安全白名单
#   - 纯 read 配置解析/校验/原子写入（零 source，彻底免疫注入）
#   - 节点探测、权限校验、flock -n 串行写与安全还原
#   - 电池遥测读取与定时窗口计算
#   - 进程识别、安全清理与 FIFO 事件派发
# ============================================================

# 预留文件描述符约定（避免冲突）：
#   fd 3: EVENT_FIFO（守护进程主事件循环）
#   fd 4: send_event 非阻塞写入端
#   fd 8: LOG_LOCK（日志轮转锁）
#   fd 9: NODE_LOCK（sysfs 节点串行写锁）
# 统一安全权限掩码（零 fork，确保配置文件与缓存默认 0644 而非 0666）
umask 022 2>/dev/null

# 防 ksud 安装热启动后清理 /dev/tmp 导致子进程 TMPDIR 失效
if [ -n "${TMPDIR:-}" ] && [ ! -d "$TMPDIR" ]; then
  if [ -d /data/local/tmp ]; then TMPDIR=/data/local/tmp; else TMPDIR=/tmp; fi
  export TMPDIR
fi

# 零 fork 获取回车符（mksh/bash 走内建 eval，dash/ash 回退 printf）
if [ -n "${KSH_VERSION:-}${BASH_VERSION:-}" ]; then
  eval '_CR=$'\''\r'\'''
else
  _CR=$(printf '\r')
fi

# ---------- 1. 标准路径（零 fork 初始化）----------
if [ -z "${MODULE_DIR:-}" ] || [ "${MODULE_DIR:-}" = "/" ]; then
  MODULE_DIR="/data/adb/modules/bypass_charger"
fi
DATA_DIR="${BYPASS_DATA_DIR:-/data/adb/bypass_charger}"
case "$DATA_DIR" in ""|/) DATA_DIR="/data/adb/bypass_charger" ;; esac

RUN_DIR="$DATA_DIR/run"
STATE_DIR="$DATA_DIR/state"
CONF_FILE="$DATA_DIR/config.conf"
APPS_FILE="$DATA_DIR/bypass_apps.list"
LEGACY_CONF_FILE="$DATA_DIR/config.sh"
ORIG_ENV_FILE="$DATA_DIR/orig.env"
FORCE_FLAG="$DATA_DIR/allow_unsupported"

LOG_FILE="$DATA_DIR/bypass.log"
WEBUI_LOG_FILE="$DATA_DIR/webui.log"
NODE_CACHE="$STATE_DIR/node.path"
HW_CACHE="$STATE_DIR/hw.cache"
CUR_SIGN_FILE="$STATE_DIR/cur_sign"
APPS_META_CACHE="$STATE_DIR/apps.meta"
ICON_CACHE_DIR="$STATE_DIR/icons"
LEGACY_NODE_CACHE="$MODULE_DIR/node.path"

NODE_LOCK="$RUN_DIR/node.lock"
NODE_WRITE_CS_FILE="$RUN_DIR/node_write_cs"
LOG_LOCK="$RUN_DIR/log.lock"
EVENT_FIFO="$RUN_DIR/event.fifo"
DAEMON_LOCK="$RUN_DIR/daemon.lock"
SUPERVISE_LOCK="$RUN_DIR/supervise.lock"
DAEMON_PID_FILE="$RUN_DIR/daemon.pid"
FEEDER_PID_FILE="$RUN_DIR/feeder.pid"
LOGCAT_PID_FILE="$RUN_DIR/logcat.pid"
APP_FEEDER_PID_FILE="$RUN_DIR/app_feeder.pid"
APP_LOGCAT_PID_FILE="$RUN_DIR/app_logcat.pid"
TIMER_PID_FILE="$RUN_DIR/timer.pid"
TIMER_SLEEP_PID_FILE="$RUN_DIR/timer_sleep.pid"
STOP_FLAG="$RUN_DIR/stop.flag"
OVERRIDE_FILE="$RUN_DIR/override"
ENGINE_FILE="$RUN_DIR/engine"
THERMAL_FILE="$RUN_DIR/thermal"
APP_STATE_FILE="$RUN_DIR/app_bypass"
BOOT_COUNT_FILE="$RUN_DIR/boot_count"
TILE_LOCK="$RUN_DIR/tile.lock"
TILE_BRIDGE_LOCK="$RUN_DIR/tile_bridge.lock"
TILE_BRIDGE_PID_FILE="$RUN_DIR/tile_bridge.pid"
TILE_INO_PID_FILE="$RUN_DIR/tile_ino.pid"
TILE_FIFO="$RUN_DIR/tile.fifo"
TILE_META_FILE="$RUN_DIR/tile.meta"
TILE_ACK_FILE="$RUN_DIR/tile_ack"

# 控制中心伴生壳（无桌面图标，纯 TileService 沙盒通信，零额外 Root 授权）
TILE_PKG="io.github.qizhiyi.bypasstiles"
TILE_APK_VER="3"
TILE_APK_PATH="$MODULE_DIR/app/bypass_tiles.apk"
TILE_APP_DIR="${BYPASS_TILE_APP_DIR:-/data/user/0/$TILE_PKG}"
TILE_FILES_DIR="$TILE_APP_DIR/files"
TILE_CMD_DIR="$TILE_FILES_DIR/cmd"
TILE_STATE_FILE="$TILE_FILES_DIR/state.kv"
TILE_DOWNLOAD_APK="${BYPASS_TILE_DOWNLOAD_APK:-/sdcard/Download/自动旁路快捷开关.apk}"

# 系统根路径（仅用于单元测试打桩，生产环境均为默认根路径）
SYS_ROOT="${BYPASS_SYS_ROOT:-}"
PROC_ROOT="${BYPASS_PROC_ROOT:-/proc}"

PS_ROOT="$SYS_ROOT/sys/class/power_supply"
CAP_FILE="$PS_ROOT/battery/capacity"
STAT_FILE="$PS_ROOT/battery/status"
CUR_FILE="$PS_ROOT/battery/current_now"
VOLT_FILE="$PS_ROOT/battery/voltage_now"
TEMP_FILE="$PS_ROOT/battery/temp"
CHGTYPE_FILE="$PS_ROOT/battery/charge_type"

# ---------- 2. 基础工具（零 fork 快路径）----------

ensure_dirs() {
  [ -d "$RUN_DIR" ] && [ -d "$STATE_DIR" ] && return 0
  mkdir -p "$DATA_DIR" "$RUN_DIR" "$STATE_DIR" 2>/dev/null
}

# 零 fork 单行读取到全局 RVAL（兼容 sysfs 末行无换行符）
read_fast() {
  RVAL=""
  [ -r "$1" ] || return 1
  IFS= read -r RVAL 2>/dev/null < "$1"
  RVAL="${RVAL%$_CR}"
  [ -n "$RVAL" ]
}

# 兼容接口：输出单行（供测试与非热路径调用）
read_line() {
  read_fast "$1"
  printf '%s' "$RVAL"
  [ -n "$RVAL" ]
}

is_uint() {
  case "$1" in
    ''|*[!0-9]*) return 1 ;;
    *) return 0 ;;
  esac
}

is_int() {
  case "$1" in
    ''|-|*[!0-9-]*) return 1 ;;
    *-*)
      case "$1" in
        -*) is_uint "${1#-}" ;;
        *) return 1 ;;
      esac
      ;;
    *) return 0 ;;
  esac
}

abs_int() {
  case "$1" in
    -*) printf '%s' "${1#-}" ;;
    *) printf '%s' "$1" ;;
  esac
}

strip_leading_zero() {
  _slz="$1"
  while [ "${#_slz}" -gt 1 ]; do
    case "$_slz" in
      0*) _slz="${_slz#0}" ;;
      *) break ;;
    esac
  done
  printf '%s' "${_slz:-0}"
}

valid_hhmm() {
  case "$1" in
    [01][0-9]:[0-5][0-9]|2[0-3]:[0-5][0-9]) return 0 ;;
    *) return 1 ;;
  esac
}

hhmm_to_min() {
  _h=$(strip_leading_zero "${1%%:*}")
  _m=$(strip_leading_zero "${1##*:}")
  printf '%d' $(( _h * 60 + _m ))
}

# ---------- 3. 分级日志（带非阻塞轮转锁）----------

_log_write() {
  _lvl="$1"; shift
  ensure_dirs
  _ts=$(date '+%m-%d %H:%M:%S' 2>/dev/null)
  printf '%s [%s] %s\n' "$_ts" "$_lvl" "$*" >> "$LOG_FILE" 2>/dev/null
  [ -x /system/bin/log ] && /system/bin/log -t bypass_charger "[$_lvl] $*" 2>/dev/null
  # 超过 240 行时在非阻塞锁下截断保留最新 120 行
  if [ -f "$LOG_FILE" ]; then
    _n=$(wc -l < "$LOG_FILE" 2>/dev/null)
    _n="${_n##* }"
    if is_uint "$_n" && [ "$_n" -gt 240 ]; then
      (
        if command -v flock >/dev/null 2>&1; then
          flock -n 8 || exit 0
        fi
        tail -n 120 "$LOG_FILE" > "$LOG_FILE.tmp.$$" 2>/dev/null && mv -f "$LOG_FILE.tmp.$$" "$LOG_FILE" 2>/dev/null
        rm -f "$LOG_FILE.tmp.$$" 2>/dev/null
      ) 8>"$LOG_LOCK" 2>/dev/null
    fi
  fi
}

log_i() { _log_write I "$@"; }
log_w() { _log_write W "$@"; }
log_e() { _log_write E "$@"; }

# ---------- 4. 控制节点白名单、探测与串行写入 ----------

# 只允许写 /sys/ 下的已知安全节点（小米 + OPLUS/一加/真我），拒绝路径穿越
# 若启用了测试桩 BYPASS_SYS_ROOT，则要求前缀匹配 "$SYS_ROOT/sys/"
node_path_ok() {
  _p="$1"
  [ -n "$_p" ] || return 1
  case "$_p" in
    *..*) return 1 ;;
  esac
  if [ -n "$SYS_ROOT" ]; then
    case "$_p" in
      "$SYS_ROOT"/sys/*/smart_night|"$SYS_ROOT"/sys/*/night_charging|"$SYS_ROOT"/sys/*/soc_limit|"$SYS_ROOT"/sys/*/smart_chg|\
      "$SYS_ROOT"/sys/*/oplus_chg/battery/mmi_charging_enable|"$SYS_ROOT"/sys/*/oplus_chg/common/chg_up_limit) return 0 ;;
      *) return 1 ;;
    esac
  else
    case "$_p" in
      /sys/*/smart_night|/sys/*/night_charging|/sys/*/soc_limit|/sys/*/smart_chg|\
      /sys/*/oplus_chg/battery/mmi_charging_enable|/sys/*/oplus_chg/common/chg_up_limit) return 0 ;;
      *) return 1 ;;
    esac
  fi
}

# 只读判断节点是否可写：同时检查 access 与权限位，规避 root CAP_DAC_OVERRIDE 和 mksh 八进制坑
node_writable() {
  _p="$1"
  [ -n "$_p" ] && [ -e "$_p" ] || return 1
  [ -w "$_p" ] || return 1
  _perm=$(stat -c '%A' "$_p" 2>/dev/null)
  case "$_perm" in
    ''|*w*) return 0 ;;
    *) return 1 ;;
  esac
}

# 非阻塞 flock -n 串行写节点：杜绝并发写触发厂商充电驱动内核死锁
# 双重硬防护：
#   1) 必须用 shell 内建 echo 单次原子 write("值\n")：Android 上 printf 为 Toybox 外部进程，
#      会把值与 "\n" 拆成两次 write()，在 MT6983 等天玑内核 sysfs store() 上第二次 "\n" 触发 -EINVAL。
#   2) 强制单调时钟冷却期（实机默认 2.00s）：规避小米 mca_smart_charge.ko 在 cancel_delayed_work_sync
#      与 smart_charge_soc_limit_workfunc (~350ms) 之间的内核 AB-BA 死锁（D 态不可杀）。
if [ -n "${BYPASS_NODE_COOLDOWN_CS:-}" ] && is_uint "$BYPASS_NODE_COOLDOWN_CS"; then
  NODE_WRITE_COOLDOWN_CS="$BYPASS_NODE_COOLDOWN_CS"
elif [ -n "$SYS_ROOT" ]; then
  NODE_WRITE_COOLDOWN_CS=0
else
  NODE_WRITE_COOLDOWN_CS=200
fi

# 零 fork 读取单调时钟（厘秒 10ms，来源 /proc/uptime），输出至全局 MONO_CS
mono_cs_fast() {
  MONO_CS=0
  if [ -r /proc/uptime ] && read_fast /proc/uptime; then
    _up="${RVAL%% *}"
    _up_s="${_up%%.*}"
    _up_f="${_up#*.}"
    [ "$_up_f" = "$_up" ] && _up_f="00"
    case "$_up_f" in
      [0-9]) _up_f="${_up_f}0" ;;
      [0-9][0-9]) ;;
      *) _up_f="00" ;;
    esac
    _up_f="${_up_f#0}"
    if is_uint "$_up_s" && is_uint "${_up_f:-0}"; then
      MONO_CS=$(( _up_s * 100 + ${_up_f:-0} ))
      return 0
    fi
  fi
  _ep=$(date +%s 2>/dev/null)
  if is_uint "$_ep"; then
    _ep_rel=$(( _ep - 1700000000 ))
    [ "$_ep_rel" -lt 0 ] && _ep_rel="$_ep"
    MONO_CS=$(( _ep_rel * 100 ))
  fi
  return 0
}

# 查询距上次真实写充电节点还剩多少厘秒冷却（0=可立即写），写入全局 NODE_CD_REM_CS（零 fork）
node_write_cooldown_rem() {
  NODE_CD_REM_CS=0
  [ "${NODE_WRITE_COOLDOWN_CS:-0}" -gt 0 ] || return 0
  read_fast "$NODE_WRITE_CS_FILE" || return 0
  is_uint "$RVAL" || return 0
  _last_cs="$RVAL"
  mono_cs_fast
  _diff_cs=$(( MONO_CS - _last_cs ))
  if [ "$_diff_cs" -ge 0 ] && [ "$_diff_cs" -lt "$NODE_WRITE_COOLDOWN_CS" ]; then
    NODE_CD_REM_CS=$(( NODE_WRITE_COOLDOWN_CS - _diff_cs ))
  fi
  return 0
}

# $1=节点路径 $2=待写值
write_node() {
  _p="$1"; _v="$2"
  node_path_ok "$_p" || return 1
  [ -e "$_p" ] || return 1
  ensure_dirs
  if command -v flock >/dev/null 2>&1; then
    (
      _fl_i=0
      while ! flock -n 9; do
        _fl_i=$((_fl_i + 1))
        [ "$_fl_i" -ge 30 ] && exit 1
        sleep 0.1
      done
      node_write_cooldown_rem
      if [ "$NODE_CD_REM_CS" -gt 0 ]; then
        _st=$(( (NODE_CD_REM_CS + 9) / 10 ))
        sleep "$((_st / 10)).$((_st % 10))" 2>/dev/null || sleep 2
      fi
      echo "$_v" > "$_p" 2>/dev/null
      _wrc=$?
      if [ "$_wrc" -eq 0 ] && [ "${NODE_WRITE_COOLDOWN_CS:-0}" -gt 0 ]; then
        mono_cs_fast
        echo "$MONO_CS" > "$NODE_WRITE_CS_FILE" 2>/dev/null
      fi
      exit "$_wrc"
    ) 9>"$NODE_LOCK"
  else
    node_write_cooldown_rem
    if [ "$NODE_CD_REM_CS" -gt 0 ]; then
      _st=$(( (NODE_CD_REM_CS + 9) / 10 ))
      sleep "$((_st / 10)).$((_st % 10))" 2>/dev/null || sleep 2
    fi
    echo "$_v" > "$_p" 2>/dev/null
    _wrc=$?
    if [ "$_wrc" -eq 0 ] && [ "${NODE_WRITE_COOLDOWN_CS:-0}" -gt 0 ]; then
      mono_cs_fast
      echo "$MONO_CS" > "$NODE_WRITE_CS_FILE" 2>/dev/null
    fi
    return "$_wrc"
  fi
}

# 只读探测控制节点（绝不写任何节点；优先小米路径，其次 OPLUS/一加/真我路径，最后深度扫描）
find_control_node() {
  _sr="$SYS_ROOT"
  for _pattern in \
    "$_sr/sys/devices/platform/smart_charge/smart_night" \
    "$_sr/sys/devices/platform/*/smart_night" \
    "$_sr/sys/devices/platform/*/*/smart_night" \
    "$_sr/sys/class/power_supply/battery/night_charging" \
    "$_sr/sys/class/qcom-battery/night_charging" \
    "$_sr/sys/class/oplus_chg/battery/mmi_charging_enable" \
    "$_sr/sys/devices/virtual/oplus_chg/battery/mmi_charging_enable" \
    "$_sr/sys/class/oplus_chg/common/chg_up_limit" \
    "$_sr/sys/devices/virtual/oplus_chg/common/chg_up_limit"
  do
    for _f in $_pattern; do
      if [ -e "$_f" ] && node_path_ok "$_f"; then
        printf '%s' "$_f"
        return 0
      fi
    done
  done

  if [ -d "$_sr/sys/devices" ]; then
    _f=$(find "$_sr/sys/devices" -maxdepth 8 \( -name smart_night -o -name night_charging \) -type f 2>/dev/null | head -n 1)
    if [ -n "$_f" ] && node_path_ok "$_f"; then
      printf '%s' "$_f"
      return 0
    fi
  fi
  return 1
}

# 带缓存的节点查找（优先有效缓存，命中后写缓存）
resolve_control_node() {
  for _cf in "$NODE_CACHE" "$LEGACY_NODE_CACHE"; do
    if [ -f "$_cf" ]; then
      _c=$(read_line "$_cf")
      if [ -n "$_c" ] && [ -e "$_c" ] && node_path_ok "$_c"; then
        if [ "$_cf" != "$NODE_CACHE" ]; then
          ensure_dirs
          printf '%s\n' "$_c" > "$NODE_CACHE" 2>/dev/null
          chmod 644 "$NODE_CACHE" 2>/dev/null
        fi
        printf '%s' "$_c"
        return 0
      fi
    fi
  done

  _f=$(find_control_node)
  if [ -n "$_f" ]; then
    ensure_dirs
    printf '%s\n' "$_f" > "$NODE_CACHE" 2>/dev/null
    chmod 644 "$NODE_CACHE" 2>/dev/null
    printf '%s' "$_f"
    return 0
  fi
  return 1
}

# 根据控制节点判断同级 soc_limit 是否可用；可用则输出路径并返回 0
resolve_soc_limit_node() {
  _ctrl="$1"
  [ -n "$_ctrl" ] || return 1
  _soc="${_ctrl%/*}/soc_limit"
  if [ -e "$_soc" ] && node_path_ok "$_soc" && node_writable "$_soc"; then
    printf '%s' "$_soc"
    return 0
  fi
  return 1
}

# 探测 Surge MCA charge_enable 节点（仅作只读架构确认与硬件仲裁回读，不写它）
find_mca_charge_enable() {
  for _mc in \
    "$SYS_ROOT/sys/class/xm_power/charger/charge_interface/charge_enable" \
    "$SYS_ROOT/sys/devices/platform/mca_charge_interface/charge_enable" \
    "$SYS_ROOT/sys/devices/platform/soc/soc:mca_charge_interface/charge_enable"
  do
    if [ -r "$_mc" ]; then
      printf '%s' "$_mc"
      return 0
    fi
  done
  return 1
}

# 根据控制节点判断 Surge MCA 的 smart_chg 是否可用（需同级 smart_chg 可写且存在 MCA 架构）
# 实测（小米平板 7 Ultra / 玄戒 O1）：smart_chg bit4 (0x10 = smart_endurance) 支持 1-100% 精确上限：
#   启用 T% 上限 = (T << 16) | 0x10 | 1 = T * 65536 + 17
#   解除上限     = 0x10 = 16（仅清 bit4，不破坏系统其它 smart_chg 标志位）
resolve_smart_chg_node() {
  _ctrl="$1"
  [ -n "$_ctrl" ] || return 1
  _sc="${_ctrl%/*}/smart_chg"
  if [ -e "$_sc" ] && node_path_ok "$_sc" && node_writable "$_sc" && find_mca_charge_enable >/dev/null 2>&1; then
    printf '%s' "$_sc"
    return 0
  fi
  return 1
}

# 根据控制节点判断通用小米 smart_chg（如天玑 MTK / 非 MCA 机型 battery/smart_chg）是否可用
# 实测（Redmi K80 至尊版 / dali / MT6991）：smart_chg bit1 (0x02 = navigation) 触发内核 smart_soclmt=1，
# 支持 1-100% 精确上限（bit4 在天玑上仅限 >=80%）：
#   启用 T% 上限 = (T << 16) | 0x02 | 1 = T * 65536 + 3
#   解除上限     = 0x02 = 2（仅清 bit1，不破坏 0x30440 等其它系统标志位）
resolve_smart_chg_nav_node() {
  _ctrl="$1"
  [ -n "$_ctrl" ] || return 1
  _sc="${_ctrl%/*}/smart_chg"
  if [ -e "$_sc" ] && node_path_ok "$_sc" && node_writable "$_sc"; then
    printf '%s' "$_sc"
    return 0
  fi
  return 1
}

# 判断 smart_chg 当前是否启用了 bit4 (0x10 = smart_endurance)（零 fork）
smart_chg_endurance_on() {
  read_fast "$1" || return 1
  is_uint "$RVAL" || return 1
  [ $(( (RVAL / 16) % 2 )) -eq 1 ]
}

# 判断 smart_chg 当前是否启用了 bit1 (0x02 = smart_navigation)（零 fork）
smart_chg_nav_on() {
  read_fast "$1" || return 1
  is_uint "$RVAL" || return 1
  [ $(( (RVAL / 2) % 2 )) -eq 1 ]
}

# 判断 OPPO / 一加 / 真我 (oplus_chg_v2) 节点类型
# 实测（真我 GT7 Pro / RMX5010 / SM8750）：
#   - mmi_charging_enable: 0=停充真旁路(output_suspend，不断VBUS，0mA)，1=恢复充电；1-100% 即时可控
#   - chg_up_limit: 1,<stop>,0,<resume>,2 开启内核上限真旁路(1-99%)，0,80,0,80,2 关闭
is_oplus_mmi_node() {
  case "$1" in
    */oplus_chg/battery/mmi_charging_enable) return 0 ;;
    *) return 1 ;;
  esac
}

is_oplus_up_limit_node() {
  case "$1" in
    */oplus_chg/common/chg_up_limit) return 0 ;;
    *) return 1 ;;
  esac
}

# 探测串联电芯数（1=单电芯或默认，2=串联双电芯；供 OPLUS 单芯电压上报机型修正总压与功率）
detect_batt_cells_fast() {
  HW_CELLS=1
  _ffc="$SYS_ROOT/sys/class/oplus_chg/battery/aging_ffc_data"
  if [ -r "$_ffc" ] && read_fast "$_ffc"; then
    _rest="${RVAL#*,}"
    if [ "$_rest" != "$RVAL" ]; then
      _n="${_rest%%,*}"
      if is_uint "$_n" && [ "$_n" -ge 1 ] && [ "$_n" -le 4 ]; then
        HW_CELLS="$_n"
        return 0
      fi
    fi
  fi
  for _cf in \
    "$SYS_ROOT/sys/class/oplus_chg/battery/batt_num" \
    "$SYS_ROOT/sys/class/power_supply/battery/batt_num"
  do
    if [ -r "$_cf" ] && read_fast "$_cf" && is_uint "$RVAL" && [ "$RVAL" -ge 1 ] && [ "$RVAL" -le 4 ]; then
      HW_CELLS="$RVAL"
      return 0
    fi
  done
  if [ -d "$SYS_ROOT/sys/class/oplus_chg" ] && [ -z "$SYS_ROOT" ] && [ -d /proc/device-tree ]; then
    _dtf=$(find /proc/device-tree -maxdepth 4 -name 'oplus,batt_num' 2>/dev/null | head -n 1)
    if [ -n "$_dtf" ] && [ -r "$_dtf" ]; then
      _bn=$(od -An -tu1 -N4 "$_dtf" 2>/dev/null | awk '{print ($1*16777216)+($2*65536)+($3*256)+$4}')
      if is_uint "$_bn" && [ "$_bn" -ge 1 ] && [ "$_bn" -le 4 ]; then
        HW_CELLS="$_bn"
        return 0
      fi
    fi
  fi
  return 0
}

# 根据硬件能力与用户模式偏好（auto|precise|compat）解析当前生效的模式与控制类型（零 fork）
# 需先调用 detect_hw_fast；$1=偏好模式（默认 auto）
apply_hw_mode_pref() {
  _pref="${1:-auto}"
  case "$_pref" in
    precise|compat) ;;
    *) _pref="auto" ;;
  esac
  if [ "$HW_SUP" != "1" ]; then
    HW_MODE="compat"
    HW_CTRL_TYPE="smart_night"
    HW_ACTIVE=""
    return 0
  fi
  if [ "$_pref" = "compat" ] && [ "$HW_CAP_COMPAT" = "1" ]; then
    HW_MODE="compat"
    HW_CTRL_TYPE="smart_night"
    HW_ACTIVE="$HW_NODE"
  elif [ "$HW_CAP_PRECISE" = "1" ] && [ -n "$HW_P_TYPE" ] && [ -n "$HW_P_NODE" ]; then
    HW_MODE="precise"
    HW_CTRL_TYPE="$HW_P_TYPE"
    HW_ACTIVE="$HW_P_NODE"
  else
    HW_MODE="compat"
    HW_CTRL_TYPE="smart_night"
    HW_ACTIVE="$HW_NODE"
  fi
  return 0
}

# 零 fork 硬件模式探测并写入全局 HW_* 变量（带 hw.cache v2 缓存，记录双模硬件能力）
# 输出全局：HW_SUP, HW_NODE, HW_SOC, HW_SC, HW_SC_KIND, HW_MCA_CE, HW_CELLS,
#           HW_CAP_PRECISE, HW_CAP_COMPAT, HW_DUAL_MODE, HW_P_TYPE, HW_P_NODE,
#           HW_MODE, HW_CTRL_TYPE, HW_ACTIVE
detect_hw_fast() {
  _want_pref="${1:-auto}"
  HW_SUP=0; HW_NODE=""; HW_SOC=""; HW_SC=""; HW_SC_KIND=""; HW_MCA_CE=""
  HW_CAP_PRECISE=0; HW_CAP_COMPAT=0; HW_DUAL_MODE=0; HW_P_TYPE=""; HW_P_NODE=""
  HW_MODE="compat"; HW_CTRL_TYPE="smart_night"; HW_ACTIVE=""; HW_CELLS=1

  # 1. 优先命中有效 v2 缓存（0 stat、0 find、0 subshell）
  if [ -z "$SYS_ROOT" ] && [ -r "$HW_CACHE" ]; then
    _c_node=""; _c_soc=""; _c_sc=""; _c_sck=""; _c_mca=""; _c_cells=""
    _c_cp=""; _c_cc=""; _c_dual=""; _c_pt=""; _c_pn=""
    while IFS= read -r _hl || [ -n "$_hl" ]; do
      _hl="${_hl%$_CR}"
      case "$_hl" in
        NODE=*)        _c_node="${_hl#NODE=}" ;;
        SOC=*)         _c_soc="${_hl#SOC=}" ;;
        SC=*)          _c_sc="${_hl#SC=}" ;;
        SC_KIND=*)     _c_sck="${_hl#SC_KIND=}" ;;
        MCA_CE=*)      _c_mca="${_hl#MCA_CE=}" ;;
        CAP_PRECISE=*) _c_cp="${_hl#CAP_PRECISE=}" ;;
        CAP_COMPAT=*)  _c_cc="${_hl#CAP_COMPAT=}" ;;
        DUAL=*)        _c_dual="${_hl#DUAL=}" ;;
        P_TYPE=*)      _c_pt="${_hl#P_TYPE=}" ;;
        P_NODE=*)      _c_pn="${_hl#P_NODE=}" ;;
        CELLS=*)       _c_cells="${_hl#CELLS=}" ;;
      esac
    done < "$HW_CACHE"
    if [ -n "$_c_node" ] && [ -e "$_c_node" ] && node_path_ok "$_c_node" && \
       [ -n "$_c_cp" ] && [ -n "$_c_cc" ] && [ -n "$_c_dual" ] && \
       is_uint "$_c_cells" && [ "$_c_cells" -ge 1 ] && [ "$_c_cells" -le 4 ] && \
       { [ "$_c_cp" != "1" ] || { [ -n "$_c_pn" ] && [ -e "$_c_pn" ] && node_path_ok "$_c_pn"; }; }; then
      HW_SUP=1; HW_NODE="$_c_node"; HW_SOC="$_c_soc"; HW_SC="$_c_sc"; HW_SC_KIND="$_c_sck"
      HW_MCA_CE="$_c_mca"; HW_CELLS="$_c_cells"
      HW_CAP_PRECISE="$_c_cp"; HW_CAP_COMPAT="$_c_cc"; HW_DUAL_MODE="$_c_dual"
      HW_P_TYPE="$_c_pt"; HW_P_NODE="$_c_pn"
      apply_hw_mode_pref "$_want_pref"
      return 0
    fi
  fi

  # 2. 冷启动 / 缓存失效：走完整探测
  detect_batt_cells_fast
  HW_NODE=$(resolve_control_node 2>/dev/null)
  if [ -n "$HW_NODE" ] && [ -e "$HW_NODE" ]; then
    HW_SUP=1
    if is_oplus_mmi_node "$HW_NODE" && node_writable "$HW_NODE"; then
      HW_CAP_PRECISE=1; HW_CAP_COMPAT=0; HW_DUAL_MODE=0
      HW_P_TYPE="oplus_mmi"; HW_P_NODE="$HW_NODE"
    elif is_oplus_up_limit_node "$HW_NODE" && node_writable "$HW_NODE"; then
      HW_CAP_PRECISE=1; HW_CAP_COMPAT=0; HW_DUAL_MODE=0
      HW_P_TYPE="oplus_up_limit"; HW_P_NODE="$HW_NODE"
    else
      node_writable "$HW_NODE" && HW_CAP_COMPAT=1
      HW_MCA_CE=$(find_mca_charge_enable 2>/dev/null)
      HW_SOC=$(resolve_soc_limit_node "$HW_NODE" 2>/dev/null)
      if [ -n "$HW_SOC" ]; then
        HW_CAP_PRECISE=1; HW_P_TYPE="soc_limit"; HW_P_NODE="$HW_SOC"
      else
        HW_SC=$(resolve_smart_chg_node "$HW_NODE" 2>/dev/null)
        if [ -n "$HW_SC" ]; then
          HW_SC_KIND="smart_chg"
          HW_CAP_PRECISE=1; HW_P_TYPE="smart_chg"; HW_P_NODE="$HW_SC"
        else
          HW_SC=$(resolve_smart_chg_nav_node "$HW_NODE" 2>/dev/null)
          if [ -n "$HW_SC" ]; then
            HW_SC_KIND="smart_chg_nav"
            HW_CAP_PRECISE=1; HW_P_TYPE="smart_chg_nav"; HW_P_NODE="$HW_SC"
          fi
        fi
      fi
      [ "$HW_CAP_PRECISE" = "1" ] && [ "$HW_CAP_COMPAT" = "1" ] && HW_DUAL_MODE=1
    fi
    apply_hw_mode_pref "$_want_pref"
    if [ -z "$SYS_ROOT" ]; then
      ensure_dirs
      printf 'NODE=%s\nSOC=%s\nSC=%s\nSC_KIND=%s\nMCA_CE=%s\nCAP_PRECISE=%s\nCAP_COMPAT=%s\nDUAL=%s\nP_TYPE=%s\nP_NODE=%s\nCELLS=%s\n' \
        "$HW_NODE" "$HW_SOC" "$HW_SC" "$HW_SC_KIND" "$HW_MCA_CE" \
        "$HW_CAP_PRECISE" "$HW_CAP_COMPAT" "$HW_DUAL_MODE" "$HW_P_TYPE" "$HW_P_NODE" "$HW_CELLS" > "$HW_CACHE" 2>/dev/null
      chmod 644 "$HW_CACHE" 2>/dev/null
    fi
  fi
}

# 统一恢复正常充电（仅在当前值非默认时写入，减少无效 sysfs I/O）
# $1=可选控制节点路径 $2=可选 soc_limit 路径 $3=可选 smart_chg 路径
restore_nodes() {
  _ctrl="$1"
  _soc="${2:-}"
  _sc="${3:-}"
  if [ -z "$_ctrl" ]; then
    detect_hw_fast
    _ctrl="$HW_NODE"
    [ -z "$_soc" ] && _soc="$HW_SOC"
    [ -z "$_sc" ] && _sc="$HW_SC"
  fi
  if is_oplus_mmi_node "$_ctrl"; then
    if [ -e "$_ctrl" ]; then
      read_fast "$_ctrl"
      [ "$RVAL" != "1" ] && write_node "$_ctrl" 1
    fi
    return 0
  fi
  if is_oplus_up_limit_node "$_ctrl"; then
    if [ -e "$_ctrl" ]; then
      read_fast "$_ctrl"
      case "$RVAL" in
        1,*) write_node "$_ctrl" "0,80,0,80,2" ;;
      esac
    fi
    return 0
  fi
  if [ -z "$_soc" ] && [ -n "$_ctrl" ]; then
    _cand="${_ctrl%/*}/soc_limit"
    [ -e "$_cand" ] && node_path_ok "$_cand" && _soc="$_cand"
  fi
  if [ -z "$_sc" ] && [ -n "$_ctrl" ]; then
    _cand="${_ctrl%/*}/smart_chg"
    [ -e "$_cand" ] && node_path_ok "$_cand" && _sc="$_cand"
  fi
  if [ -n "$_soc" ] && [ -e "$_soc" ]; then
    read_fast "$_soc"
    [ "$RVAL" != "100" ] && write_node "$_soc" 100
  fi
  if [ -n "$_sc" ] && [ -e "$_sc" ]; then
    smart_chg_endurance_on "$_sc" && write_node "$_sc" 16
    smart_chg_nav_on "$_sc" && write_node "$_sc" 2
  fi
  if [ -n "$_ctrl" ] && [ -e "$_ctrl" ]; then
    read_fast "$_ctrl"
    [ "$RVAL" != "0" ] && write_node "$_ctrl" 0
  fi
  return 0
}

# ---------- 5. 安全配置系统（纯 read 解析，零 source）----------

CONF_KEYS="ENABLED MODE_PREF ENABLE_THRESHOLD DISABLE_THRESHOLD LOW_BATT_SAFETY SCHEDULE_ENABLED SCHEDULE_START SCHEDULE_END TEMP_PROTECT TEMP_HIGH TEMP_LOW APP_BYPASS APP_BYPASS_BG APP_EXIT_DELAY"

conf_default() {
  case "$1" in
    ENABLED)           printf '1' ;;
    MODE_PREF)         printf 'auto' ;;
    ENABLE_THRESHOLD)  printf '80' ;;
    DISABLE_THRESHOLD) printf '75' ;;
    LOW_BATT_SAFETY)   printf '30' ;;
    SCHEDULE_ENABLED)  printf '0' ;;
    SCHEDULE_START)    printf '23:00' ;;
    SCHEDULE_END)      printf '07:00' ;;
    TEMP_PROTECT)      printf '0' ;;
    TEMP_HIGH)         printf '42' ;;
    TEMP_LOW)          printf '38' ;;
    APP_BYPASS)        printf '0' ;;
    APP_BYPASS_BG)     printf '0' ;;
    APP_EXIT_DELAY)    printf '8' ;;
  esac
}

conf_comment() {
  case "$1" in
    ENABLED)           printf '模块总开关：1=启用 / 0=关闭（恢复充电并退出全部进程）' ;;
    MODE_PREF)         printf '工作模式偏好：auto=自动最优 / precise=精确(1-100%%) / compat=兼容(80-100%%)' ;;
    ENABLE_THRESHOLD)  printf '停止充电阈值(%%)：电量达到此值进入旁路' ;;
    DISABLE_THRESHOLD) printf '恢复充电阈值(%%)：电量降至此值恢复充电（至少低于停止阈值 5%%）' ;;
    LOW_BATT_SAFETY)   printf '低电安全线(%%)：立即旁路与指定应用旁路电量低于等于此值自动恢复充电（10-75）' ;;
    SCHEDULE_ENABLED)  printf '定时旁路开关：1=仅在时段内生效 / 0=全天生效' ;;
    SCHEDULE_START)    printf '定时开始时间(HH:MM)' ;;
    SCHEDULE_END)      printf '定时结束时间(HH:MM)，跨午夜填小于开始时间的值' ;;
    TEMP_PROTECT)      printf '高温暂停充电保护：1=启用 / 0=关闭' ;;
    TEMP_HIGH)         printf '高温暂停阈值(°C)：电池温度达到此值暂停充电（35-55）' ;;
    TEMP_LOW)          printf '高温恢复阈值(°C)：电池温度降至此值恢复充电（至少低于暂停 2°C）' ;;
    APP_BYPASS)        printf '指定应用自动旁路：1=打开名单内应用自动旁路 / 0=关闭' ;;
    APP_BYPASS_BG)     printf '后台/投屏保活旁路：1=名单内应用后台活跃服务或车机投屏时保持旁路（息屏不退）/ 0=仅主屏前台' ;;
    APP_EXIT_DELAY)    printf '离开指定应用延迟恢复(秒)：防小窗/输入法瞬间抖动（0-60）' ;;
  esac
}

# 按当前生效模式刷新 EFF_ENABLE_THRESHOLD / EFF_DISABLE_THRESHOLD（零 fork）
clamp_config_for_mode() {
  _cmode="${1:-precise}"
  RAW_ENABLE_THRESHOLD="$ENABLE_THRESHOLD"
  EFF_ENABLE_THRESHOLD="$ENABLE_THRESHOLD"
  if [ "$_cmode" = "compat" ] && [ "$EFF_ENABLE_THRESHOLD" -lt 80 ]; then
    EFF_ENABLE_THRESHOLD=80
  fi
  EFF_DISABLE_THRESHOLD="$DISABLE_THRESHOLD"
  if [ "$EFF_DISABLE_THRESHOLD" -gt $((EFF_ENABLE_THRESHOLD - 5)) ]; then
    EFF_DISABLE_THRESHOLD=$((EFF_ENABLE_THRESHOLD - 5))
    [ "$EFF_DISABLE_THRESHOLD" -lt 1 ] && EFF_DISABLE_THRESHOLD=1
  fi
}

# 安全加载配置到当前 shell 变量（纯内建参数展开，0 fork、0 source、彻底免疫注入）
# $1=可选配置文件路径（默认 $CONF_FILE）；$2=模式(precise|compat，用于生效值兜底)
load_config() {
  _cf="${1:-$CONF_FILE}"
  _mode="${2:-precise}"

  ENABLED=1
  MODE_PREF="auto"
  ENABLE_THRESHOLD=80
  DISABLE_THRESHOLD=75
  LOW_BATT_SAFETY=30
  SCHEDULE_ENABLED=0
  SCHEDULE_START="23:00"
  SCHEDULE_END="07:00"
  TEMP_PROTECT=0
  TEMP_HIGH=42
  TEMP_LOW=38
  APP_BYPASS=0
  APP_BYPASS_BG=0
  APP_EXIT_DELAY=8

  if [ -r "$_cf" ]; then
    while IFS= read -r _line || [ -n "$_line" ]; do
      _line="${_line%$_CR}"
      _trim="${_line#"${_line%%[! 	]*}"}"
      case "$_trim" in
        ''|'#'*) continue ;;
        *=*) ;;
        *) continue ;;
      esac
      _k="${_trim%%=*}"
      _k="${_k%"${_k##*[! 	]}"}"
      _v="${_trim#*=}"
      _v="${_v%%#*}"
      _v="${_v#"${_v%%[! 	]*}"}"
      _v="${_v%"${_v##*[! 	]}"}"
      case "$_k" in
        ENABLED)           case "$_v" in 0|1) ENABLED="$_v" ;; esac ;;
        MODE_PREF)         case "$_v" in auto|precise|compat) MODE_PREF="$_v" ;; esac ;;
        ENABLE_THRESHOLD)  is_uint "$_v" && ENABLE_THRESHOLD="$_v" ;;
        DISABLE_THRESHOLD) is_uint "$_v" && DISABLE_THRESHOLD="$_v" ;;
        LOW_BATT_SAFETY)   is_uint "$_v" && LOW_BATT_SAFETY="$_v" ;;
        SCHEDULE_ENABLED)  case "$_v" in 0|1) SCHEDULE_ENABLED="$_v" ;; esac ;;
        SCHEDULE_START)    valid_hhmm "$_v" && SCHEDULE_START="$_v" ;;
        SCHEDULE_END)      valid_hhmm "$_v" && SCHEDULE_END="$_v" ;;
        TEMP_PROTECT)      case "$_v" in 0|1) TEMP_PROTECT="$_v" ;; esac ;;
        TEMP_HIGH)         is_uint "$_v" && TEMP_HIGH="$_v" ;;
        TEMP_LOW)          is_uint "$_v" && TEMP_LOW="$_v" ;;
        APP_BYPASS)        case "$_v" in 0|1) APP_BYPASS="$_v" ;; esac ;;
        APP_BYPASS_BG)     case "$_v" in 0|1) APP_BYPASS_BG="$_v" ;; esac ;;
        APP_EXIT_DELAY)    is_uint "$_v" && APP_EXIT_DELAY="$_v" ;;
      esac
    done < "$_cf"
  fi

  # 范围兜底
  [ "$ENABLE_THRESHOLD" -lt 1 ] && ENABLE_THRESHOLD=1
  [ "$ENABLE_THRESHOLD" -gt 100 ] && ENABLE_THRESHOLD=100
  [ "$DISABLE_THRESHOLD" -lt 1 ] && DISABLE_THRESHOLD=1
  [ "$DISABLE_THRESHOLD" -gt 95 ] && DISABLE_THRESHOLD=95
  [ "$LOW_BATT_SAFETY" -lt 10 ] && LOW_BATT_SAFETY=10
  [ "$LOW_BATT_SAFETY" -gt 75 ] && LOW_BATT_SAFETY=75

  clamp_config_for_mode "$_mode"

  if [ "$SCHEDULE_START" = "$SCHEDULE_END" ]; then
    SCHEDULE_ENABLED=0
  fi

  [ "$TEMP_HIGH" -lt 35 ] && TEMP_HIGH=35
  [ "$TEMP_HIGH" -gt 55 ] && TEMP_HIGH=55
  [ "$TEMP_LOW" -lt 30 ] && TEMP_LOW=30
  if [ "$TEMP_LOW" -gt $((TEMP_HIGH - 2)) ]; then
    TEMP_LOW=$((TEMP_HIGH - 2))
  fi
  [ "$APP_EXIT_DELAY" -gt 60 ] && APP_EXIT_DELAY=60
}

# 将当前内存中的配置变量原子写入 $CONF_FILE（零子 shell、单次写盘）
save_config() {
  _cf="${1:-$CONF_FILE}"
  ensure_dirs
  _tmp="${_cf}.tmp.$$"
  printf '%s\n' \
    '# 自动旁路供电配置文件（安全键值格式，勿写 shell 命令）' \
    "ENABLED=$ENABLED  # 模块总开关：1=启用 / 0=关闭（恢复充电并退出全部进程）" \
    "MODE_PREF=$MODE_PREF  # 工作模式偏好：auto=自动最优 / precise=精确(1-100%) / compat=兼容(80-100%)" \
    "ENABLE_THRESHOLD=$ENABLE_THRESHOLD  # 停止充电阈值(%)：电量达到此值进入旁路" \
    "DISABLE_THRESHOLD=$DISABLE_THRESHOLD  # 恢复充电阈值(%)：电量降至此值恢复充电（至少低于停止阈值 5%）" \
    "LOW_BATT_SAFETY=$LOW_BATT_SAFETY  # 低电安全线(%)：立即旁路与指定应用旁路低于等于此值自动恢复充电（10-75）" \
    "SCHEDULE_ENABLED=$SCHEDULE_ENABLED  # 定时旁路开关：1=仅在时段内生效 / 0=全天生效" \
    "SCHEDULE_START=$SCHEDULE_START  # 定时开始时间(HH:MM)" \
    "SCHEDULE_END=$SCHEDULE_END  # 定时结束时间(HH:MM)，跨午夜填小于开始时间的值" \
    "TEMP_PROTECT=$TEMP_PROTECT  # 高温暂停充电保护：1=启用 / 0=关闭" \
    "TEMP_HIGH=$TEMP_HIGH  # 高温暂停阈值(°C)：电池温度达到此值暂停充电（35-55）" \
    "TEMP_LOW=$TEMP_LOW  # 高温恢复阈值(°C)：电池温度降至此值恢复充电（至少低于暂停 2°C）" \
    "APP_BYPASS=$APP_BYPASS  # 指定应用自动旁路：1=打开名单内应用自动旁路 / 0=关闭" \
    "APP_BYPASS_BG=$APP_BYPASS_BG  # 后台/投屏保活旁路：1=后台活跃服务或车机投屏时保持旁路（息屏不退）/ 0=仅主屏前台" \
    "APP_EXIT_DELAY=$APP_EXIT_DELAY  # 离开指定应用延迟恢复(秒)：防小窗/输入法瞬间抖动（0-60）" \
    > "$_tmp" 2>/dev/null || { rm -f "$_tmp" 2>/dev/null; return 1; }
  mv -f "$_tmp" "$_cf" 2>/dev/null || { rm -f "$_tmp" 2>/dev/null; return 1; }
  return 0
}

# 首次初始化或从旧版 config.sh 无缝迁移
ensure_config() {
  ensure_dirs
  if [ -f "$CONF_FILE" ]; then
    return 0
  fi
  if [ -f "$LEGACY_CONF_FILE" ]; then
    load_config "$LEGACY_CONF_FILE" precise
    save_config "$CONF_FILE"
    return $?
  fi
  if [ -f "$MODULE_DIR/config.sh" ]; then
    load_config "$MODULE_DIR/config.sh" precise
    save_config "$CONF_FILE"
    return $?
  fi
  load_config "/dev/null" precise
  save_config "$CONF_FILE"
}

# ---------- 6. 定时窗口计算（半开区间 [START, END)）----------

# 判断当前时间（或 $3 指定的 HH:MM，便于单测）是否在 [start, end) 窗口内（零 subshell）
# $1=START $2=END $3=可选 NOW_HHMM
in_schedule() {
  _s="$1"; _e="$2"
  _now="${3:-$(date '+%H:%M')}"
  valid_hhmm "$_s" && valid_hhmm "$_e" && valid_hhmm "$_now" || return 1
  [ "$_s" = "$_e" ] && return 1
  _sh="${_s%%:*}"; _sh="${_sh#0}"; _smin="${_s##*:}"; _smin="${_smin#0}"
  _eh="${_e%%:*}"; _eh="${_eh#0}"; _emin="${_e##*:}"; _emin="${_emin#0}"
  _nh="${_now%%:*}"; _nh="${_nh#0}"; _nmin="${_now##*:}"; _nmin="${_nmin#0}"
  _sm=$(( _sh * 60 + _smin ))
  _em=$(( _eh * 60 + _emin ))
  _nm=$(( _nh * 60 + _nmin ))
  if [ "$_sm" -lt "$_em" ]; then
    [ "$_nm" -ge "$_sm" ] && [ "$_nm" -lt "$_em" ]
  else
    [ "$_nm" -ge "$_sm" ] || [ "$_nm" -lt "$_em" ]
  fi
}

# 计算距下一个 HH:MM:00 还有多少秒（范围 1..86400，零内层 subshell）
# $1=目标 HH:MM $2=可选当前 HH:MM:SS（便于单测）
secs_until_hhmm() {
  _target="$1"
  _now_hms="${2:-$(date '+%H:%M:%S')}"
  _th="${_target%%:*}"; _th="${_th#0}"
  _tm="${_target##*:}"; _tm="${_tm#0}"
  _nh="${_now_hms%%:*}"; _nh="${_nh#0}"
  _rest="${_now_hms#*:}"
  _nm="${_rest%%:*}"; _nm="${_nm#0}"
  _ns="${_rest##*:}"; _ns="${_ns#0}"
  _t_sec=$(( _th * 3600 + _tm * 60 ))
  _n_sec=$(( _nh * 3600 + _nm * 60 + _ns ))
  _diff=$(( _t_sec - _n_sec ))
  [ "$_diff" -le 0 ] && _diff=$(( _diff + 86400 ))
  printf '%d' "$_diff"
}

# ---------- 7. 电池遥测读取（零 fork 全内建）----------

# 读取电池与电源状态到 BAT_* 变量（0 subshell、0 外部进程）
read_battery() {
  read_fast "$CAP_FILE"; BAT_CAP="$RVAL"
  is_uint "$BAT_CAP" || BAT_CAP=""

  read_fast "$STAT_FILE"; BAT_STATUS="${RVAL:-Unknown}"

  read_fast "$CUR_FILE"; BAT_CUR_UA="$RVAL"
  is_int "$BAT_CUR_UA" || BAT_CUR_UA="0"
  # OPLUS/一加/真我 oplus_chg_v2 驱动的 current_now 单位为 mA（其余平台为 uA），统一归一化为 uA
  if [ -d "$SYS_ROOT/sys/class/oplus_chg" ] && [ "$BAT_CUR_UA" != "0" ]; then
    _acur="${BAT_CUR_UA#-}"
    if [ "$_acur" -lt 25000 ]; then
      BAT_CUR_UA=$(( BAT_CUR_UA * 1000 ))
    fi
  fi

  read_fast "$VOLT_FILE"; BAT_VOLT_UV="$RVAL"
  is_uint "$BAT_VOLT_UV" || BAT_VOLT_UV="0"
  # 少数内核将 voltage_now 以 mV 上报（<20000），统一归一化为 uV
  if [ "$BAT_VOLT_UV" -gt 0 ] && [ "$BAT_VOLT_UV" -lt 20000 ]; then
    BAT_VOLT_UV=$(( BAT_VOLT_UV * 1000 ))
  fi

  read_fast "$TEMP_FILE"; BAT_TEMP_DC="$RVAL"
  is_int "$BAT_TEMP_DC" || BAT_TEMP_DC=""

  read_fast "$CHGTYPE_FILE"; BAT_CHARGE_TYPE="${RVAL:-Unknown}"

  BAT_POWERED=0
  BAT_PLUG_TYPE="none"
  for _pair in "usb:usb" "wireless:wireless" "ac:ac" "dc:dc"; do
    _dir="${_pair%%:*}"
    _tag="${_pair#*:}"
    _onf="$PS_ROOT/$_dir/online"
    if [ -r "$_onf" ]; then
      read_fast "$_onf"
      if [ "$RVAL" = "1" ]; then
        BAT_POWERED=1
        BAT_PLUG_TYPE="$_tag"
        break
      fi
    fi
  done
  # USB 细分为 AC/USB（USB_CDP 为电脑口归为 usb；天玑 usb/type 常为 Unknown，兜底读 real_type）
  if [ "$BAT_PLUG_TYPE" = "usb" ]; then
    for _tf in "$PS_ROOT/usb/type" "$PS_ROOT/usb/real_type"; do
      if [ -r "$_tf" ] && read_fast "$_tf"; then
        case "$RVAL" in
          *DCP*|*PD*|*HVDCP*|*VOOC*|*UFCS*|*PPS*|*QC*|Fast*) BAT_PLUG_TYPE="ac"; break ;;
        esac
      fi
    done
  fi

  # 电流正负方向自动识别与归一化（统一为：负值=充电，正值=放电；零 fork 零性能开销）
  # 仅在未插电放电态（BAT_POWERED=0）以 >=50mA 真实放电电流标定，彻底避免插电弱充误判：
  #   标准内核（高通/玄戒/OPLUS 等）：放电 > +50mA → CUR_SIGN=1
  #   反向内核（部分 MTK/旧内核）：    放电 < -50mA → CUR_SIGN=-1（自动取反归一化）
  BAT_CUR_SIGN=1
  if read_fast "$CUR_SIGN_FILE"; then
    case "$RVAL" in
      -1|1) BAT_CUR_SIGN="$RVAL" ;;
    esac
  fi
  if [ "$BAT_POWERED" = "0" ] && [ "$BAT_STATUS" = "Discharging" ] && is_int "$BAT_CUR_UA"; then
    _det_sign=""
    if [ "$BAT_CUR_UA" -lt -50000 ]; then
      _det_sign="-1"
    elif [ "$BAT_CUR_UA" -gt 50000 ]; then
      _det_sign="1"
    fi
    if [ -n "$_det_sign" ] && { [ "$_det_sign" != "$BAT_CUR_SIGN" ] || [ ! -r "$CUR_SIGN_FILE" ]; }; then
      BAT_CUR_SIGN="$_det_sign"
      ensure_dirs
      printf '%s\n' "$BAT_CUR_SIGN" > "$CUR_SIGN_FILE" 2>/dev/null
      chmod 644 "$CUR_SIGN_FILE" 2>/dev/null
    fi
  fi
  if [ "$BAT_CUR_SIGN" = "-1" ] && is_int "$BAT_CUR_UA" && [ "$BAT_CUR_UA" != "0" ]; then
    BAT_CUR_UA=$(( -BAT_CUR_UA ))
  fi

  # 零 fork 探测当前协商充电协议（BAT_PROTO）
  BAT_PROTO="none"
  if [ "$BAT_POWERED" = "1" ]; then
    if [ "$BAT_PLUG_TYPE" = "wireless" ]; then
      BAT_PROTO="WIRELESS"
      if [ -d "$SYS_ROOT/sys/class/oplus_chg" ] && read_fast "$SYS_ROOT/sys/class/oplus_chg/common/protocol_type"; then
        case "$RVAL" in
          2) BAT_PROTO="AIRSVOOC" ;;
          1) BAT_PROTO="AIRVOOC" ;;
        esac
      elif read_fast "$PS_ROOT/wireless/real_type"; then
        case "$RVAL" in
          ''|Unknown|UNKNOWN|N/A|none|None|0) ;;
          *) BAT_PROTO="$RVAL" ;;
        esac
      fi
    else
      # 1. OPLUS / 一加 / 真我 (oplus_chg_v2) 内核 protocol_type_show 权威协议码
      if [ -d "$SYS_ROOT/sys/class/oplus_chg" ]; then
        if read_fast "$SYS_ROOT/sys/class/oplus_chg/common/protocol_type"; then
          case "$RVAL" in
            2) BAT_PROTO="SUPERVOOC" ;;
            1) BAT_PROTO="VOOC" ;;
            6) BAT_PROTO="UFCS" ;;
            5) BAT_PROTO="PD_PPS" ;;
            4) BAT_PROTO="QC" ;;
            3) BAT_PROTO="USB_PD" ;;
          esac
        fi
        # PPS / VOOC 运行态实时标志补充（部分版本 protocol_type 报 3=PD 或 0 时仍可识别 PPS/VOOC）
        if [ "$BAT_PROTO" = "none" ] || [ "$BAT_PROTO" = "USB_PD" ]; then
          if read_fast "$SYS_ROOT/sys/class/oplus_chg/battery/ppschg_ing" && is_uint "$RVAL" && [ "$RVAL" -gt 0 ]; then
            BAT_PROTO="PD_PPS"
          elif [ "$BAT_PROTO" = "none" ] && read_fast "$SYS_ROOT/sys/class/oplus_chg/battery/voocchg_ing" && is_uint "$RVAL" && [ "$RVAL" -gt 0 ]; then
            BAT_PROTO="VOOC"
          fi
        fi
      fi
      # 2. 小米 Surge MCA / 高通 / 联发科通用协议节点（按准确度从高到低）
      if [ "$BAT_PROTO" = "none" ]; then
        for _pf in \
          "$SYS_ROOT/sys/class/xm_power/charger/charger_common/real_type" \
          "$SYS_ROOT/sys/class/qcom-battery/real_type" \
          "$PS_ROOT/usb/real_type" \
          "$PS_ROOT/usb/type"
        do
          if [ -r "$_pf" ] && read_fast "$_pf"; then
            case "$RVAL" in
              ''|Unknown|UNKNOWN|N/A|none|None|0|Invalid|invalid) continue ;;
              *) BAT_PROTO="$RVAL"; break ;;
            esac
          fi
        done
      fi
      # 3. 兜底：若仍未识别则回退供电口类型
      if [ "$BAT_PROTO" = "none" ]; then
        case "$BAT_PLUG_TYPE" in
          ac) BAT_PROTO="AC" ;;
          dc) BAT_PROTO="DC" ;;
          *)  BAT_PROTO="USB" ;;
        esac
      fi
    fi
    # 清理协议值中的控制字符与分号，确保严格单行协议安全
    BAT_PROTO="${BAT_PROTO%%;*}"
  fi
}

# 判定电池是否确实在以较大电流充入（>0.5A）
is_actively_charging() {
  [ "$BAT_STATUS" = "Charging" ] || return 1
  case "$BAT_CHARGE_TYPE" in
    N/A|None|none) return 1 ;;
  esac
  is_int "$BAT_CUR_UA" || return 1
  [ "$BAT_CUR_UA" -lt -500000 ]
}

# 权威判定当前是否真正处于旁路状态（0/1），结果同时写入 BYPASS_VAL（零 fork）
# 需先调用 read_battery；$1=CTRL_TYPE $2=CONTROL_NODE $3=PRECISE_NODE $4=可选 MCA_CE 路径
compute_bypass_fast() {
  _ctype="$1"; _ctrl="$2"; _pnode="$3"; _mc="${4:-}"
  BYPASS_VAL=0
  [ "$BAT_POWERED" = "1" ] || return 0
  case "$_ctype" in
    soc_limit|precise)
      if [ -n "$_pnode" ] && [ -e "$_pnode" ]; then
        read_fast "$_pnode"
        is_uint "$RVAL" || RVAL=100
        [ "$RVAL" -lt 100 ] && BYPASS_VAL=1
      fi
      return 0
      ;;
    smart_chg)
      if [ -n "$_pnode" ] && [ -e "$_pnode" ] && smart_chg_endurance_on "$_pnode"; then
        if [ -z "$_mc" ]; then
          for _cand in \
            "$SYS_ROOT/sys/class/xm_power/charger/charge_interface/charge_enable" \
            "$SYS_ROOT/sys/devices/platform/mca_charge_interface/charge_enable" \
            "$SYS_ROOT/sys/devices/platform/soc/soc:mca_charge_interface/charge_enable"
          do
            [ -r "$_cand" ] && { _mc="$_cand"; break; }
          done
        fi
        if [ -n "$_mc" ]; then
          read_fast "$_mc"
          case "$RVAL" in
            *"soc_limit 0"*) BYPASS_VAL=1; return 0 ;;
          esac
        fi
        is_actively_charging || BYPASS_VAL=1
      fi
      return 0
      ;;
    smart_chg_nav)
      if [ -n "$_pnode" ] && [ -e "$_pnode" ] && smart_chg_nav_on "$_pnode"; then
        is_actively_charging || BYPASS_VAL=1
      fi
      return 0
      ;;
    oplus_mmi)
      if [ -n "$_ctrl" ] && [ -e "$_ctrl" ]; then
        read_fast "$_ctrl"
        if [ "$RVAL" = "0" ]; then
          is_actively_charging || BYPASS_VAL=1
        fi
      fi
      return 0
      ;;
    oplus_up_limit)
      if [ -n "$_ctrl" ] && [ -e "$_ctrl" ]; then
        read_fast "$_ctrl"
        case "$RVAL" in
          1,*) is_actively_charging || BYPASS_VAL=1 ;;
        esac
      fi
      return 0
      ;;
  esac
  if [ -n "$_ctrl" ] && [ -e "$_ctrl" ]; then
    read_fast "$_ctrl"
    if [ "$RVAL" = "1" ]; then
      is_actively_charging || BYPASS_VAL=1
    fi
  fi
}

compute_bypass_active() {
  compute_bypass_fast "$1" "$2" "$3" "${4:-}"
  printf '%s' "$BYPASS_VAL"
}

# ---------- 8. 临时覆盖状态（零 fork 读取，支持 :autoen 联动标记）----------

read_override_fast() {
  OV_VAL="auto"
  OV_AUTO_EN=0
  read_fast "$OVERRIDE_FILE" || return 0
  case "$RVAL" in
    full) OV_VAL="full" ;;
    bypass:*:autoen)
      _oc="${RVAL#bypass:}"
      _oc="${_oc%:autoen}"
      if is_uint "$_oc" && [ "$_oc" -ge 1 ] && [ "$_oc" -le 100 ]; then
        OV_VAL="bypass:$_oc"
        OV_AUTO_EN=1
      fi
      ;;
    bypass:*)
      _oc="${RVAL#bypass:}"
      if is_uint "$_oc" && [ "$_oc" -ge 1 ] && [ "$_oc" -le 100 ]; then
        OV_VAL="bypass:$_oc"
      fi
      ;;
  esac
}

read_override() {
  read_override_fast
  printf '%s' "$OV_VAL"
}

set_override() {
  ensure_dirs
  case "$1" in
    auto|"") rm -f "$OVERRIDE_FILE" 2>/dev/null ;;
    full)    printf 'full\n' > "$OVERRIDE_FILE" 2>/dev/null ;;
    bypass:*:autoen|bypass:*) printf '%s\n' "$1" > "$OVERRIDE_FILE" 2>/dev/null ;;
    *) return 1 ;;
  esac
}

# 用户主动接管其他规则时，剥离 :autoen 联动归属标记（保留立即旁路本身，不再意外连带关闭总开关）
demote_override_autoen() {
  read_override_fast
  if [ "$OV_AUTO_EN" = "1" ]; then
    case "$OV_VAL" in
      bypass:*) set_override "$OV_VAL" ;;
    esac
  fi
}

clear_override() {
  rm -f "$OVERRIDE_FILE" 2>/dev/null
}

# ---------- 8.5 指定应用自动旁路名单（零 source、零 fork 查表）----------

# 严格校验 Android 包名白名单（防注入与路径穿越）
valid_pkg_name() {
  case "$1" in
    ''|*[!A-Za-z0-9._-]*|*..*|.*|*.) return 1 ;;
    *.*) return 0 ;;
    *) return 1 ;;
  esac
}

# 零 fork 加载白名单应用至全局 APP_SET（"|pkg1|pkg2|"）与 APP_COUNT
load_apps_fast() {
  APP_SET="|"
  APP_COUNT=0
  [ -r "$APPS_FILE" ] || return 0
  while IFS= read -r _al || [ -n "$_al" ]; do
    _al="${_al%$_CR}"
    _al="${_al#"${_al%%[! 	]*}"}"
    _al="${_al%"${_al##*[! 	]}"}"
    case "$_al" in ''|'#'*) continue ;; esac
    valid_pkg_name "$_al" || continue
    case "$APP_SET" in
      *"|$_al|"*) continue ;;
    esac
    APP_SET="${APP_SET}${_al}|"
    APP_COUNT=$((APP_COUNT + 1))
  done < "$APPS_FILE"
  return 0
}

# 零 fork O(1) 判定包名是否在白名单中（需先 load_apps_fast）
app_in_list() {
  [ -n "$1" ] || return 1
  case "$APP_SET" in
    *"|$1|"*) return 0 ;;
    *) return 1 ;;
  esac
}

# 原子保存白名单应用（接收逗号或空格分隔的包名串；去重并严格校验）
# 写入全局 SAVED_APP_COUNT
save_apps() {
  ensure_dirs
  _raw="$1"
  _seen="|"
  _cnt=0
  _tmp="${APPS_FILE}.tmp.$$"
  : > "$_tmp" 2>/dev/null || return 1
  _old_ifs="$IFS"
  IFS=', 	
'
  for _p in $_raw; do
    IFS="$_old_ifs"
    _p="${_p%$_CR}"
    [ -n "$_p" ] || continue
    if ! valid_pkg_name "$_p"; then
      rm -f "$_tmp" 2>/dev/null
      return 2
    fi
    case "$_seen" in
      *"|$_p|"*) continue ;;
    esac
    _seen="${_seen}${_p}|"
    printf '%s\n' "$_p" >> "$_tmp" 2>/dev/null || { rm -f "$_tmp" 2>/dev/null; return 1; }
    _cnt=$((_cnt + 1))
  done
  IFS="$_old_ifs"
  mv -f "$_tmp" "$APPS_FILE" 2>/dev/null || { rm -f "$_tmp" 2>/dev/null; return 1; }
  SAVED_APP_COUNT="$_cnt"
  return 0
}

# 零 fork 从 logcat events（wm_set_resumed_activity / wm_resume_activity / am_resume_activity）提取包名
# 输出至全局 EVT_PKG
extract_pkg_from_event() {
  EVT_PKG=""
  case "$1" in
    *"["*"/"*)
      _eb="${1#*[}"
      _el="${_eb%%/*}"
      _ep="${_el##*,}"
      _ep="${_ep##* }"
      if valid_pkg_name "$_ep"; then
        EVT_PKG="$_ep"
        return 0
      fi
      ;;
  esac
  return 1
}

# 一次性查询当前前台应用包名（仅在插电初判 / 亮屏 / 开启瞬间按需调用，绝不轮询）
# 零 heredoc（不依赖 TMPDIR），熄屏/AOD(state=OFF/DOZE) 自动忽略；输出至全局 FG_PKG
get_foreground_pkg() {
  FG_PKG=""
  if [ -n "${BYPASS_MOCK_FG_FILE:-}" ] && [ -r "$BYPASS_MOCK_FG_FILE" ]; then
    read_fast "$BYPASS_MOCK_FG_FILE" && valid_pkg_name "$RVAL" && { FG_PKG="$RVAL"; return 0; }
    return 1
  fi
  [ -n "$SYS_ROOT" ] && return 1
  command -v dumpsys >/dev/null 2>&1 || return 1
  _cand=$(dumpsys window displays 2>/dev/null | awk '
    /Display\{#0 / {
      if (index($0, "state=OFF") > 0 || index($0, "state=DOZE") > 0) { off=1; exit }
    }
    /mFocusedApp=.*\// {
      sub(/\/.*/, ""); sub(/.* /, "");
      if ($0 ~ /^[A-Za-z0-9._-]+$/ && index($0, ".") > 0) { found=1; print; exit }
    }
    /mCurrentFocus=.*\// {
      sub(/\/.*/, ""); sub(/.* /, "");
      if (!fb && $0 ~ /^[A-Za-z0-9._-]+$/ && index($0, ".") > 0) fb=$0
    }
    END { if (!off && !found && fb) print fb }
  ')
  if valid_pkg_name "$_cand"; then
    FG_PKG="$_cand"
    return 0
  fi
  return 1
}

# 检测名单内应用是否正在活跃运行于后台前台服务（FGS/音乐/导航/CarWith 投屏）或任意屏幕/虚拟副屏（TOP/BTOP）
# 严格排除普通闲置缓存进程（CAC/CACC/CEM/LAST/SVC），仅在「已插电 + APP_BYPASS_BG=1」按需调用；输出至全局 BG_PKG
get_bg_bypass_pkg() {
  BG_PKG=""
  if [ -n "${BYPASS_MOCK_BG_FILE:-}" ] && [ -r "$BYPASS_MOCK_BG_FILE" ]; then
    while IFS= read -r _mb || [ -n "$_mb" ]; do
      _mb="${_mb%$_CR}"
      valid_pkg_name "$_mb" || continue
      if app_in_list "$_mb"; then
        BG_PKG="$_mb"
        return 0
      fi
    done < "$BYPASS_MOCK_BG_FILE"
    return 1
  fi
  [ -n "$SYS_ROOT" ] && return 1
  [ "${APP_COUNT:-0}" -gt 0 ] || return 1
  command -v dumpsys >/dev/null 2>&1 || return 1

  # 1. 首选 dumpsys activity lru（~24ms）：单次精准覆盖所有屏幕 TOP/BTOP 与后台活跃前台服务 FGS/BFGS/IMPF/PER
  #    兼容 Android 12–17 格式（空格或斜杠前缀，如 " FGS " / "/FGS " / "/TOP "）
  _cand=$(dumpsys activity lru 2>/dev/null | awk -v saved="$APP_SET" '
    /#[0-9]+:/ {
      # 严格匹配活跃态（TOP/BTOP/FGS/BFGS/IMPF/PER/PERU），排除 CAC/CACC/CEM/LAST/SVC/HOME 等缓存后台
      if ($0 !~ /[ \t\/](TOP|BTOP|FGS|BFGS|IMPF|PER|PERU)[ \t]/) next
      for (i = 1; i <= NF; i++) {
        if ($i ~ /^[0-9]+:[A-Za-z][A-Za-z0-9._:-]*\//) {
          p = $i
          sub(/^[0-9]+:/, "", p)
          sub(/\/.*/, "", p)
          sub(/:.*/, "", p)
          if (index(saved, "|" p "|") > 0) {
            print p
            exit
          }
        }
      }
    }
  ')
  if valid_pkg_name "$_cand"; then
    BG_PKG="$_cand"
    return 0
  fi

  # 2. 兜底：跨所有物理屏与虚拟投屏显示器检查可见焦点窗口（不因主屏 Display#0 息屏而中止）
  _cand=$(dumpsys window displays 2>/dev/null | awk -v saved="$APP_SET" '
    /(mFocusedApp|mCurrentFocus)=.*\// {
      s = $0
      sub(/.*(mFocusedApp|mCurrentFocus)=/, "", s)
      sub(/\/.*/, "", s)
      sub(/.* /, "", s)
      if (index(saved, "|" s "|") > 0) {
        print s
        exit
      }
    }
  ')
  if valid_pkg_name "$_cand"; then
    BG_PKG="$_cand"
    return 0
  fi
  return 1
}

# ---------- 9. 进程安全校验、清理与事件派发 ----------

pid_cmdline_fast() {
  CMDLINE_VAL=""
  _p="$1"
  is_uint "$_p" || return 1
  [ "$_p" -le 2 ] && return 1
  [ -r "$PROC_ROOT/$_p/cmdline" ] || return 1
  # 严禁直接 tr < /proc/<pid>/cmdline：进程刚退出时内核 read() 返回 -ESRCH (-1)，
  # Android toybox 的 tr 会陷入 100% CPU 死循环。先经 cat 管道交给 tr 可彻底规避。
  CMDLINE_VAL=$(cat "$PROC_ROOT/$_p/cmdline" 2>/dev/null | tr '\0' ' ' 2>/dev/null)
  [ -n "$CMDLINE_VAL" ]
}

pid_cmdline() {
  pid_cmdline_fast "$1" || return 1
  printf '%s' "$CMDLINE_VAL"
}

pid_matches() {
  _p="$1"; _pat="$2"
  pid_cmdline_fast "$_p" || return 1
  case "$CMDLINE_VAL" in
    $_pat) return 0 ;;
    *) return 1 ;;
  esac
}

# 快路径校验：若 /proc/<pid>/comm 存在且非 sh/bash，0 fork 立即拒绝复用 PID
_pid_is_shell_comm() {
  [ -r "$PROC_ROOT/$1/comm" ] || return 0
  read_fast "$PROC_ROOT/$1/comm"
  case "$RVAL" in
    sh|dash|bash|mksh|ash|busybox) return 0 ;;
    *) return 1 ;;
  esac
}

pid_is_daemon() {
  _pid="$1"
  is_uint "$_pid" || return 1
  [ "$_pid" -le 2 ] && return 1
  _pid_is_shell_comm "$_pid" || return 1
  pid_cmdline_fast "$_pid" || return 1
  case "$CMDLINE_VAL " in
    "sh $MODULE_DIR/bypassd.sh "*|\
    "/system/bin/sh $MODULE_DIR/bypassd.sh "*|\
    "/bin/sh $MODULE_DIR/bypassd.sh "*|\
    "/usr/bin/sh $MODULE_DIR/bypassd.sh "*|\
    "bash $MODULE_DIR/bypassd.sh "*|\
    "/usr/bin/bash $MODULE_DIR/bypassd.sh "*) return 0 ;;
    *) return 1 ;;
  esac
}

pid_is_legacy_daemon() {
  _pid="$1"
  is_uint "$_pid" || return 1
  [ "$_pid" -le 2 ] && return 1
  _pid_is_shell_comm "$_pid" || return 1
  pid_cmdline_fast "$_pid" || return 1
  case "$CMDLINE_VAL " in
    "sh $MODULE_DIR/auto_bypass.sh "*|\
    "/system/bin/sh $MODULE_DIR/auto_bypass.sh "*|\
    "/bin/sh $MODULE_DIR/auto_bypass.sh "*) return 0 ;;
    *) return 1 ;;
  esac
}

pid_is_supervisor() {
  _pid="$1"
  is_uint "$_pid" || return 1
  [ "$_pid" -le 2 ] && return 1
  _pid_is_shell_comm "$_pid" || return 1
  pid_cmdline_fast "$_pid" || return 1
  case "$CMDLINE_VAL " in
    "sh $MODULE_DIR/supervise.sh "*|\
    "/system/bin/sh $MODULE_DIR/supervise.sh "*|\
    "/bin/sh $MODULE_DIR/supervise.sh "*|\
    "/usr/bin/sh $MODULE_DIR/supervise.sh "*|\
    "bash $MODULE_DIR/supervise.sh "*|\
    "/usr/bin/bash $MODULE_DIR/supervise.sh "*) return 0 ;;
    *) return 1 ;;
  esac
}

pid_is_sleep() {
  _pid="$1"
  is_uint "$_pid" || return 1
  [ "$_pid" -le 2 ] && return 1
  read_fast "$PROC_ROOT/$_pid/comm"
  [ "$RVAL" = "sleep" ] && return 0
  pid_cmdline_fast "$_pid" || return 1
  case "$CMDLINE_VAL" in
    sleep\ *|*/sleep\ *) return 0 ;;
  esac
  # Android mksh 内建 sleep 无独立 sleep 进程：须同时满足 nanosleep 且为本模块守护子 shell，防 PID 复用误杀
  read_fast "$PROC_ROOT/$_pid/wchan"
  case "$RVAL" in
    *nanosleep*) pid_is_daemon "$_pid" && return 0 ;;
  esac
  return 1
}

pid_is_logcat() {
  _pid="$1"
  pid_cmdline_fast "$_pid" || return 1
  case "$CMDLINE_VAL" in
    "logcat "*"battery_status:I"*|\
    "/system/bin/logcat "*"battery_status:I"*|\
    *"/logcat "*"battery_status:I"*|\
    *"fake_logcat "*"battery_status:I"*) return 0 ;;
    *) return 1 ;;
  esac
}

pid_is_app_logcat() {
  _pid="$1"
  pid_cmdline_fast "$_pid" || return 1
  case "$CMDLINE_VAL" in
    "logcat "*"wm_set_resumed_activity:I"*|\
    "/system/bin/logcat "*"wm_set_resumed_activity:I"*|\
    *"/logcat "*"wm_set_resumed_activity:I"*|\
    *"fake_logcat "*"wm_set_resumed_activity:I"*|\
    *"fake_app_logcat "*"wm_set_resumed_activity:I"*) return 0 ;;
    *) return 1 ;;
  esac
}

# 零 subshell 查找守护 PID，写入全局 DPID_VAL
# 极速快路径：pid 存活 + comm 为 shell + fd/3 的 inode 严格等于 event.fifo（-ef 零 fork 内核校验！）
daemon_pid_fast() {
  DPID_VAL=""
  for _f in "$DAEMON_PID_FILE" "$DAEMON_LOCK/pid"; do
    read_fast "$_f" || continue
    _p="$RVAL"
    is_uint "$_p" && [ "$_p" -gt 2 ] && [ -d "$PROC_ROOT/$_p" ] || continue
    if [ "$PROC_ROOT" = "/proc" ] && [ -p "$EVENT_FIFO" ] && [ "$PROC_ROOT/$_p/fd/3" -ef "$EVENT_FIFO" ]; then
      if _pid_is_shell_comm "$_p"; then
        DPID_VAL="$_p"
        return 0
      fi
    fi
    if pid_is_daemon "$_p"; then
      DPID_VAL="$_p"
      return 0
    fi
  done
  return 1
}

daemon_pid() {
  daemon_pid_fast || return 1
  printf '%s' "$DPID_VAL"
}

supervisor_pid_fast() {
  SPID_VAL=""
  read_fast "$SUPERVISE_LOCK/pid" || return 1
  if pid_is_supervisor "$RVAL"; then
    SPID_VAL="$RVAL"
    return 0
  fi
  return 1
}

supervisor_pid() {
  supervisor_pid_fast || return 1
  printf '%s' "$SPID_VAL"
}

# 安全递归查杀进程树（拒绝非数字、<=2 与调用者自身）
kill_tree() {
  _p="$1"
  is_uint "$_p" || return 1
  [ "$_p" -le 2 ] && return 1
  [ "$_p" = "$$" ] && return 1
  if command -v pgrep >/dev/null 2>&1; then
    for _c in $(pgrep -P "$_p" 2>/dev/null); do
      kill_tree "$_c"
    done
  fi
  kill -9 "$_p" 2>/dev/null
  return 0
}

kill_tree_if() {
  _p="$1"; _pat="$2"
  pid_matches "$_p" "$_pat" || return 1
  kill_tree "$_p"
}

# 清理可能残留的 logcat 孤儿（电池事件流 + 前台应用事件流）
# 默认仅按精确 PID 文件清理（0 pgrep、省 ~76ms）；传 force 时全量 pgrep 扫尾（用于旧版升级/崩溃自愈）
sweep_logcat() {
  _force="${1:-}"
  _killed=0
  if [ -f "$LOGCAT_PID_FILE" ]; then
    _lp=$(read_line "$LOGCAT_PID_FILE")
    if pid_is_logcat "$_lp"; then
      kill -9 "$_lp" 2>/dev/null
      _killed=1
    fi
    rm -f "$LOGCAT_PID_FILE" 2>/dev/null
  fi
  if [ -f "$APP_LOGCAT_PID_FILE" ]; then
    _alp=$(read_line "$APP_LOGCAT_PID_FILE")
    if pid_is_app_logcat "$_alp"; then
      kill -9 "$_alp" 2>/dev/null
      _killed=1
    fi
    rm -f "$APP_LOGCAT_PID_FILE" 2>/dev/null
  fi
  if [ "$_force" = "force" ] && command -v pgrep >/dev/null 2>&1; then
    for _p in $(pgrep -f "battery_status:I" 2>/dev/null); do
      pid_is_logcat "$_p" && kill -9 "$_p" 2>/dev/null
    done
    for _p in $(pgrep -f "wm_set_resumed_activity:I" 2>/dev/null); do
      pid_is_app_logcat "$_p" && kill -9 "$_p" 2>/dev/null
    done
  fi
}

# 清理守护可能残留的子进程（按 cmdline/comm 核验，防 PID 复用误杀）
cleanup_daemon_children() {
  _force="${1:-}"
  if [ -f "$TIMER_SLEEP_PID_FILE" ]; then
    _cp=$(read_line "$TIMER_SLEEP_PID_FILE")
    pid_is_sleep "$_cp" && kill -9 "$_cp" 2>/dev/null
    rm -f "$TIMER_SLEEP_PID_FILE" 2>/dev/null
  fi
  for _pf in "$TIMER_PID_FILE" "$FEEDER_PID_FILE" "$APP_FEEDER_PID_FILE"; do
    if [ -f "$_pf" ]; then
      _cp=$(read_line "$_pf")
      if pid_is_daemon "$_cp" && [ "$_cp" != "$$" ]; then
        kill_tree "$_cp"
      fi
      rm -f "$_pf" 2>/dev/null
    fi
  done
  sweep_logcat "$_force"
}

# 向事件驱动守护发送非阻塞控制事件（零 fork：主进程内 O_RDWR 打开写完即关）
send_event() {
  [ -p "$EVENT_FIFO" ] || return 1
  daemon_pid_fast || return 1
  exec 4<>"$EVENT_FIFO" 2>/dev/null || return 1
  printf '%s\n' "$1" >&4 2>/dev/null
  _se_rc=$?
  exec 4>&- 2>/dev/null
  return "$_se_rc"
}

# 停止全部模块进程并恢复充电（供 webui stop/关闭总开关、customize 升级、uninstall 共用）
stop_all_services() {
  ensure_dirs
  # 1. 先落停止标记：看护看到后绝不会再拉起守护
  : > "$STOP_FLAG" 2>/dev/null

  _sp=$(supervisor_pid 2>/dev/null)
  _dp=$(daemon_pid 2>/dev/null)

  # 2. 优先向守护发送 FIFO EVT:STOP（20ms 细粒度等待优雅退出，若处于内核写冷却期则自动延长等待防误杀）
  if [ -n "$_dp" ]; then
    send_event "EVT:STOP" 2>/dev/null
    node_write_cooldown_rem
    _stop_lim=25
    [ "$NODE_CD_REM_CS" -gt 0 ] && _stop_lim=150
    _i=0
    while [ -d "$PROC_ROOT/$_dp" ] && [ "$_i" -lt "$_stop_lim" ]; do
      sleep 0.02; _i=$((_i + 1))
    done
  fi

  # 3. 若看护仍存活（如处于退避等待中），再发 TERM（先短等 20ms 让 wait 自然收尾）
  if [ -n "$_sp" ] && [ -d "$PROC_ROOT/$_sp" ]; then
    sleep 0.02
    if [ -d "$PROC_ROOT/$_sp" ] && pid_is_supervisor "$_sp"; then
      kill "$_sp" 2>/dev/null
      _i=0
      while [ -d "$PROC_ROOT/$_sp" ] && [ "$_i" -lt 15 ]; do
        sleep 0.03; _i=$((_i + 1))
      done
      [ -d "$PROC_ROOT/$_sp" ] && pid_is_supervisor "$_sp" && kill_tree "$_sp"
    fi
  fi
  rm -rf "$SUPERVISE_LOCK" 2>/dev/null

  # 4. 若守护仍存活，TERM → 超时强杀
  if [ -n "$_dp" ] && [ -d "$PROC_ROOT/$_dp" ] && pid_is_daemon "$_dp"; then
    kill "$_dp" 2>/dev/null
    _i=0
    while [ -d "$PROC_ROOT/$_dp" ] && [ "$_i" -lt 25 ]; do
      sleep 0.04; _i=$((_i + 1))
    done
    [ -d "$PROC_ROOT/$_dp" ] && pid_is_daemon "$_dp" && kill_tree "$_dp"
  fi

  # 5. 清理残留子进程、锁与覆盖状态
  cleanup_daemon_children
  rm -rf "$DAEMON_LOCK" 2>/dev/null
  rm -f "$DAEMON_PID_FILE" "$EVENT_FIFO" "$ENGINE_FILE" "$THERMAL_FILE" "$APP_STATE_FILE" 2>/dev/null
  clear_override

  # 6. 兜底恢复充电节点
  restore_nodes
  return 0
}

# 脱离宿主管家/WebUI 应用的 cgroup 与 OOM 评分（防 HyperOS/Android 墓碑/应用冻结器把守护冻死）
# 纯内建写盘，零 fork；迁移至根 cgroup（与 init 一致）并设系统守护级 oom_score_adj
escape_cgroup() {
  [ -z "$SYS_ROOT" ] || return 0
  _ep="${1:-$$}"
  is_uint "$_ep" || return 0
  for _cg in \
    /sys/fs/cgroup/cgroup.procs \
    /dev/memcg/cgroup.procs \
    /dev/cpuctl/cgroup.procs \
    /dev/cpuset/cgroup.procs \
    /dev/blkio/cgroup.procs \
    /dev/stune/cgroup.procs \
    /acct/cgroup.procs \
    /sys/fs/cgroup/freezer/cgroup.procs \
    /dev/freezer/cgroup.procs
  do
    [ -w "$_cg" ] && printf '%s\n' "$_ep" > "$_cg" 2>/dev/null
  done
  [ -w "/proc/$_ep/oom_score_adj" ] && printf '%s\n' "-900" > "/proc/$_ep/oom_score_adj" 2>/dev/null
  return 0
}

# 启动看护与守护（幂等，独立会话 setsid + 双 fork 脱离宿主应用并关闭多余 fd）
start_all_services() {
  ensure_dirs
  rm -f "$STOP_FLAG" 2>/dev/null
  if ! supervisor_pid >/dev/null 2>&1; then
    if command -v setsid >/dev/null 2>&1; then
      ( setsid sh "$MODULE_DIR/supervise.sh" </dev/null >/dev/null 2>&1 3>&- 4>&- 6>&- 7>&- 8>&- 9>&- & )
    else
      ( sh "$MODULE_DIR/supervise.sh" </dev/null >/dev/null 2>&1 3>&- 4>&- 6>&- 7>&- 8>&- 9>&- & )
    fi
    # 等待守护拉起并建立 FIFO（20ms 细粒度，常规 40-80ms 完成，最多 1.6 秒）
    _i=0
    while [ "$_i" -lt 80 ]; do
      daemon_pid_fast && [ -p "$EVENT_FIFO" ] && break
      sleep 0.02
      _i=$((_i + 1))
    done
  else
    send_event "EVT:RELOAD" 2>/dev/null
  fi
  return 0
}

# ---------- 10. 控制中心伴生壳（无图标 TileService + 零轮询 inotifyd 哨兵）----------

# 极速检测伴生壳是否已安装（热路径零 fork；单测可通过 BYPASS_MOCK_TILE_INSTALLED 打桩）
tile_app_installed_fast() {
  if [ -n "${BYPASS_MOCK_TILE_INSTALLED:-}" ]; then
    [ "$BYPASS_MOCK_TILE_INSTALLED" = "1" ]
    return $?
  fi
  [ -d "$TILE_APP_DIR" ]
}

# 权威检测伴生壳是否已安装（安装/升级/卸载路径使用）
tile_app_installed_strict() {
  if [ -n "${BYPASS_MOCK_TILE_INSTALLED:-}" ]; then
    [ "$BYPASS_MOCK_TILE_INSTALLED" = "1" ]
    return $?
  fi
  if command -v pm >/dev/null 2>&1; then
    _tp=$(pm path "$TILE_PKG" 2>/dev/null)
    case "$_tp" in
      package:*) return 0 ;;
      *) return 1 ;;
    esac
  fi
  [ -d "$TILE_APP_DIR" ]
}

tile_app_vercode() {
  if [ -n "${BYPASS_MOCK_TILE_VERCODE:-}" ]; then
    printf '%s' "$BYPASS_MOCK_TILE_VERCODE"
    return 0
  fi
  if command -v dumpsys >/dev/null 2>&1; then
    dumpsys package "$TILE_PKG" 2>/dev/null | awk '/versionCode=/{sub(/.*versionCode=/,""); sub(/[^0-9].*/,""); print; exit}'
  fi
}

# 读取系统开机计数（普通 App 零权限可读，用于临时 Root 重启掉 Root 瞬间识别）
get_boot_count_fast() {
  BOOT_CNT_VAL=""
  if [ -n "${BYPASS_MOCK_BOOT_COUNT:-}" ]; then
    BOOT_CNT_VAL="$BYPASS_MOCK_BOOT_COUNT"
    return 0
  fi
  if read_fast "$BOOT_COUNT_FILE" && is_uint "$RVAL"; then
    BOOT_CNT_VAL="$RVAL"
    return 0
  fi
  if command -v settings >/dev/null 2>&1; then
    _bc=$(settings get global boot_count 2>/dev/null)
    _bc="${_bc%$_CR}"
    if is_uint "$_bc"; then
      BOOT_CNT_VAL="$_bc"
      ensure_dirs
      printf '%s\n' "$_bc" > "$BOOT_COUNT_FILE" 2>/dev/null
      return 0
    fi
  fi
  BOOT_CNT_VAL="0"
  return 0
}

# 刷新开机计数缓存（在开机/启动桥接/安装时调用，防止临时 Root 跨重启复用旧值）
refresh_boot_count() {
  rm -f "$BOOT_COUNT_FILE" 2>/dev/null
  get_boot_count_fast
}

# 准备伴生壳私有沙盒目录，并严格继承 App 自身 UID/GID 与 SELinux Enforcing 上下文
tile_ensure_sandbox() {
  [ -d "$TILE_APP_DIR" ] || return 1
  ensure_dirs
  TILE_UID=""; TILE_GID=""; TILE_SECTX=""
  _st=$(stat -c '%u %g %C' "$TILE_APP_DIR" 2>/dev/null)
  if [ -n "$_st" ]; then
    TILE_UID="${_st%% *}"
    _rest="${_st#* }"
    TILE_GID="${_rest%% *}"
    TILE_SECTX="${_rest#* }"
  fi
  is_uint "$TILE_UID" || TILE_UID=""
  is_uint "$TILE_GID" || TILE_GID=""
  case "$TILE_SECTX" in
    ''|'?'|'unlabeled') TILE_SECTX="" ;;
  esac

  mkdir -p "$TILE_FILES_DIR" "$TILE_CMD_DIR" 2>/dev/null || return 1
  chmod 0700 "$TILE_FILES_DIR" "$TILE_CMD_DIR" 2>/dev/null
  # 预先创建 state.kv 并一次性打好 UID/GID 与 SELinux 上下文，后续 sync 原地覆写实现 0 fork (<2ms)
  if [ ! -f "$TILE_STATE_FILE" ]; then
    : > "$TILE_STATE_FILE" 2>/dev/null || return 1
  fi
  chmod 0644 "$TILE_STATE_FILE" 2>/dev/null
  if [ -n "$TILE_UID" ] && [ -n "$TILE_GID" ]; then
    chown "$TILE_UID:$TILE_GID" "$TILE_FILES_DIR" "$TILE_CMD_DIR" "$TILE_STATE_FILE" 2>/dev/null
  fi
  if [ -n "$TILE_SECTX" ] && command -v chcon >/dev/null 2>&1; then
    chcon "$TILE_SECTX" "$TILE_FILES_DIR" "$TILE_CMD_DIR" "$TILE_STATE_FILE" 2>/dev/null
  fi
  printf 'UID=%s\nGID=%s\nSECTX=%s\n' "$TILE_UID" "$TILE_GID" "$TILE_SECTX" > "$TILE_META_FILE" 2>/dev/null
  return 0
}

_load_tile_meta_fast() {
  TILE_UID=""; TILE_GID=""; TILE_SECTX=""
  if [ -r "$TILE_META_FILE" ]; then
    while IFS= read -r _tml || [ -n "$_tml" ]; do
      _tml="${_tml%$_CR}"
      case "$_tml" in
        UID=*)   TILE_UID="${_tml#UID=}" ;;
        GID=*)   TILE_GID="${_tml#GID=}" ;;
        SECTX=*) TILE_SECTX="${_tml#SECTX=}" ;;
      esac
    done < "$TILE_META_FILE"
  fi
  if [ -z "$TILE_UID" ] && [ -d "$TILE_APP_DIR" ]; then
    tile_ensure_sandbox
  fi
}

# 将当前实时状态极速写入伴生壳沙盒 state.kv（已存在文件原地单次 write 覆写，0 chmod/chown/chcon/mv fork，耗时 ~1-2ms！）
# $1=可选 ACK_SEQ（点击回执） $2=可选 ACK_ERR $3=可选 "keep"（已载入 HW/配置/电池状态时免重读）
sync_tile_state_fast() {
  _ack_seq="${1:-}"
  _ack_err="${2:-}"
  _keep="${3:-}"
  [ -d "$TILE_APP_DIR" ] || return 0
  if [ ! -f "$TILE_STATE_FILE" ]; then
    tile_ensure_sandbox || return 1
  fi

  if [ "$_keep" != "keep" ]; then
    detect_hw_fast
    load_config "$CONF_FILE" "precise"
    apply_hw_mode_pref "$MODE_PREF"
    clamp_config_for_mode "$HW_MODE"
    read_battery
  fi

  _pnode="$HW_SOC"
  case "$HW_CTRL_TYPE" in
    smart_chg|smart_chg_nav) _pnode="$HW_SC" ;;
  esac
  compute_bypass_fast "$HW_CTRL_TYPE" "$HW_NODE" "$_pnode" "$HW_MCA_CE"

  _t_alive=0
  daemon_pid_fast && _t_alive=1

  _t_therm=0
  [ "$_t_alive" = "1" ] && read_fast "$THERMAL_FILE" && [ "$RVAL" = "1" ] && _t_therm=1

  _t_app=""
  if [ "$_t_alive" = "1" ] && [ "$APP_BYPASS" = "1" ] && read_fast "$APP_STATE_FILE" && valid_pkg_name "$RVAL"; then
    _t_app="$RVAL"
  fi

  read_override_fast
  _t_ov="auto"; _t_oc=0
  case "$OV_VAL" in
    full)     _t_ov="full" ;;
    bypass:*) _t_ov="bypass"; _t_oc="${OV_VAL#bypass:}" ;;
  esac

  _t_sched_act=0
  if [ "$SCHEDULE_ENABLED" = "1" ] && in_schedule "$SCHEDULE_START" "$SCHEDULE_END"; then
    _t_sched_act=1
  fi
  _t_eff_en="$ENABLED"
  [ "$SCHEDULE_ENABLED" = "1" ] && [ "$_t_sched_act" = "0" ] && _t_eff_en=0

  get_boot_count_fast

  # 单调保留 ACK_SEQ：带 seq 调用时落盘记录，无参调用（如 bypassd/webui 异步刷新）时沿用上次 seq，绝不覆写清空！
  if [ -n "$_ack_seq" ]; then
    printf '%s:%s\n' "$_ack_seq" "$_ack_err" > "$TILE_ACK_FILE" 2>/dev/null
  elif read_fast "$TILE_ACK_FILE"; then
    _ack_seq="${RVAL%%:*}"
    _ack_err="${RVAL#*:}"
  fi

  # 单次内置 printf 原地写入（<512B 单 syscall，自动保留既有 inode/UID/GID/SELinux 标签，0 外部 fork！）
  # 末行带 END=1 完整性哨兵供伴生壳核验，杜绝任何半截读
  printf 'BOOT_COUNT=%s\nACK_SEQ=%s\nACK_ERR=%s\nSUPPORTED=%s\nENABLED=%s\nEFF_ENABLED=%s\nMODE=%s\nDUAL_MODE=%s\nPOWERED=%s\nCAP=%s\nCHARGE_STATUS=%s\nBYPASS=%s\nOVERRIDE=%s\nOVERRIDE_CAP=%s\nOVERRIDE_AUTO_EN=%s\nLOW_BATT_SAFETY=%s\nENABLE_THRESHOLD=%s\nSCHEDULE_ENABLED=%s\nSCHEDULE_START=%s\nSCHEDULE_END=%s\nSCHEDULE_ACTIVE=%s\nTEMP_PROTECT=%s\nTEMP_HIGH=%s\nTEMP_LOW=%s\nTHERMAL_PAUSED=%s\nAPP_BYPASS_PKG=%s\nDAEMON_ALIVE=%s\nEND=1\n' \
    "$BOOT_CNT_VAL" "$_ack_seq" "$_ack_err" "$HW_SUP" "$ENABLED" "$_t_eff_en" "$HW_MODE" "$HW_DUAL_MODE" \
    "$BAT_POWERED" "${BAT_CAP:-0}" "$BAT_STATUS" "$BYPASS_VAL" "$_t_ov" "$_t_oc" "$OV_AUTO_EN" \
    "$LOW_BATT_SAFETY" "$EFF_ENABLE_THRESHOLD" "$SCHEDULE_ENABLED" "$SCHEDULE_START" "$SCHEDULE_END" "$_t_sched_act" \
    "$TEMP_PROTECT" "$TEMP_HIGH" "$TEMP_LOW" "$_t_therm" "$_t_app" "$_t_alive" \
    > "$TILE_STATE_FILE" 2>/dev/null || return 1
  return 0
}

pid_is_tile_bridge() {
  _pid="$1"
  is_uint "$_pid" || return 1
  [ "$_pid" -le 2 ] && return 1
  pid_cmdline_fast "$_pid" || return 1
  case "$CMDLINE_VAL" in
    *tile_bridge.sh*--daemon*|*inotifyd*tile_bridge.sh*) return 0 ;;
    *) return 1 ;;
  esac
}

pid_is_tile_ino() {
  _pid="$1"
  is_uint "$_pid" || return 1
  [ "$_pid" -le 2 ] && return 1
  pid_cmdline_fast "$_pid" || return 1
  case "$CMDLINE_VAL" in
    *inotifyd*"$TILE_PKG"*|*inotifyd*tile_bridge.sh*) return 0 ;;
    *) return 1 ;;
  esac
}

tile_bridge_pid_fast() {
  TBPID_VAL=""
  read_fast "$TILE_BRIDGE_PID_FILE" || return 1
  if pid_is_tile_bridge "$RVAL"; then
    TBPID_VAL="$RVAL"
    return 0
  fi
  return 1
}

stop_tile_bridge() {
  if read_fast "$TILE_INO_PID_FILE" && pid_is_tile_ino "$RVAL"; then
    kill -9 "$RVAL" 2>/dev/null
  fi
  if tile_bridge_pid_fast; then
    kill "$TBPID_VAL" 2>/dev/null
    _ti=0
    while [ -d "$PROC_ROOT/$TBPID_VAL" ] && [ "$_ti" -lt 10 ]; do
      sleep 0.02; _ti=$((_ti + 1))
    done
    [ -d "$PROC_ROOT/$TBPID_VAL" ] && pid_is_tile_bridge "$TBPID_VAL" && kill_tree "$TBPID_VAL"
  fi
  if command -v pgrep >/dev/null 2>&1; then
    for _p in $(pgrep -f "tile_bridge.sh" 2>/dev/null); do
      pid_is_tile_bridge "$_p" && kill -9 "$_p" 2>/dev/null
    done
    for _p in $(pgrep -f "$TILE_PKG/files/cmd" 2>/dev/null); do
      pid_is_tile_ino "$_p" && kill -9 "$_p" 2>/dev/null
    done
  fi
  rm -rf "$TILE_BRIDGE_LOCK" 2>/dev/null
  rm -f "$TILE_BRIDGE_PID_FILE" "$TILE_INO_PID_FILE" "$TILE_FIFO" 2>/dev/null
  return 0
}

# 启动单进程常驻零轮询伴生壳哨兵（inotifyd - 管道直驱，平时 0 CPU，点击零 fork ~15-25ms 回执）
# 必须先确认沙盒与 state.kv 均可写（防止 Android FBE 首次解锁前 CE 加密存储未就绪就误判成功）
start_tile_bridge() {
  [ -f "$MODULE_DIR/disable" ] && return 0
  [ -x "$MODULE_DIR/tile_bridge.sh" ] || return 1
  tile_app_installed_fast || return 0
  tile_ensure_sandbox || return 1
  refresh_boot_count
  sync_tile_state_fast || return 1

  if tile_bridge_pid_fast; then
    escape_cgroup "$TBPID_VAL"
    return 0
  fi

  # 严格关闭 3/4/6/7/8/9 防锁句柄与 FIFO 泄漏；以独立会话启动单进程常驻哨兵
  if command -v setsid >/dev/null 2>&1; then
    ( setsid sh "$MODULE_DIR/tile_bridge.sh" --daemon </dev/null >/dev/null 2>&1 3>&- 4>&- 6>&- 7>&- 8>&- 9>&- & )
  else
    ( sh "$MODULE_DIR/tile_bridge.sh" --daemon </dev/null >/dev/null 2>&1 3>&- 4>&- 6>&- 7>&- 8>&- 9>&- & )
  fi
  _wi=0
  while [ "$_wi" -lt 30 ]; do
    tile_bridge_pid_fast && return 0
    sleep 0.02
    _wi=$((_wi + 1))
  done
  return 1
}

# 安装伴生壳 APK（优先免临时文件流式静默安装，被国产 ROM 拦截时自动导出至 Download 引导手动安装）
# 返回值：0=静默安装成功，2=被系统拦截已导出手动安装，1=失败/缺少 APK
install_tile_apk() {
  [ -r "$TILE_APK_PATH" ] || return 1
  _sz=$(wc -c < "$TILE_APK_PATH" 2>/dev/null)
  _sz="${_sz##* }"
  is_uint "$_sz" && [ "$_sz" -gt 0 ] || return 1

  _ok=0
  if command -v pm >/dev/null 2>&1; then
    _out=$(pm install -r --user 0 -S "$_sz" < "$TILE_APK_PATH" 2>&1)
    case "$_out" in
      *Success*) _ok=1 ;;
    esac
    if [ "$_ok" != "1" ]; then
      _tmp_apk="/data/local/tmp/bypass_tiles.apk"
      cp -f "$TILE_APK_PATH" "$_tmp_apk" 2>/dev/null && chmod 0644 "$_tmp_apk" 2>/dev/null
      if [ -r "$_tmp_apk" ]; then
        _out2=$(pm install -r -i com.android.vending --user 0 "$_tmp_apk" 2>&1)
        case "$_out2" in
          *Success*) _ok=1 ;;
          *)
            _out3=$(pm install -r --user 0 "$_tmp_apk" 2>&1)
            case "$_out3" in
              *Success*) _ok=1 ;;
            esac
            ;;
        esac
        rm -f "$_tmp_apk" 2>/dev/null
      fi
    fi
  fi

  if [ "$_ok" = "1" ]; then
    # 加入系统电池优化白名单，降低国产 ROM 墓碑冻结影响
    command -v dumpsys >/dev/null 2>&1 && dumpsys deviceidle whitelist "+$TILE_PKG" >/dev/null 2>&1
    stop_tile_bridge
    tile_ensure_sandbox
    start_tile_bridge
    sync_tile_state_fast
    return 0
  fi

  # 降级兜底：导出至 /sdcard/Download 供用户手动一键安装
  mkdir -p "${TILE_DOWNLOAD_APK%/*}" 2>/dev/null
  if cp -f "$TILE_APK_PATH" "$TILE_DOWNLOAD_APK" 2>/dev/null; then
    chmod 0644 "$TILE_DOWNLOAD_APK" 2>/dev/null
    return 2
  fi
  return 1
}

# 卸载伴生壳 APK 并清理控制中心磁贴与哨兵
uninstall_tile_apk() {
  stop_tile_bridge
  if command -v cmd >/dev/null 2>&1; then
    for _cls in MasterTileService InstantBypassTileService TempFullTileService ScheduleTileService ThermalTileService; do
      cmd statusbar remove-tile "$TILE_PKG/.$_cls" >/dev/null 2>&1
    done
  fi
  if command -v pm >/dev/null 2>&1 && tile_app_installed_strict; then
    pm uninstall "$TILE_PKG" >/dev/null 2>&1 || pm uninstall --user 0 "$TILE_PKG" >/dev/null 2>&1
  fi
  rm -f "$TILE_META_FILE" "$TILE_BRIDGE_PID_FILE" 2>/dev/null
  return 0
}
