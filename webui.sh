#!/system/bin/sh
# ============================================================
# webui.sh —— KsuWebUI 高速单行协议后端（热路径近零 fork）
#
# 用法（所有命令严格输出单行）：
#   sh webui.sh status
#   sh webui.sh set KEY=VAL [KEY2=VAL2 ...]          （原子批量保存）
#   sh webui.sh set_status KEY=VAL [KEY2=VAL2 ...]   （保存+回读状态单次往返）
#   sh webui.sh override auto|bypass|full            （临时覆盖，立即旁路支持联动开关）
#   sh webui.sh override_status auto|bypass|full     （临时覆盖+状态单次往返）
#   sh webui.sh tile_install | tile_uninstall | tile_add <id> | tile_sync
#   sh webui.sh apps_get | apps_set [pkgs] | apps_set_status [pkgs] | list_apps [user|all] [refresh] | app_icons <pkgs>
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
  load_config "$CONF_FILE" "precise"
  apply_hw_mode_pref "$MODE_PREF"
  clamp_config_for_mode "$HW_MODE"

  if [ -f "$MODULE_DIR/disable" ]; then
    KDIS=1
    daemon_pid_fast && send_event "EVT:STOP" 2>/dev/null
    stop_tile_bridge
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
          read_fast "$APP_FEEDER_PID_FILE" && escape_cgroup "$RVAL"
          read_fast "$APP_LOGCAT_PID_FILE" && escape_cgroup "$RVAL"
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

  load_apps_fast
  APP_ACTIVE_PKG=""
  APP_ACTIVE_LABEL=""
  if [ "$ALIVE" = "1" ] && [ "$APP_BYPASS" = "1" ] && read_fast "$APP_STATE_FILE"; then
    if valid_pkg_name "$RVAL"; then
      APP_ACTIVE_PKG="$RVAL"
      if [ -r "$APPS_META_CACHE" ]; then
        APP_ACTIVE_LABEL=$(awk -F'|' -v p="$APP_ACTIVE_PKG" 'NF>=3 && $2==p { gsub(/[\r\n;]/, " ", $3); print $3; exit }' "$APPS_META_CACHE" 2>/dev/null)
      fi
    fi
  fi

  read_override_fast
  OV_MODE="auto"
  OV_CAP=0
  case "$OV_VAL" in
    full)     OV_MODE="full" ;;
    bypass:*) OV_MODE="bypass"; OV_CAP="${OV_VAL#bypass:}" ;;
  esac

  TILE_INST=0
  tile_app_installed_fast && TILE_INST=1
  TILE_BALIVE=0
  [ "$TILE_INST" = "1" ] && tile_bridge_pid_fast && TILE_BALIVE=1

  SCHED_ACTIVE=0
  if [ "$SCHEDULE_ENABLED" = "1" ] && in_schedule "$SCHEDULE_START" "$SCHEDULE_END" "$_NOW_HHMM"; then
    SCHED_ACTIVE=1
  fi

  EFF_ENABLED="$ENABLED"
  if [ "$SCHEDULE_ENABLED" = "1" ] && [ "$SCHED_ACTIVE" = "0" ]; then
    EFF_ENABLED=0
  fi

  BAT_VOLT_MULT=1
  if [ "${HW_CELLS:-1}" -ge 2 ] && is_uint "$BAT_VOLT_UV" && [ "$BAT_VOLT_UV" -gt 0 ] && [ "$BAT_VOLT_UV" -lt 5500000 ]; then
    BAT_VOLT_MULT="$HW_CELLS"
  fi

  printf '%sSUPPORTED=%s;NODE=%s;NODE_VAL=%s;SOC_LIMIT=%s;CAP=%s;CHARGE_STATUS=%s;CURRENT=%s;CUR_SIGN=%s;VOLTAGE=%s;CELLS=%s;TEMP=%s;POWERED=%s;PLUG_TYPE=%s;CHARGE_PROTO=%s;ENABLED=%s;EFF_ENABLED=%s;MODE_PREF=%s;DUAL_MODE=%s;CAP_PRECISE=%s;CAP_COMPAT=%s;ENABLE_THRESHOLD=%s;DISABLE_THRESHOLD=%s;LOW_BATT_SAFETY=%s;SCHEDULE_ENABLED=%s;SCHEDULE_START=%s;SCHEDULE_END=%s;SCHEDULE_ACTIVE=%s;TEMP_PROTECT=%s;TEMP_HIGH=%s;TEMP_LOW=%s;THERMAL_PAUSED=%s;APP_BYPASS=%s;APP_BYPASS_BG=%s;APP_EXIT_DELAY=%s;APP_COUNT=%s;APP_BYPASS_PKG=%s;APP_BYPASS_LABEL=%s;OVERRIDE=%s;OVERRIDE_CAP=%s;OVERRIDE_AUTO_EN=%s;TILE_INSTALLED=%s;TILE_BRIDGE_ALIVE=%s;KSU_DISABLED=%s;DAEMON_PID=%s;DAEMON_ALIVE=%s;ENGINE_MODE=%s;MODE=%s;CTRL_TYPE=%s;BYPASS=%s;VERSION=%s;UID=%s\n' \
    "$_prefix" "$HW_SUP" "${HW_ACTIVE:-${HW_NODE:-none}}" "$NODE_VAL" "$SOC_VAL" "${BAT_CAP:-0}" "$BAT_STATUS" \
    "$BAT_CUR_UA" "$BAT_CUR_SIGN" "$BAT_VOLT_UV" "$BAT_VOLT_MULT" "${BAT_TEMP_DC:-0}" "$BAT_POWERED" "$BAT_PLUG_TYPE" "$BAT_PROTO" \
    "$ENABLED" "$EFF_ENABLED" "$MODE_PREF" "$HW_DUAL_MODE" "$HW_CAP_PRECISE" "$HW_CAP_COMPAT" \
    "$EFF_ENABLE_THRESHOLD" "$EFF_DISABLE_THRESHOLD" "$LOW_BATT_SAFETY" \
    "$SCHEDULE_ENABLED" "$SCHEDULE_START" "$SCHEDULE_END" "$SCHED_ACTIVE" \
    "$TEMP_PROTECT" "$TEMP_HIGH" "$TEMP_LOW" "$THERM_ACTIVE" \
    "$APP_BYPASS" "$APP_BYPASS_BG" "$APP_EXIT_DELAY" "$APP_COUNT" "$APP_ACTIVE_PKG" "$APP_ACTIVE_LABEL" \
    "$OV_MODE" "$OV_CAP" "$OV_AUTO_EN" "$TILE_INST" "$TILE_BALIVE" "$KDIS" "$PID" "$ALIVE" "$ENGINE" "$HW_MODE" "$HW_CTRL_TYPE" "$BYPASS_VAL" "$VER" "$MYUID"
}

# $1=with_status(0|1) 其余为键值参数
cmd_set() {
  _with_st="$1"; shift
  ensure_config
  detect_hw_fast
  load_config "$CONF_FILE" "precise"
  apply_hw_mode_pref "$MODE_PREF"
  clamp_config_for_mode "$HW_MODE"

  _old_enabled="$ENABLED"
  _old_mode="$HW_MODE"
  _old_mpref="$MODE_PREF"
  _touched_en=0
  _touched_di=0
  _touched_sched=0
  _touched_temp=0
  _touched_other=0
  _summary=""

  if [ $# -eq 2 ]; then
    case "$1" in
      *=*) ;;
      *) set -- "$1=$2" ;;
    esac
  fi
  [ $# -ge 1 ] || { echo "ERR=no_args"; return 1; }

  # 预扫 MODE_PREF，确保同批修改 MODE_PREF + ENABLE_THRESHOLD 时按目标模式校验下限
  for _pair in "$@"; do
    case "$_pair" in
      MODE_PREF=*)
        _mv="${_pair#MODE_PREF=}"
        case "$_mv" in
          auto|precise|compat)
            if [ "$HW_SUP" = "1" ]; then
              [ "$_mv" = "compat" ] && [ "$HW_CAP_COMPAT" != "1" ] && { echo "ERR=no_compat_mode"; return 1; }
              [ "$_mv" = "precise" ] && [ "$HW_CAP_PRECISE" != "1" ] && { echo "ERR=no_precise_mode"; return 1; }
            fi
            MODE_PREF="$_mv"
            apply_hw_mode_pref "$MODE_PREF"
            ;;
          *) echo "ERR=bad_value"; return 1 ;;
        esac
        ;;
    esac
  done

  for _pair in "$@"; do
    case "$_pair" in
      *=*) ;;
      *) echo "ERR=bad_pair"; return 1 ;;
    esac
    _k="${_pair%%=*}"
    _v="${_pair#*=}"

    case "$_k" in
      ENABLED)
        case "$_v" in
          0|1) ;;
          *) echo "ERR=bad_value"; return 1 ;;
        esac
        ;;
      SCHEDULE_ENABLED|TEMP_PROTECT|APP_BYPASS|APP_BYPASS_BG)
        case "$_v" in
          0|1) _touched_other=1 ;;
          *) echo "ERR=bad_value"; return 1 ;;
        esac
        ;;
      MODE_PREF)
        case "$_v" in
          auto|precise|compat) ;;
          *) echo "ERR=bad_value"; return 1 ;;
        esac
        ;;
      LOW_BATT_SAFETY)
        is_uint "$_v" || { echo "ERR=bad_value"; return 1; }
        [ "$_v" -ge 10 ] && [ "$_v" -le 75 ] || { echo "ERR=safety_range"; return 1; }
        ;;
      APP_EXIT_DELAY)
        is_uint "$_v" || { echo "ERR=bad_value"; return 1; }
        [ "$_v" -le 60 ] || { echo "ERR=delay_range"; return 1; }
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
      MODE_PREF)         MODE_PREF="$_v" ;;
      ENABLE_THRESHOLD)  ENABLE_THRESHOLD="$_v" ;;
      DISABLE_THRESHOLD) DISABLE_THRESHOLD="$_v" ;;
      LOW_BATT_SAFETY)   LOW_BATT_SAFETY="$_v" ;;
      SCHEDULE_ENABLED)  SCHEDULE_ENABLED="$_v" ;;
      SCHEDULE_START)    SCHEDULE_START="$_v" ;;
      SCHEDULE_END)      SCHEDULE_END="$_v" ;;
      TEMP_PROTECT)      TEMP_PROTECT="$_v" ;;
      TEMP_HIGH)         TEMP_HIGH="$_v" ;;
      TEMP_LOW)          TEMP_LOW="$_v" ;;
      APP_BYPASS)        APP_BYPASS="$_v" ;;
      APP_BYPASS_BG)     APP_BYPASS_BG="$_v" ;;
      APP_EXIT_DELAY)    APP_EXIT_DELAY="$_v" ;;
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
  _w_en="$ENABLED"; _w_mp="$MODE_PREF"; _w_et="$ENABLE_THRESHOLD"; _w_dt="$DISABLE_THRESHOLD"; _w_lb="$LOW_BATT_SAFETY"
  _w_se="$SCHEDULE_ENABLED"; _w_ss="$SCHEDULE_START"; _w_sEnd="$SCHEDULE_END"
  _w_tp="$TEMP_PROTECT"; _w_th="$TEMP_HIGH"; _w_tl="$TEMP_LOW"
  _w_ab="$APP_BYPASS"; _w_abg="$APP_BYPASS_BG"; _w_ad="$APP_EXIT_DELAY"
  load_config "$CONF_FILE" "$HW_MODE"
  if [ "$ENABLED" != "$_w_en" ] || [ "$MODE_PREF" != "$_w_mp" ] || [ "$RAW_ENABLE_THRESHOLD" != "$_w_et" ] || \
     [ "$DISABLE_THRESHOLD" != "$_w_dt" ] || [ "$LOW_BATT_SAFETY" != "$_w_lb" ] || \
     [ "$SCHEDULE_ENABLED" != "$_w_se" ] || [ "$SCHEDULE_START" != "$_w_ss" ] || [ "$SCHEDULE_END" != "$_w_sEnd" ] || \
     [ "$TEMP_PROTECT" != "$_w_tp" ] || [ "$TEMP_HIGH" != "$_w_th" ] || [ "$TEMP_LOW" != "$_w_tl" ] || \
     [ "$APP_BYPASS" != "$_w_ab" ] || [ "$APP_BYPASS_BG" != "$_w_abg" ] || [ "$APP_EXIT_DELAY" != "$_w_ad" ]; then
    webui_audit "set $_summary result=ERR=verify_failed"
    echo "ERR=verify_failed"
    return 1
  fi

  webui_audit "set $_summary result=OK"

  # 若模式切换导致有效模式改变，立即显式传参复位旧模式节点（避免无参 restore_nodes 覆写 HW_MODE）
  if [ "$HW_MODE" != "$_old_mode" ] || [ "$MODE_PREF" != "$_old_mpref" ]; then
    restore_nodes "$HW_NODE" "$HW_SOC" "$HW_SC"
    log_i "WebUI：已切换工作模式（MODE_PREF=$MODE_PREF -> 生效 $HW_MODE / $HW_CTRL_TYPE）"
  fi

  # 用户主动修改其他规则开关或主动开启总开关时，解除立即旁路的 :autoen 联动归属
  if [ "$_touched_other" = "1" ] || { [ "$ENABLED" = "1" ] && [ "$_old_enabled" != "1" ]; }; then
    demote_override_autoen
  fi

  if [ "$ENABLED" = "0" ] && [ "$_old_enabled" != "0" ]; then
    stop_all_services
    log_i "WebUI：已关闭旁路供电，恢复充电并退出全部后台进程"
  elif [ "$ENABLED" = "1" ] && [ "$_old_enabled" != "1" ]; then
    start_all_services
    log_i "WebUI：已开启旁路供电，拉起事件驱动守护"
  elif [ "$ENABLED" = "1" ]; then
    send_event "EVT:RELOAD" 2>/dev/null
  fi

  sync_tile_state_fast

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
  load_config "$CONF_FILE" "precise"
  apply_hw_mode_pref "$MODE_PREF"
  clamp_config_for_mode "$HW_MODE"

  case "$_act" in
    auto)
      read_override_fast
      _was_ae="$OV_AUTO_EN"
      clear_override
      if [ "$_was_ae" = "1" ]; then
        ENABLED=0
        save_config "$CONF_FILE"
        stop_all_services
        webui_audit "override=auto linked_disable=1"
        log_i "已取消立即旁路，联动还原关闭旁路总开关"
        _res="OK=override=auto,linked_disable=1"
      else
        send_event "EVT:RELOAD" 2>/dev/null
        webui_audit "override=auto"
        log_i "已恢复自动旁路规则"
        _res="OK=override=auto"
      fi
      ;;
    full)
      [ "$ENABLED" = "1" ] || { echo "ERR=disabled"; return 1; }
      read_battery
      [ "$BAT_POWERED" = "1" ] || { echo "ERR=not_plugged"; return 1; }
      # 切换到临时充满自动覆盖掉任何 :autoen 标记，总开关归为用户显式开启态
      set_override "full"
      send_event "EVT:RELOAD" 2>/dev/null
      webui_audit "override=full cap=$BAT_CAP"
      _res="OK=override=full"
      ;;
    bypass)
      read_battery
      [ "$BAT_POWERED" = "1" ] || { echo "ERR=not_plugged"; return 1; }
      is_uint "$BAT_CAP" || { echo "ERR=no_cap"; return 1; }
      [ "$BAT_CAP" -le "$LOW_BATT_SAFETY" ] && { echo "ERR=low_battery"; return 1; }
      if [ "$HW_MODE" = "compat" ] && [ "$BAT_CAP" -lt 80 ]; then
        echo "ERR=compat_floor_80"; return 1
      fi
      if [ "$ENABLED" != "1" ]; then
        # 唯一支持与总开关双向联动的功能：先开启总开关并打上 :autoen 标记
        ENABLED=1
        save_config "$CONF_FILE" || { echo "ERR=write_failed"; return 1; }
        set_override "bypass:$BAT_CAP:autoen"
        start_all_services
        webui_audit "override=bypass:$BAT_CAP linked_enable=1"
        log_i "立即旁路：总开关原为关闭，已联动开启并锁定 ${BAT_CAP}% 旁路（关闭或拔电将同步关闭总开关）"
        _res="OK=override=bypass:$BAT_CAP,linked_enable=1"
      else
        read_override_fast
        if [ "$OV_AUTO_EN" = "1" ]; then
          set_override "bypass:$BAT_CAP:autoen"
        else
          set_override "bypass:$BAT_CAP"
        fi
        send_event "EVT:RELOAD" 2>/dev/null
        webui_audit "override=bypass:$BAT_CAP"
        _res="OK=override=bypass:$BAT_CAP"
      fi
      ;;
    *)
      echo "ERR=bad_override"; return 1
      ;;
  esac

  sync_tile_state_fast

  if [ "$_with_st" = "1" ]; then
    emit_status "${_res};"
  else
    echo "$_res"
  fi
}

cmd_apps_get() {
  load_apps_fast
  _out=""
  if [ -r "$APPS_FILE" ]; then
    while IFS= read -r _al || [ -n "$_al" ]; do
      _al="${_al%$_CR}"
      valid_pkg_name "$_al" || continue
      _out="${_out:+$_out,}$_al"
    done < "$APPS_FILE"
  fi
  printf 'APPS=%s\n' "$_out"
}

# $1=with_status(0|1) $2...=逗号或空格分隔的包名列表（可为空，表示清空名单）
cmd_apps_set() {
  _with_st="$1"; shift
  _raw="$*"
  save_apps "$_raw"
  _rc=$?
  if [ "$_rc" = "2" ]; then
    echo "ERR=bad_pkg"
    return 1
  elif [ "$_rc" != "0" ]; then
    webui_audit "apps_set result=ERR=write_failed"
    echo "ERR=write_failed"
    return 1
  fi
  webui_audit "apps_set count=$SAVED_APP_COUNT result=OK"
  ensure_config
  load_config "$CONF_FILE"
  [ "$ENABLED" = "1" ] && send_event "EVT:RELOAD" 2>/dev/null
  if [ "$_with_st" = "1" ]; then
    emit_status "OK=apps_count=$SAVED_APP_COUNT;"
  else
    echo "OK=apps_count=$SAVED_APP_COUNT"
  fi
}

cmd_list_apps() {
  _scope="${1:-user}"
  _force="${2:-}"
  _dex="$MODULE_DIR/lib/applabels.dex"
  load_apps_fast

  # 优先用原生 PackageManager（lib/applabels.dex + app_process）获取真实本地化中文名，并按 packages.list 指纹缓存
  _fp=""
  if [ -r /data/system/packages.list ]; then
    _fp=$(stat -c '%Y:%s' /data/system/packages.list 2>/dev/null)
  fi
  _cache_ok=0
  if [ "$_force" != "refresh" ] && [ -r "$APPS_META_CACHE" ] && [ -s "$APPS_META_CACHE" ]; then
    read_fast "$APPS_META_CACHE"
    if [ -n "$_fp" ] && [ "$RVAL" = "#FP=$_fp" ]; then
      _cache_ok=1
    elif [ -z "$_fp" ] && [ "$RVAL" = "#FP=mock" ]; then
      _cache_ok=1
    fi
  fi

  if [ "$_cache_ok" = "0" ]; then
    _ap=""
    if [ -n "${BYPASS_APP_LABELS_CMD:-}" ]; then
      _ap="$BYPASS_APP_LABELS_CMD"
    elif [ -r "$_dex" ]; then
      if [ -x /system/bin/app_process64 ]; then
        _ap="/system/bin/app_process64"
      elif [ -x /system/bin/app_process ]; then
        _ap="/system/bin/app_process"
      fi
    fi
    if [ -n "$_ap" ]; then
      ensure_dirs
      _tmp="$APPS_META_CACHE.tmp.$$"
      printf '#FP=%s\n' "${_fp:-mock}" > "$_tmp" 2>/dev/null
      if [ -n "${BYPASS_APP_LABELS_CMD:-}" ]; then
        sh -c "$BYPASS_APP_LABELS_CMD" 2>/dev/null >> "$_tmp"
      else
        chmod 444 "$_dex" 2>/dev/null
        CLASSPATH="$_dex" "$_ap" /system/bin AppLabels 2>/dev/null >> "$_tmp"
      fi
      _lc=$(wc -l < "$_tmp" 2>/dev/null)
      _lc="${_lc##* }"
      if is_uint "$_lc" && [ "$_lc" -gt 1 ]; then
        mv -f "$_tmp" "$APPS_META_CACHE" 2>/dev/null
        chmod 644 "$APPS_META_CACHE" 2>/dev/null
        _cache_ok=1
      else
        rm -f "$_tmp" 2>/dev/null
      fi
    fi
  fi

  if [ "$_cache_ok" = "1" ] && [ -r "$APPS_META_CACHE" ]; then
    _want_all=0
    [ "$_scope" = "all" ] && _want_all=1
    printf 'META='
    awk -F'|' -v all="$_want_all" -v saved="$APP_SET" '
      NR==1 && /^#FP=/ { next }
      NF>=3 {
        if (!all && $1 != "0" && index(saved, "|" $2 "|") == 0) next
        gsub(/[\r\n\t;]/, "", $2)
        gsub(/[\r\n\t;]/, " ", $3)
        if ($2 == "") next
        if (n++) printf "\t"
        printf "%s|%s", $2, $3
      }
    ' "$APPS_META_CACHE"
    printf '\n'
    return 0
  fi

  _flag="-3"
  [ "$_scope" = "all" ] && _flag=""
  if command -v pm >/dev/null 2>&1; then
    printf 'PKGS='
    pm list packages $_flag 2>/dev/null | awk -F: 'NF>=2{gsub(/\r/,"",$2); if(n++) printf ","; printf "%s",$2}'
    printf '\n'
  else
    echo 'PKGS='
  fi
}

# 批量按需提取并缓存应用 64x64 WebP 图标（单行协议：ICONS=pkg|b64\tpkg2|b64...，每次上限 32 个）
cmd_app_icons() {
  _raw="$*"
  _dex="$MODULE_DIR/lib/applabels.dex"
  _pkgs=""
  _miss=""
  _cnt=0
  _old_ifs="$IFS"
  IFS=', 	
'
  for _p in $_raw; do
    IFS="$_old_ifs"
    _p="${_p%$_CR}"
    valid_pkg_name "$_p" || continue
    case " $_pkgs " in *" $_p "*) continue ;; esac
    _cnt=$((_cnt + 1))
    [ "$_cnt" -gt 32 ] && break
    _pkgs="${_pkgs:+$_pkgs }$_p"
    if [ ! -r "$ICON_CACHE_DIR/$_p.b64" ]; then
      _miss="${_miss:+$_miss }$_p"
    fi
  done
  IFS="$_old_ifs"

  if [ -n "$_miss" ]; then
    _ap=""
    if [ -n "${BYPASS_APP_ICONS_CMD:-}" ]; then
      _ap="$BYPASS_APP_ICONS_CMD"
    elif [ -r "$_dex" ]; then
      if [ -x /system/bin/app_process64 ]; then
        _ap="/system/bin/app_process64"
      elif [ -x /system/bin/app_process ]; then
        _ap="/system/bin/app_process"
      fi
    fi
    if [ -n "$_ap" ]; then
      ensure_dirs
      mkdir -p "$ICON_CACHE_DIR" 2>/dev/null
      _tmp="$RUN_DIR/icons.tmp.$$"
      if [ -n "${BYPASS_APP_ICONS_CMD:-}" ]; then
        sh -c "$BYPASS_APP_ICONS_CMD" -- $_miss 2>/dev/null > "$_tmp"
      else
        chmod 444 "$_dex" 2>/dev/null
        CLASSPATH="$_dex" "$_ap" /system/bin AppLabels icons $_miss 2>/dev/null > "$_tmp"
      fi
      _got_any=0
      if [ -r "$_tmp" ]; then
        _got_any=$(awk -F'|' -v dir="$ICON_CACHE_DIR" '
          NF >= 2 {
            p = $1; b = $2
            gsub(/\r/, "", b)
            if (p ~ /^[A-Za-z][A-Za-z0-9_]*(\.[A-Za-z0-9_]+)+$/ && length(b) > 0) {
              f = dir "/" p ".b64"
              print b > f
              close(f)
              got = 1
            }
          }
          END { print got + 0 }
        ' "$_tmp" 2>/dev/null)
        rm -f "$_tmp" 2>/dev/null
      fi
      # 本批提取成功时，对确实无图标的包写入 "-" 占位，避免滚动反复拉起 app_process
      if [ "$_got_any" = "1" ]; then
        for _mp in $_miss; do
          [ -r "$ICON_CACHE_DIR/$_mp.b64" ] || printf '-\n' > "$ICON_CACHE_DIR/$_mp.b64" 2>/dev/null
        done
      fi
    fi
  fi

  awk -v dir="$ICON_CACHE_DIR" -v pkgs="$_pkgs" '
    BEGIN {
      printf "ICONS="
      n = split(pkgs, a, " ")
      first = 1
      for (i = 1; i <= n; i++) {
        p = a[i]
        if (p == "") continue
        f = dir "/" p ".b64"
        rc = (getline b < f)
        if (rc >= 0) close(f)
        if (rc > 0) {
          gsub(/\r/, "", b)
          if (b != "" && b != "-") {
            if (!first) printf "\t"
            first = 0
            printf "%s|%s", p, b
          }
        }
      }
      printf "\n"
    }
  ' 2>/dev/null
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
  apps_get)
    cmd_apps_get
    ;;
  apps_set)
    shift
    cmd_apps_set 0 "$@"
    ;;
  apps_set_status)
    shift
    cmd_apps_set 1 "$@"
    ;;
  list_apps)
    cmd_list_apps "$2" "$3"
    ;;
  app_icons)
    shift
    cmd_app_icons "$@"
    ;;
  tile_install)
    if [ ! -r "$TILE_APK_PATH" ]; then
      echo "ERR=tile_apk_missing"
      exit 1
    fi
    install_tile_apk
    _irc=$?
    if [ "$_irc" = "0" ]; then
      webui_audit "tile_install result=OK"
      log_i "WebUI：已静默安装控制中心快捷开关应用并启动零轮询哨兵"
      emit_status "OK=tile_installed;"
    elif [ "$_irc" = "2" ]; then
      webui_audit "tile_install result=EXPORTED"
      log_w "WebUI：系统拦截静默安装，已导出伴生壳至 $TILE_DOWNLOAD_APK 供手动安装"
      emit_status "OK=tile_exported;EXPORT_PATH=$TILE_DOWNLOAD_APK;"
    else
      webui_audit "tile_install result=ERR"
      echo "ERR=tile_install_failed"
      exit 1
    fi
    ;;
  tile_uninstall)
    uninstall_tile_apk
    webui_audit "tile_uninstall result=OK"
    log_i "WebUI：已卸载控制中心快捷开关应用并停止哨兵"
    emit_status "OK=tile_uninstalled;"
    ;;
  tile_add)
    _tid="$2"
    _tcls=""
    case "$_tid" in
      master) _tcls="MasterTileService" ;;
      bypass) _tcls="InstantBypassTileService" ;;
      full)   _tcls="TempFullTileService" ;;
      sched)  _tcls="ScheduleTileService" ;;
      temp)   _tcls="ThermalTileService" ;;
      *) echo "ERR=bad_tile_id"; exit 1 ;;
    esac
    if ! tile_app_installed_fast; then
      echo "ERR=tile_not_installed"
      exit 1
    fi
    if command -v cmd >/dev/null 2>&1 && cmd statusbar add-tile "$TILE_PKG/.$_tcls" >/dev/null 2>&1; then
      webui_audit "tile_add=$_tid result=OK"
      echo "OK=tile_added"
    else
      echo "ERR=tile_add_unsupported"
      exit 1
    fi
    ;;
  tile_sync)
    if tile_app_installed_fast; then
      command -v dumpsys >/dev/null 2>&1 && dumpsys deviceidle whitelist "+$TILE_PKG" >/dev/null 2>&1
      start_tile_bridge
      sync_tile_state_fast
      emit_status "OK=tile_synced;"
    else
      stop_tile_bridge
      emit_status "OK=tile_absent;"
    fi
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
      sync_tile_state_fast
      echo "OK=already_running"
    else
      start_all_services
      sync_tile_state_fast
      echo "OK=started"
    fi
    ;;
  stop)
    stop_all_services
    sync_tile_state_fast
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
