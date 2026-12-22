#!/system/bin/sh
# ============================================================
# webui.sh —— KsuWebUI 高速单行协议后端（热路径近零 fork）
#
# 用法（所有命令严格输出单行）：
#   sh webui.sh status
#   sh webui.sh set KEY=VAL [KEY2=VAL2 ...]          （原子批量保存）
#   sh webui.sh set_status KEY=VAL [KEY2=VAL2 ...]   （保存+回读状态单次往返）
#   sh webui.sh override auto|bypass|full            （临时覆盖）
#   sh webui.sh override_status auto|bypass|full     （临时覆盖+状态单次往返）
#   sh webui.sh wake | start | stop | log | clear_log
# ============================================================

MODDIR=${0%/*}
case "$MODDIR" in
  ""|/) MODDIR=/data/adb/modules/bypass_charger ;;
  *) [ -d "$MODDIR" ] || MODDIR=/data/adb/modules/bypass_charger ;;
esac
MODULE_DIR="$MODDIR"
. "$MODDIR/lib/common.sh"

ensure_dirs

# 零 fork 获取 UID（mksh 内建 USER_ID，bash 内建 UID）
_get_uid() {
  if [ -n "${USER_ID:-}" ]; then
    MYUID="$USER_ID"
  elif [ -n "${UID:-}" ]; then
    MYUID="$UID"
  else
    MYUID=$(id -u 2>/dev/null)
  fi
}

# 零 fork 读取 module.prop 的 version 字段
_read_version() {
  VER="?"
  [ -r "$MODULE_DIR/module.prop" ] || return 0
  while IFS= read -r _vl || [ -n "$_vl" ]; do
    case "$_vl" in
      version=*)
        VER="${_vl#version=}"
        VER="${VER%$_CR}"
        VER="${VER#v}"
        break
        ;;
    esac
  done < "$MODULE_DIR/module.prop"
}

_NOW_HHMM=""
webui_audit() {
  _ts=$(date '+%m-%d %H:%M:%S' 2>/dev/null)
  _t="${_ts#* }"
  _NOW_HHMM="${_t%:*}"
  _get_uid
  printf '%s %s uid=%s\n' "$_ts" "$*" "$MYUID" >> "$WEBUI_LOG_FILE" 2>/dev/null
}

# 构造单行状态 KV（零冗余 fork，供 status / set_status / override_status 复用）
# $1=可选前缀（如 "OK=...;"）
emit_status() {
  _prefix="${1:-}"
  _get_uid
  ensure_config
  detect_hw_fast
  load_config "$CONF_FILE" "$HW_MODE"

  if [ -f "$MODULE_DIR/disable" ]; then
    KDIS=1
    daemon_pid_fast && send_event "EVT:STOP" 2>/dev/null
  else
    KDIS=0
  fi

  _read_version
  read_battery

  NODE_VAL=-1
  [ -n "$HW_NODE" ] && [ -e "$HW_NODE" ] && read_fast "$HW_NODE" && NODE_VAL="$RVAL"
  SOC_VAL=100
  [ -n "$HW_SOC" ] && [ -e "$HW_SOC" ] && read_fast "$HW_SOC" && is_uint "$RVAL" && SOC_VAL="$RVAL"

  _pnode="$HW_SOC"
  case "$HW_CTRL_TYPE" in
    smart_chg|smart_chg_nav) _pnode="$HW_SC" ;;
  esac
  compute_bypass_fast "$HW_CTRL_TYPE" "$HW_NODE" "$_pnode" "$HW_MCA_CE"

  if daemon_pid_fast; then
    ALIVE=1
    PID="$DPID_VAL"
    # 零 fork 自愈兜底：若守护意外落入冻结器（do_freezer_trap），当场迁出并唤醒
    if [ "$PROC_ROOT" = "/proc" ] && read_fast "/proc/$PID/wchan"; then
      case "$RVAL" in
        *freezer*|*refrigerator*)
          escape_cgroup "$PID"
          supervisor_pid_fast && escape_cgroup "$SPID_VAL"
          read_fast "$FEEDER_PID_FILE" && escape_cgroup "$RVAL"
          read_fast "$LOGCAT_PID_FILE" && escape_cgroup "$RVAL"
          send_event "EVT:WAKE" 2>/dev/null
          ;;
      esac
    fi
  else
    ALIVE=0
    PID="none"
  fi

  if [ "$ALIVE" = "1" ] && read_fast "$ENGINE_FILE"; then
    ENGINE="$RVAL"
  else
    ENGINE="stopped"
  fi

  THERM_ACTIVE=0
  if [ "$ALIVE" = "1" ] && read_fast "$THERMAL_FILE" && [ "$RVAL" = "1" ]; then
    THERM_ACTIVE=1
  fi

  read_override_fast
  OV_MODE="auto"
  OV_CAP=0
  case "$OV_VAL" in
    full)     OV_MODE="full" ;;
    bypass:*) OV_MODE="bypass"; OV_CAP="${OV_VAL#bypass:}" ;;
  esac

  SCHED_ACTIVE=0
  if [ "$SCHEDULE_ENABLED" = "1" ] && in_schedule "$SCHEDULE_START" "$SCHEDULE_END" "$_NOW_HHMM"; then
    SCHED_ACTIVE=1
  fi

  EFF_ENABLED="$ENABLED"
  if [ "$SCHEDULE_ENABLED" = "1" ] && [ "$SCHED_ACTIVE" = "0" ]; then
    EFF_ENABLED=0
  fi

  printf '%sSUPPORTED=%s;NODE=%s;NODE_VAL=%s;SOC_LIMIT=%s;CAP=%s;CHARGE_STATUS=%s;CURRENT=%s;VOLTAGE=%s;TEMP=%s;POWERED=%s;PLUG_TYPE=%s;ENABLED=%s;EFF_ENABLED=%s;ENABLE_THRESHOLD=%s;DISABLE_THRESHOLD=%s;SCHEDULE_ENABLED=%s;SCHEDULE_START=%s;SCHEDULE_END=%s;SCHEDULE_ACTIVE=%s;TEMP_PROTECT=%s;TEMP_HIGH=%s;TEMP_LOW=%s;THERMAL_PAUSED=%s;OVERRIDE=%s;OVERRIDE_CAP=%s;KSU_DISABLED=%s;DAEMON_PID=%s;DAEMON_ALIVE=%s;ENGINE_MODE=%s;MODE=%s;CTRL_TYPE=%s;BYPASS=%s;VERSION=%s;UID=%s\n' \
    "$_prefix" "$HW_SUP" "${HW_ACTIVE:-${HW_NODE:-none}}" "$NODE_VAL" "$SOC_VAL" "${BAT_CAP:-0}" "$BAT_STATUS" \
    "$BAT_CUR_UA" "$BAT_VOLT_UV" "${BAT_TEMP_DC:-0}" "$BAT_POWERED" "$BAT_PLUG_TYPE" \
    "$ENABLED" "$EFF_ENABLED" "$EFF_ENABLE_THRESHOLD" "$EFF_DISABLE_THRESHOLD" \
    "$SCHEDULE_ENABLED" "$SCHEDULE_START" "$SCHEDULE_END" "$SCHED_ACTIVE" \
    "$TEMP_PROTECT" "$TEMP_HIGH" "$TEMP_LOW" "$THERM_ACTIVE" \
    "$OV_MODE" "$OV_CAP" "$KDIS" "$PID" "$ALIVE" "$ENGINE" "$HW_MODE" "$HW_CTRL_TYPE" "$BYPASS_VAL" "$VER" "$MYUID"
}

# $1=with_status(0|1) 其余为键值参数
cmd_set() {
  _with_st="$1"; shift
  ensure_config
  detect_hw_fast
  load_config "$CONF_FILE" "$HW_MODE"

  _old_enabled="$ENABLED"
  _touched_en=0
  _touched_di=0
  _touched_sched=0
  _touched_temp=0
  _summary=""

  if [ $# -eq 2 ]; then
    case "$1" in
      *=*) ;;
      *) set -- "$1=$2" ;;
    esac
  fi
  [ $# -ge 1 ] || { echo "ERR=no_args"; return 1; }

  for _pair in "$@"; do
    case "$_pair" in
      *=*) ;;
      *) echo "ERR=bad_pair"; return 1 ;;
    esac
    _k="${_pair%%=*}"
    _v="${_pair#*=}"

    case "$_k" in
      ENABLED|SCHEDULE_ENABLED|TEMP_PROTECT)
        case "$_v" in
          0|1) ;;
          *) echo "ERR=bad_value"; return 1 ;;
        esac
        ;;
      ENABLE_THRESHOLD)
        is_uint "$_v" || { echo "ERR=bad_value"; return 1; }
        [ "$_v" -ge 1 ] && [ "$_v" -le 100 ] || { echo "ERR=out_of_range"; return 1; }
        if [ "$HW_SUP" = "1" ] && [ "$HW_MODE" = "compat" ] && [ "$_v" -lt 80 ]; then
          echo "ERR=compat_floor_80"; return 1
        fi
        _touched_en=1
        ;;
      DISABLE_THRESHOLD)
        is_uint "$_v" || { echo "ERR=bad_value"; return 1; }
        [ "$_v" -ge 1 ] && [ "$_v" -le 95 ] || { echo "ERR=out_of_range"; return 1; }
        _touched_di=1
        ;;
      SCHEDULE_START|SCHEDULE_END)
        valid_hhmm "$_v" || { echo "ERR=bad_time"; return 1; }
        _touched_sched=1
        ;;
      TEMP_HIGH)
        is_uint "$_v" || { echo "ERR=bad_value"; return 1; }
        [ "$_v" -ge 35 ] && [ "$_v" -le 55 ] || { echo "ERR=temp_range"; return 1; }
        _touched_temp=1
        ;;
      TEMP_LOW)
        is_uint "$_v" || { echo "ERR=bad_value"; return 1; }
        [ "$_v" -ge 30 ] && [ "$_v" -le 53 ] || { echo "ERR=temp_range"; return 1; }
        _touched_temp=1
        ;;
      *)
        echo "ERR=unknown_key"; return 1
        ;;
    esac

    case "$_k" in
      ENABLED)           ENABLED="$_v" ;;
      ENABLE_THRESHOLD)  ENABLE_THRESHOLD="$_v" ;;
      DISABLE_THRESHOLD) DISABLE_THRESHOLD="$_v" ;;
      SCHEDULE_ENABLED)  SCHEDULE_ENABLED="$_v" ;;
      SCHEDULE_START)    SCHEDULE_START="$_v" ;;
      SCHEDULE_END)      SCHEDULE_END="$_v" ;;
      TEMP_PROTECT)      TEMP_PROTECT="$_v" ;;
      TEMP_HIGH)         TEMP_HIGH="$_v" ;;
      TEMP_LOW)          TEMP_LOW="$_v" ;;
    esac
    _summary="${_summary:+$_summary,}$_k=$_v"
  done

  if [ "$_touched_en" = "1" ] || [ "$_touched_di" = "1" ]; then
    [ "$DISABLE_THRESHOLD" -ge "$ENABLE_THRESHOLD" ] && { echo "ERR=threshold_order"; return 1; }
    [ $((ENABLE_THRESHOLD - DISABLE_THRESHOLD)) -lt 5 ] && { echo "ERR=threshold_gap"; return 1; }
  fi
  if [ "$_touched_sched" = "1" ] || [ "$SCHEDULE_ENABLED" = "1" ]; then
    [ "$SCHEDULE_START" = "$SCHEDULE_END" ] && { echo "ERR=schedule_same"; return 1; }
  fi
  if [ "$_touched_temp" = "1" ]; then
    [ "$TEMP_LOW" -ge "$TEMP_HIGH" ] && { echo "ERR=temp_order"; return 1; }
    [ $((TEMP_HIGH - TEMP_LOW)) -lt 2 ] && { echo "ERR=temp_gap"; return 1; }
  fi

  if ! save_config "$CONF_FILE"; then
    webui_audit "set $_summary result=ERR=write_failed"
    echo "ERR=write_failed"
    return 1
  fi

  # 全量零 fork 回读校验
  _w_en="$ENABLED"; _w_et="$ENABLE_THRESHOLD"; _w_dt="$DISABLE_THRESHOLD"
  _w_se="$SCHEDULE_ENABLED"; _w_ss="$SCHEDULE_START"; _w_sEnd="$SCHEDULE_END"
  _w_tp="$TEMP_PROTECT"; _w_th="$TEMP_HIGH"; _w_tl="$TEMP_LOW"
  load_config "$CONF_FILE" "$HW_MODE"
  if [ "$ENABLED" != "$_w_en" ] || [ "$RAW_ENABLE_THRESHOLD" != "$_w_et" ] || [ "$DISABLE_THRESHOLD" != "$_w_dt" ] || \
     [ "$SCHEDULE_ENABLED" != "$_w_se" ] || [ "$SCHEDULE_START" != "$_w_ss" ] || [ "$SCHEDULE_END" != "$_w_sEnd" ] || \
     [ "$TEMP_PROTECT" != "$_w_tp" ] || [ "$TEMP_HIGH" != "$_w_th" ] || [ "$TEMP_LOW" != "$_w_tl" ]; then
    webui_audit "set $_summary result=ERR=verify_failed"
    echo "ERR=verify_failed"
    return 1
  fi

  webui_audit "set $_summary result=OK"

  if [ "$ENABLED" = "0" ] && [ "$_old_enabled" != "0" ]; then
    stop_all_services
    log_i "WebUI：已关闭旁路供电，恢复充电并退出全部后台进程"
  elif [ "$ENABLED" = "1" ] && [ "$_old_enabled" != "1" ]; then
    start_all_services
    log_i "WebUI：已开启旁路供电，拉起事件驱动守护"
  elif [ "$ENABLED" = "1" ]; then
    send_event "EVT:RELOAD" 2>/dev/null
  fi

  if [ "$_with_st" = "1" ]; then
    emit_status "OK=$_summary;"
  else
    echo "OK=$_summary"
  fi
}

# $1=with_status(0|1) $2=auto|bypass|full
cmd_override() {
  _with_st="$1"; _act="$2"
  ensure_config
  detect_hw_fast
  load_config "$CONF_FILE" "$HW_MODE"

  case "$_act" in
    auto)
      clear_override
      send_event "EVT:RELOAD" 2>/dev/null
      webui_audit "override=auto"
      log_i "WebUI：已恢复自动旁路规则"
      _res="OK=override=auto"
      ;;
    full)
      [ "$ENABLED" = "1" ] || { echo "ERR=disabled"; return 1; }
      read_battery
      [ "$BAT_POWERED" = "1" ] || { echo "ERR=not_plugged"; return 1; }
      set_override "full"
      send_event "EVT:RELOAD" 2>/dev/null
      webui_audit "override=full cap=$BAT_CAP"
      _res="OK=override=full"
      ;;
    bypass)
      [ "$ENABLED" = "1" ] || { echo "ERR=disabled"; return 1; }
      read_battery
      [ "$BAT_POWERED" = "1" ] || { echo "ERR=not_plugged"; return 1; }
      is_uint "$BAT_CAP" || { echo "ERR=no_cap"; return 1; }
      [ "$BAT_CAP" -le 15 ] && { echo "ERR=low_battery"; return 1; }
      if [ "$HW_MODE" = "compat" ] && [ "$BAT_CAP" -lt 80 ]; then
        echo "ERR=compat_floor_80"; return 1
      fi
      set_override "bypass:$BAT_CAP"
      send_event "EVT:RELOAD" 2>/dev/null
      webui_audit "override=bypass:$BAT_CAP"
      _res="OK=override=bypass:$BAT_CAP"
      ;;
    *)
      echo "ERR=bad_override"; return 1
      ;;
  esac

  if [ "$_with_st" = "1" ]; then
    emit_status "${_res};"
  else
    echo "$_res"
  fi
}

case "$1" in
  status)
    emit_status
    ;;
  set)
    shift
    cmd_set 0 "$@"
    ;;
  set_status)
    shift
    cmd_set 1 "$@"
    ;;
  override)
    cmd_override 0 "$2"
    ;;
  override_status)
    cmd_override 1 "$2"
    ;;
  wake)
    if send_event "EVT:WAKE"; then
      echo "OK=woken"
    else
      echo "ERR=no_daemon"
    fi
    ;;
  start)
    ensure_config
    load_config "$CONF_FILE"
    if [ "$ENABLED" != "1" ]; then
      echo "ERR=disabled"
    elif supervisor_pid_fast && daemon_pid_fast; then
      send_event "EVT:RELOAD" 2>/dev/null
      echo "OK=already_running"
    else
      start_all_services
      echo "OK=started"
    fi
    ;;
  stop)
    stop_all_services
    log_i "WebUI：已手动停止后台服务并恢复充电"
    echo "OK=stopped"
    ;;
  log)
    if [ -f "$LOG_FILE" ] && [ -s "$LOG_FILE" ]; then
      printf 'LOG='
      tail -n 50 "$LOG_FILE" | awk '{gsub(/\r/, ""); printf "%s\\n", $0}'
      printf '\n'
    else
      echo 'LOG=(暂无日志)'
    fi
    ;;
  clear_log)
    ensure_dirs
    (
      if command -v flock >/dev/null 2>&1; then
        flock -n 8 || exit 0
      fi
      : > "$LOG_FILE" 2>/dev/null
    ) 8>"$LOG_LOCK" 2>/dev/null
    log_i "WebUI：已清空运行日志"
    echo "OK=cleared"
    ;;
  *)
    echo "ERR=unknown_command"
    ;;
esac
