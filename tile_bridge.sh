#!/system/bin/sh
# ============================================================
# tile_bridge.sh —— 控制中心伴生壳极速零轮询事件处理器
#
# 两种运行模式：
#   1. 常驻零 fork 模式（生产默认）：sh tile_bridge.sh --daemon
#      由单进程 inotifyd - 管道直驱，lib/common.sh 与硬件能力常驻内存，
#      平时阻塞在内核 read() 上 0 CPU / 0 唤醒；点击磁贴进程内直接裁决，
#      零 sh/webui.sh 二次 fork、零 chmod/chown/chcon/mv，~15-30ms 瞬间回执！
#   2. 单次回调模式（兼容单测与降级调用）：sh tile_bridge.sh <evts> <dir> <file>
# ============================================================

trap '' HUP
exec 7>&- 8>&- 9>&- 2>/dev/null

case "$0" in
  */*) MODDIR=${0%/*} ;;
  *)   MODDIR=/data/adb/modules/bypass_charger ;;
esac
case "$MODDIR" in
  ""|/) MODDIR=/data/adb/modules/bypass_charger ;;
  *) [ -d "$MODDIR" ] || MODDIR=/data/adb/modules/bypass_charger ;;
esac
MODULE_DIR="$MODDIR"
. "$MODDIR/lib/common.sh"

ensure_dirs

# 进程内直接执行单次磁贴请求（0 sh/webui.sh 子进程 fork，0 flock 竞争）
_process_req_file() {
  _req_src="$TILE_CMD_DIR/req"
  [ -r "$_req_src" ] || return 0

  _seq=""
  _act=""
  while IFS= read -r _rl || [ -n "$_rl" ]; do
    _rl="${_rl%$_CR}"
    case "$_rl" in
      seq=*) _seq="${_rl#seq=}" ;;
      act=*) _act="${_rl#act=}" ;;
    esac
  done < "$_req_src"
  rm -f "$_req_src" 2>/dev/null

  is_uint "$_seq" || _seq="0"
  [ -f "$MODULE_DIR/disable" ] && { sync_tile_state_fast "$_seq" "disabled"; return 0; }

  # 零 fork 加载配置与当前硬件模式（常驻模式复用内存 HW_* 零重读）
  ensure_config
  [ "${HW_SUP:-0}" = "1" ] && [ -n "${HW_NODE:-}" ] || detect_hw_fast
  load_config "$CONF_FILE" "precise"
  apply_hw_mode_pref "$MODE_PREF"
  clamp_config_for_mode "$HW_MODE"
  read_battery
  read_override_fast

  _err=""
  _post_op=""

  case "$_act" in
    refresh)
      ;;

    master_toggle)
      if [ "$ENABLED" = "1" ]; then
        ENABLED=0
        if save_config "$CONF_FILE"; then
          clear_override
          # 立即落盘配置并回执 ACK（~15ms 灭灯），硬件节点交由串行 stop_all_services 严格按冷却期安全复位，绝不与守护竞态写节点
          _post_op="stop"
        else
          _err="write_failed"
        fi
      else
        ENABLED=1
        if save_config "$CONF_FILE"; then
          demote_override_autoen
          _post_op="start"
        else
          _err="write_failed"
        fi
      fi
      ;;

    bypass_toggle)
      if [ "$ENABLED" = "1" ]; then
        case "$OV_VAL" in
          bypass:*)
            _was_ae="$OV_AUTO_EN"
            clear_override
            if [ "$_was_ae" = "1" ]; then
              ENABLED=0
              if save_config "$CONF_FILE"; then
                _post_op="stop_linked"
              else
                _err="write_failed"
              fi
            else
              _post_op="reload_auto"
            fi
            ;;
          *)
            if [ "$BAT_POWERED" != "1" ]; then
              _err="not_plugged"
            elif ! is_uint "$BAT_CAP"; then
              _err="no_cap"
            elif [ "$BAT_CAP" -le "$LOW_BATT_SAFETY" ]; then
              _err="low_battery"
            elif [ "$HW_MODE" = "compat" ] && [ "$BAT_CAP" -lt 80 ]; then
              _err="compat_floor_80"
            else
              if [ "$OV_AUTO_EN" = "1" ]; then
                set_override "bypass:$BAT_CAP:autoen"
              else
                set_override "bypass:$BAT_CAP"
              fi
              _post_op="reload_bypass"
            fi
            ;;
        esac
      else
        # 唯一支持总开关关闭时联动开启总开关的磁贴
        if [ "$BAT_POWERED" != "1" ]; then
          _err="not_plugged"
        elif ! is_uint "$BAT_CAP"; then
          _err="no_cap"
        elif [ "$BAT_CAP" -le "$LOW_BATT_SAFETY" ]; then
          _err="low_battery"
        elif [ "$HW_MODE" = "compat" ] && [ "$BAT_CAP" -lt 80 ]; then
          _err="compat_floor_80"
        else
          ENABLED=1
          if save_config "$CONF_FILE"; then
            set_override "bypass:$BAT_CAP:autoen"
            _post_op="start_linked"
          else
            _err="write_failed"
          fi
        fi
      fi
      ;;

    full_toggle)
      if [ "$ENABLED" != "1" ]; then
        _err="disabled"
      elif [ "$OV_VAL" = "full" ]; then
        clear_override
        _post_op="reload_auto"
      elif [ "$BAT_POWERED" != "1" ]; then
        _err="not_plugged"
      else
        set_override "full"
        _post_op="reload_full"
      fi
      ;;

    sched_toggle)
      if [ "$ENABLED" != "1" ]; then
        _err="disabled"
      else
        if [ "$SCHEDULE_ENABLED" = "1" ]; then SCHEDULE_ENABLED=0; else SCHEDULE_ENABLED=1; fi
        if [ "$SCHEDULE_ENABLED" = "1" ] && [ "$SCHEDULE_START" = "$SCHEDULE_END" ]; then
          _err="schedule_same"
        elif save_config "$CONF_FILE"; then
          demote_override_autoen
          _post_op="reload"
        else
          _err="write_failed"
        fi
      fi
      ;;

    temp_toggle)
      if [ "$ENABLED" != "1" ]; then
        _err="disabled"
      else
        if [ "$TEMP_PROTECT" = "1" ]; then TEMP_PROTECT=0; else TEMP_PROTECT=1; fi
        if save_config "$CONF_FILE"; then
          demote_override_autoen
          _post_op="reload"
        else
          _err="write_failed"
        fi
      fi
      ;;

    *)
      _err="bad_action"
      ;;
  esac

  # 1) 零 fork 立即发 EVT:RELOAD（守护进程在几毫秒内同步写 sysfs 节点）
  case "$_post_op" in
    reload|reload_auto|reload_bypass|reload_full)
      send_event "EVT:RELOAD" 2>/dev/null
      ;;
  esac

  # 2) 配置与覆盖态已落盘，零 fork 立即写回 state.kv 带 ACK_SEQ（~1-2ms，控制中心瞬时刷新！）
  sync_tile_state_fast "$_seq" "$_err" "keep"

  # 3) 随后同步完成守护启停与日志审计（单进程串行化，绝不并发竞争，也不阻塞 UI 亮灭反馈）
  case "$_post_op" in
    stop)
      stop_all_services
      log_i "快捷开关：已关闭旁路总开关，恢复充电并退出守护"
      sync_tile_state_fast "$_seq" ""
      ;;
    stop_linked)
      stop_all_services
      log_i "快捷开关：已取消立即旁路，联动还原关闭旁路总开关"
      sync_tile_state_fast "$_seq" ""
      ;;
    start)
      start_all_services
      log_i "快捷开关：已开启旁路总开关，拉起事件驱动守护"
      sync_tile_state_fast "$_seq" ""
      ;;
    start_linked)
      start_all_services
      log_i "快捷开关：立即旁路联动开启总开关并锁定 ${BAT_CAP}% 旁路"
      sync_tile_state_fast "$_seq" ""
      ;;
    reload_auto)
      log_i "快捷开关：已恢复自动旁路规则"
      ;;
    reload_bypass)
      log_i "快捷开关：已开启立即旁路（${BAT_CAP}%）"
      ;;
    reload_full)
      log_i "快捷开关：已开启临时充满（${BAT_CAP}%）"
      ;;
  esac
  return 0
}

_drain_reqs() {
  _dn=0
  while [ -r "$TILE_CMD_DIR/req" ] && [ "$_dn" -lt 16 ]; do
    _process_req_file
    _dn=$((_dn + 1))
  done
}

# ---------- 模式 1：单进程常驻零轮询事件循环（--daemon）----------
if [ "$1" = "--daemon" ]; then
  escape_cgroup "$$"
  [ -f "$MODULE_DIR/disable" ] && exit 0
  tile_app_installed_fast || exit 0
  tile_ensure_sandbox || exit 1

  # 单实例原子锁
  if ! mkdir "$TILE_BRIDGE_LOCK" 2>/dev/null; then
    _op=$(read_line "$TILE_BRIDGE_LOCK/pid")
    if pid_is_tile_bridge "$_op"; then
      exit 0
    fi
    rm -rf "$TILE_BRIDGE_LOCK" 2>/dev/null
    mkdir "$TILE_BRIDGE_LOCK" 2>/dev/null || exit 0
  fi
  printf '%s\n' "$$" > "$TILE_BRIDGE_LOCK/pid" 2>/dev/null
  printf '%s\n' "$$" > "$TILE_BRIDGE_PID_FILE" 2>/dev/null

  _ino_bin=""
  for _cand in "${BYPASS_INOTIFYD_BIN:-}" /system/bin/inotifyd /data/adb/ksu/bin/busybox; do
    [ -n "$_cand" ] && [ -x "$_cand" ] || continue
    case "$_cand" in
      *busybox) _ino_bin="$_cand inotifyd" ;;
      *) _ino_bin="$_cand" ;;
    esac
    break
  done
  [ -z "$_ino_bin" ] && command -v inotifyd >/dev/null 2>&1 && _ino_bin=$(command -v inotifyd)
  if [ -z "$_ino_bin" ]; then
    rm -rf "$TILE_BRIDGE_LOCK" "$TILE_BRIDGE_PID_FILE" 2>/dev/null
    exit 1
  fi

  _INO_PID=""
  _bridge_cleanup() {
    if [ -n "$_INO_PID" ] && [ -d "$PROC_ROOT/$_INO_PID" ]; then
      kill -9 "$_INO_PID" 2>/dev/null
    fi
    exec 6<&- 2>/dev/null
    _lp=$(read_line "$TILE_BRIDGE_LOCK/pid")
    if [ "$_lp" = "$$" ]; then
      rm -f "$TILE_FIFO" "$TILE_INO_PID_FILE" "$TILE_BRIDGE_PID_FILE" 2>/dev/null
      rm -rf "$TILE_BRIDGE_LOCK" 2>/dev/null
    fi
  }
  trap _bridge_cleanup EXIT
  trap 'exit 0' INT TERM

  rm -f "$TILE_FIFO" 2>/dev/null
  mkfifo -m 600 "$TILE_FIFO" 2>/dev/null || exit 1

  # 启动原生 inotifyd - 推送到 FIFO（严格关闭锁 fd，脱离 cgroup 防冻结）
  $_ino_bin - "$TILE_CMD_DIR:myw" </dev/null >"$TILE_FIFO" 2>/dev/null 3>&- 4>&- 7>&- 8>&- 9>&- &
  _INO_PID=$!
  printf '%s\n' "$_INO_PID" > "$TILE_INO_PID_FILE" 2>/dev/null
  escape_cgroup "$_INO_PID"

  # 启动前预热硬件能力到内存，后续每次点击零重读 hw.cache
  detect_hw_fast
  exec 6<"$TILE_FIFO"
  # 若启动前已有待处理请求，先排空一次
  _drain_reqs

  # 主事件循环：静默阻塞在内核 read() 上，0 CPU / 0 唤醒；伴生壳被卸载时 inotifyd 退出触发 EOF 自动收尾
  while IFS= read -r _ev <&6; do
    case "$_ev" in
      *"	req"|*" req")
        _drain_reqs
        ;;
    esac
  done
  exit 0
fi

# ---------- 模式 2：单次回调模式（兼容单元测试与降级调用）----------
_file="$3"
[ "$_file" = "req" ] || exit 0
exec 3>&- 2>/dev/null
if command -v flock >/dev/null 2>&1; then
  (
    _fl_try=0
    while ! flock -n 7; do
      _fl_try=$((_fl_try + 1))
      [ "$_fl_try" -ge 50 ] && exit 0
      sleep 0.1
    done
    _drain_reqs
  ) 7>"$TILE_LOCK"
else
  _drain_reqs
fi
