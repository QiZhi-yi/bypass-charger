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
LEGACY_CONF_FILE="$DATA_DIR/config.sh"
ORIG_ENV_FILE="$DATA_DIR/orig.env"
FORCE_FLAG="$DATA_DIR/allow_unsupported"

LOG_FILE="$DATA_DIR/bypass.log"
WEBUI_LOG_FILE="$DATA_DIR/webui.log"
NODE_CACHE="$STATE_DIR/node.path"
HW_CACHE="$STATE_DIR/hw.cache"
LEGACY_NODE_CACHE="$MODULE_DIR/node.path"

NODE_LOCK="$RUN_DIR/node.lock"
LOG_LOCK="$RUN_DIR/log.lock"
EVENT_FIFO="$RUN_DIR/event.fifo"
DAEMON_LOCK="$RUN_DIR/daemon.lock"
SUPERVISE_LOCK="$RUN_DIR/supervise.lock"
DAEMON_PID_FILE="$RUN_DIR/daemon.pid"
FEEDER_PID_FILE="$RUN_DIR/feeder.pid"
LOGCAT_PID_FILE="$RUN_DIR/logcat.pid"
TIMER_PID_FILE="$RUN_DIR/timer.pid"
TIMER_SLEEP_PID_FILE="$RUN_DIR/timer_sleep.pid"
STOP_FLAG="$RUN_DIR/stop.flag"
OVERRIDE_FILE="$RUN_DIR/override"
ENGINE_FILE="$RUN_DIR/engine"
THERMAL_FILE="$RUN_DIR/thermal"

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

# 只允许写 /sys/ 下的四种已知安全节点，拒绝路径穿越
# 若启用了测试桩 BYPASS_SYS_ROOT，则要求前缀匹配 "$SYS_ROOT/sys/"
node_path_ok() {
  _p="$1"
  [ -n "$_p" ] || return 1
  case "$_p" in
    *..*) return 1 ;;
  esac
  if [ -n "$SYS_ROOT" ]; then
    case "$_p" in
      "$SYS_ROOT"/sys/*/smart_night|"$SYS_ROOT"/sys/*/night_charging|"$SYS_ROOT"/sys/*/soc_limit|"$SYS_ROOT"/sys/*/smart_chg) return 0 ;;
      *) return 1 ;;
    esac
  else
    case "$_p" in
      /sys/*/smart_night|/sys/*/night_charging|/sys/*/soc_limit|/sys/*/smart_chg) return 0 ;;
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
# $1=节点路径 $2=待写值
write_node() {
  _p="$1"; _v="$2"
  node_path_ok "$_p" || return 1
  [ -e "$_p" ] || return 1
  ensure_dirs
  if command -v flock >/dev/null 2>&1; then
    (
      flock -n 9 || exit 1
      printf '%s\n' "$_v" > "$_p" 2>/dev/null
    ) 9>"$NODE_LOCK"
  else
    printf '%s\n' "$_v" > "$_p" 2>/dev/null
  fi
}

# 只读探测控制节点（绝不写任何节点）
find_control_node() {
  _sr="$SYS_ROOT"
  for _pattern in \
    "$_sr/sys/devices/platform/smart_charge/smart_night" \
    "$_sr/sys/devices/platform/*/smart_night" \
    "$_sr/sys/devices/platform/*/*/smart_night" \
    "$_sr/sys/class/power_supply/battery/night_charging" \
    "$_sr/sys/class/qcom-battery/night_charging"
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

# 零 fork 硬件模式探测并写入全局 HW_* 变量（带 hw.cache 缓存，避免每次调 stat）
# 输出全局：HW_SUP, HW_NODE, HW_SOC, HW_SC, HW_MCA_CE, HW_MODE, HW_CTRL_TYPE, HW_ACTIVE
detect_hw_fast() {
  HW_SUP=0; HW_NODE=""; HW_SOC=""; HW_SC=""; HW_MCA_CE=""
  HW_MODE="compat"; HW_CTRL_TYPE="smart_night"; HW_ACTIVE=""

  # 1. 优先命中有效缓存（0 stat、0 find、0 subshell）
  if [ -z "$SYS_ROOT" ] && [ -r "$HW_CACHE" ]; then
    _c_node=""; _c_soc=""; _c_sc=""; _c_mca=""; _c_mode=""; _c_type=""; _c_act=""
    while IFS= read -r _hl || [ -n "$_hl" ]; do
      _hl="${_hl%$_CR}"
      case "$_hl" in
        NODE=*)      _c_node="${_hl#NODE=}" ;;
        SOC=*)       _c_soc="${_hl#SOC=}" ;;
        SC=*)        _c_sc="${_hl#SC=}" ;;
        MCA_CE=*)    _c_mca="${_hl#MCA_CE=}" ;;
        MODE=*)      _c_mode="${_hl#MODE=}" ;;
        CTRL_TYPE=*) _c_type="${_hl#CTRL_TYPE=}" ;;
        ACTIVE=*)    _c_act="${_hl#ACTIVE=}" ;;
      esac
    done < "$HW_CACHE"
    if [ -n "$_c_node" ] && [ -e "$_c_node" ] && node_path_ok "$_c_node" && \
       [ -n "$_c_act" ] && [ -e "$_c_act" ] && node_path_ok "$_c_act"; then
      HW_SUP=1; HW_NODE="$_c_node"; HW_SOC="$_c_soc"; HW_SC="$_c_sc"
      HW_MCA_CE="$_c_mca"; HW_MODE="$_c_mode"; HW_CTRL_TYPE="$_c_type"; HW_ACTIVE="$_c_act"
      return 0
    fi
  fi

  # 2. 冷启动 / 缓存失效：走完整探测
  HW_NODE=$(resolve_control_node 2>/dev/null)
  if [ -n "$HW_NODE" ] && [ -e "$HW_NODE" ]; then
    HW_SUP=1
    HW_MCA_CE=$(find_mca_charge_enable 2>/dev/null)
    HW_SOC=$(resolve_soc_limit_node "$HW_NODE" 2>/dev/null)
    if [ -n "$HW_SOC" ]; then
      HW_MODE="precise"
      HW_CTRL_TYPE="soc_limit"
      HW_ACTIVE="$HW_SOC"
    else
      HW_SC=$(resolve_smart_chg_node "$HW_NODE" 2>/dev/null)
      if [ -n "$HW_SC" ]; then
        HW_MODE="precise"
        HW_CTRL_TYPE="smart_chg"
        HW_ACTIVE="$HW_SC"
      else
        HW_SC=$(resolve_smart_chg_nav_node "$HW_NODE" 2>/dev/null)
        if [ -n "$HW_SC" ]; then
          HW_MODE="precise"
          HW_CTRL_TYPE="smart_chg_nav"
          HW_ACTIVE="$HW_SC"
        else
          HW_MODE="compat"
          HW_CTRL_TYPE="smart_night"
          HW_ACTIVE="$HW_NODE"
        fi
      fi
    fi
    if [ -z "$SYS_ROOT" ]; then
      ensure_dirs
      printf 'NODE=%s\nSOC=%s\nSC=%s\nMCA_CE=%s\nMODE=%s\nCTRL_TYPE=%s\nACTIVE=%s\n' \
        "$HW_NODE" "$HW_SOC" "$HW_SC" "$HW_MCA_CE" "$HW_MODE" "$HW_CTRL_TYPE" "$HW_ACTIVE" > "$HW_CACHE" 2>/dev/null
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

CONF_KEYS="ENABLED ENABLE_THRESHOLD DISABLE_THRESHOLD SCHEDULE_ENABLED SCHEDULE_START SCHEDULE_END TEMP_PROTECT TEMP_HIGH TEMP_LOW"

conf_default() {
  case "$1" in
    ENABLED)           printf '1' ;;
    ENABLE_THRESHOLD)  printf '80' ;;
    DISABLE_THRESHOLD) printf '75' ;;
    SCHEDULE_ENABLED)  printf '0' ;;
    SCHEDULE_START)    printf '23:00' ;;
    SCHEDULE_END)      printf '07:00' ;;
    TEMP_PROTECT)      printf '0' ;;
    TEMP_HIGH)         printf '42' ;;
    TEMP_LOW)          printf '38' ;;
  esac
}

conf_comment() {
  case "$1" in
    ENABLED)           printf '模块总开关：1=启用 / 0=关闭（恢复充电并退出全部进程）' ;;
    ENABLE_THRESHOLD)  printf '停止充电阈值(%%)：电量达到此值进入旁路' ;;
    DISABLE_THRESHOLD) printf '恢复充电阈值(%%)：电量降至此值恢复充电（至少低于停止阈值 5%%）' ;;
    SCHEDULE_ENABLED)  printf '定时旁路开关：1=仅在时段内生效 / 0=全天生效' ;;
    SCHEDULE_START)    printf '定时开始时间(HH:MM)' ;;
    SCHEDULE_END)      printf '定时结束时间(HH:MM)，跨午夜填小于开始时间的值' ;;
    TEMP_PROTECT)      printf '高温暂停充电保护：1=启用 / 0=关闭' ;;
    TEMP_HIGH)         printf '高温暂停阈值(°C)：电池温度达到此值暂停充电（35-55）' ;;
    TEMP_LOW)          printf '高温恢复阈值(°C)：电池温度降至此值恢复充电（至少低于暂停 2°C）' ;;
  esac
}

# 安全加载配置到当前 shell 变量（纯内建参数展开，0 fork、0 source、彻底免疫注入）
# $1=可选配置文件路径（默认 $CONF_FILE）；$2=模式(precise|compat，用于生效值兜底)
load_config() {
  _cf="${1:-$CONF_FILE}"
  _mode="${2:-precise}"

  ENABLED=1
  ENABLE_THRESHOLD=80
  DISABLE_THRESHOLD=75
  SCHEDULE_ENABLED=0
  SCHEDULE_START="23:00"
  SCHEDULE_END="07:00"
  TEMP_PROTECT=0
  TEMP_HIGH=42
  TEMP_LOW=38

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
        ENABLE_THRESHOLD)  is_uint "$_v" && ENABLE_THRESHOLD="$_v" ;;
        DISABLE_THRESHOLD) is_uint "$_v" && DISABLE_THRESHOLD="$_v" ;;
        SCHEDULE_ENABLED)  case "$_v" in 0|1) SCHEDULE_ENABLED="$_v" ;; esac ;;
        SCHEDULE_START)    valid_hhmm "$_v" && SCHEDULE_START="$_v" ;;
        SCHEDULE_END)      valid_hhmm "$_v" && SCHEDULE_END="$_v" ;;
        TEMP_PROTECT)      case "$_v" in 0|1) TEMP_PROTECT="$_v" ;; esac ;;
        TEMP_HIGH)         is_uint "$_v" && TEMP_HIGH="$_v" ;;
        TEMP_LOW)          is_uint "$_v" && TEMP_LOW="$_v" ;;
      esac
    done < "$_cf"
  fi

  # 范围兜底
  [ "$ENABLE_THRESHOLD" -lt 1 ] && ENABLE_THRESHOLD=1
  [ "$ENABLE_THRESHOLD" -gt 100 ] && ENABLE_THRESHOLD=100
  [ "$DISABLE_THRESHOLD" -lt 1 ] && DISABLE_THRESHOLD=1
  [ "$DISABLE_THRESHOLD" -gt 95 ] && DISABLE_THRESHOLD=95

  RAW_ENABLE_THRESHOLD="$ENABLE_THRESHOLD"
  EFF_ENABLE_THRESHOLD="$ENABLE_THRESHOLD"
  if [ "$_mode" = "compat" ] && [ "$EFF_ENABLE_THRESHOLD" -lt 80 ]; then
    EFF_ENABLE_THRESHOLD=80
  fi

  EFF_DISABLE_THRESHOLD="$DISABLE_THRESHOLD"
  if [ "$EFF_DISABLE_THRESHOLD" -gt $((EFF_ENABLE_THRESHOLD - 5)) ]; then
    EFF_DISABLE_THRESHOLD=$((EFF_ENABLE_THRESHOLD - 5))
    [ "$EFF_DISABLE_THRESHOLD" -lt 1 ] && EFF_DISABLE_THRESHOLD=1
  fi

  if [ "$SCHEDULE_START" = "$SCHEDULE_END" ]; then
    SCHEDULE_ENABLED=0
  fi

  [ "$TEMP_HIGH" -lt 35 ] && TEMP_HIGH=35
  [ "$TEMP_HIGH" -gt 55 ] && TEMP_HIGH=55
  [ "$TEMP_LOW" -lt 30 ] && TEMP_LOW=30
  if [ "$TEMP_LOW" -gt $((TEMP_HIGH - 2)) ]; then
    TEMP_LOW=$((TEMP_HIGH - 2))
  fi
}

# 将当前内存中的配置变量原子写入 $CONF_FILE（零子 shell、单次写盘）
save_config() {
  _cf="${1:-$CONF_FILE}"
  ensure_dirs
  _tmp="${_cf}.tmp.$$"
  printf '%s\n' \
    '# 自动旁路供电配置文件（安全键值格式，勿写 shell 命令）' \
    "ENABLED=$ENABLED  # 模块总开关：1=启用 / 0=关闭（恢复充电并退出全部进程）" \
    "ENABLE_THRESHOLD=$ENABLE_THRESHOLD  # 停止充电阈值(%)：电量达到此值进入旁路" \
    "DISABLE_THRESHOLD=$DISABLE_THRESHOLD  # 恢复充电阈值(%)：电量降至此值恢复充电（至少低于停止阈值 5%）" \
    "SCHEDULE_ENABLED=$SCHEDULE_ENABLED  # 定时旁路开关：1=仅在时段内生效 / 0=全天生效" \
    "SCHEDULE_START=$SCHEDULE_START  # 定时开始时间(HH:MM)" \
    "SCHEDULE_END=$SCHEDULE_END  # 定时结束时间(HH:MM)，跨午夜填小于开始时间的值" \
    "TEMP_PROTECT=$TEMP_PROTECT  # 高温暂停充电保护：1=启用 / 0=关闭" \
    "TEMP_HIGH=$TEMP_HIGH  # 高温暂停阈值(°C)：电池温度达到此值暂停充电（35-55）" \
    "TEMP_LOW=$TEMP_LOW  # 高温恢复阈值(°C)：电池温度降至此值恢复充电（至少低于暂停 2°C）" \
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

  read_fast "$VOLT_FILE"; BAT_VOLT_UV="$RVAL"
  is_uint "$BAT_VOLT_UV" || BAT_VOLT_UV="0"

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
          USB_DCP|USB_PD*|USB_HVDCP*|Fast*|QC*|PD*) BAT_PLUG_TYPE="ac"; break ;;
        esac
      fi
    done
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

# ---------- 8. 临时覆盖状态（零 fork 读取）----------

read_override_fast() {
  OV_VAL="auto"
  read_fast "$OVERRIDE_FILE" || return 0
  case "$RVAL" in
    full) OV_VAL="full" ;;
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
    bypass:*) printf '%s\n' "$1" > "$OVERRIDE_FILE" 2>/dev/null ;;
    *) return 1 ;;
  esac
}

clear_override() {
  rm -f "$OVERRIDE_FILE" 2>/dev/null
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
  read_fast "$PROC_ROOT/$_pid/wchan"
  case "$RVAL" in
    *nanosleep*) return 0 ;;
  esac
  pid_cmdline_fast "$_pid" || return 1
  case "$CMDLINE_VAL" in
    sleep\ *|*/sleep\ *) return 0 ;;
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

# 清理可能残留的 logcat 孤儿
sweep_logcat() {
  if [ -f "$LOGCAT_PID_FILE" ]; then
    _lp=$(read_line "$LOGCAT_PID_FILE")
    pid_is_logcat "$_lp" && kill -9 "$_lp" 2>/dev/null
    rm -f "$LOGCAT_PID_FILE" 2>/dev/null
  fi
  if command -v pgrep >/dev/null 2>&1; then
    for _p in $(pgrep -f "battery_status:I" 2>/dev/null); do
      pid_is_logcat "$_p" && kill -9 "$_p" 2>/dev/null
    done
  fi
}

# 清理守护可能残留的子进程（按 cmdline/comm 核验，防 PID 复用误杀）
cleanup_daemon_children() {
  if [ -f "$TIMER_SLEEP_PID_FILE" ]; then
    _cp=$(read_line "$TIMER_SLEEP_PID_FILE")
    pid_is_sleep "$_cp" && kill -9 "$_cp" 2>/dev/null
    rm -f "$TIMER_SLEEP_PID_FILE" 2>/dev/null
  fi
  for _pf in "$TIMER_PID_FILE" "$FEEDER_PID_FILE"; do
    if [ -f "$_pf" ]; then
      _cp=$(read_line "$_pf")
      if pid_is_daemon "$_cp" && [ "$_cp" != "$$" ]; then
        kill_tree "$_cp"
      fi
      rm -f "$_pf" 2>/dev/null
    fi
  done
  sweep_logcat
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

  # 2. 优先向守护发送 FIFO EVT:STOP（毫秒级优雅退出并恢复充电，看护随 wait 自然退出）
  if [ -n "$_dp" ]; then
    send_event "EVT:STOP" 2>/dev/null
    _i=0
    while [ -d "$PROC_ROOT/$_dp" ] && [ "$_i" -lt 10 ]; do
      sleep 0.05; _i=$((_i + 1))
    done
  fi

  # 3. 若看护仍存活（如处于退避等待中），先停看护再停守护
  if [ -n "$_sp" ] && [ -d "$PROC_ROOT/$_sp" ] && pid_is_supervisor "$_sp"; then
    kill "$_sp" 2>/dev/null
    _i=0
    while [ -d "$PROC_ROOT/$_sp" ] && [ "$_i" -lt 10 ]; do
      sleep 0.1; _i=$((_i + 1))
    done
    [ -d "$PROC_ROOT/$_sp" ] && pid_is_supervisor "$_sp" && kill_tree "$_sp"
  fi
  rm -rf "$SUPERVISE_LOCK" 2>/dev/null

  # 4. 若守护仍存活，TERM → 超时强杀
  if [ -n "$_dp" ] && [ -d "$PROC_ROOT/$_dp" ] && pid_is_daemon "$_dp"; then
    kill "$_dp" 2>/dev/null
    _i=0
    while [ -d "$PROC_ROOT/$_dp" ] && [ "$_i" -lt 20 ]; do
      sleep 0.1; _i=$((_i + 1))
    done
    [ -d "$PROC_ROOT/$_dp" ] && pid_is_daemon "$_dp" && kill_tree "$_dp"
  fi

  # 5. 清理残留子进程、锁与覆盖状态
  cleanup_daemon_children
  rm -rf "$DAEMON_LOCK" 2>/dev/null
  rm -f "$DAEMON_PID_FILE" "$EVENT_FIFO" "$ENGINE_FILE" "$THERMAL_FILE" 2>/dev/null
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
      ( setsid sh "$MODULE_DIR/supervise.sh" </dev/null >/dev/null 2>&1 3>&- 4>&- 8>&- 9>&- & )
    else
      ( sh "$MODULE_DIR/supervise.sh" </dev/null >/dev/null 2>&1 3>&- 4>&- 8>&- 9>&- & )
    fi
    # 等待守护拉起并建立 FIFO（最多 2 秒）
    _i=0
    while [ "$_i" -lt 20 ]; do
      daemon_pid >/dev/null 2>&1 && [ -p "$EVENT_FIFO" ] && break
      sleep 0.1
      _i=$((_i + 1))
    done
  else
    send_event "EVT:RELOAD" 2>/dev/null
  fi
  return 0
}
