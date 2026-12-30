#!/system/bin/sh
# ============================================================
# bypassd.sh —— 统一事件驱动旁路供电守护进程
#
# 核心设计（去除巡检间隔，兼顾即时响应与极致省电）：
#   1. 单进程 FIFO 多路复用主循环（exec 3<> event.fifo）：
#      - 电池电量变化（battery_level）与插拔/状态变化（battery_status）
#        由 logcat -b events 直接注入 FIFO，毫秒级响应，无需轮询。
#      - WebUI 配置变更 / 临时覆盖 / 停止命令写入 FIFO，即时生效。
#   2. 未插电零唤醒：拔电即恢复充电节点并撤除全部定时器，
#      主循环静默阻塞在内核 read() 上，不消耗电量。
#   3. 插电智能守卫：仅在插电（市电供电）时按需挂单次定时器——
#      精确对准定时窗口边界、兼容模式 20s 写后复核、防厂商 HAL 篡改。
#   4. 自动降级兜底：若精简系统关闭了 logd 导致事件流不可用，
#      自动切入低频兜底模式，待 logd 恢复后自动切回零轮询模式。
#
# 退出码约定（供 supervise.sh 判别）：
#   3 = 未找到充电控制节点（致命不支持）
#   4 = 主动停止 / 已关闭 / 模块已禁用（不再重启）
#   其它 = 异常退出（看护退避重启）
# ============================================================

trap '' HUP
# 纵深防御：关闭任何可能从调用者继承的文件锁 fd（防 tile.lock / log.lock / node.lock 死锁）
exec 6>&- 7>&- 8>&- 9>&- 2>/dev/null

MODDIR=${0%/*}
case "$MODDIR" in
  ""|/) MODDIR=/data/adb/modules/bypass_charger ;;
  *) [ -d "$MODDIR" ] || MODDIR=/data/adb/modules/bypass_charger ;;
esac
MODULE_DIR="$MODDIR"
. "$MODDIR/lib/common.sh"

# 立即脱离宿主应用的 cgroup 与 OOM 评分（防止系统冻结器冻结事件监听与守护主循环）
escape_cgroup "$$"
ensure_dirs
ensure_config

SELF=$$

# ---------- 1. 探测充电控制节点（支持精确/兼容双模热切换）----------
CONTROL_FILE=""
SOC_LIMIT_FILE=""
SMART_CHG_FILE=""
MODE="compat"
CTRL_TYPE="smart_night"
CUR_MODE_SIG=""

bind_hw_mode() {
  _is_rebind="${1:-0}"
  if [ "$_is_rebind" = "0" ]; then
    detect_hw_fast
    if [ "$HW_SUP" != "1" ] || [ -z "$HW_NODE" ] || [ ! -e "$HW_NODE" ]; then
      log_e "未找到充电控制节点（smart_night / night_charging / oplus_chg），本机型暂不支持"
      return 1
    fi
    load_config "$CONF_FILE" "precise"
  fi

  apply_hw_mode_pref "$MODE_PREF"
  _new_sig="$HW_MODE:$HW_CTRL_TYPE"

  if [ "$_is_rebind" = "1" ] && [ "$_new_sig" = "$CUR_MODE_SIG" ]; then
    return 0
  fi

  if [ "$_is_rebind" = "1" ]; then
    restore_nodes "$CONTROL_FILE" "$SOC_LIMIT_FILE" "$SMART_CHG_FILE"
    LAST_EN=""
    LAST_DI=""
    HYST_BYPASS=""
    LAST_SMART_CHG_TARGET=""
    LAST_WARN_FLOOR=""
    VERIFY_LEFT=0
    VERIFY_AT=0
  fi

  CONTROL_FILE="$HW_NODE"
  SOC_LIMIT_FILE="$HW_SOC"
  SMART_CHG_FILE="$HW_SC"
  MODE="$HW_MODE"
  CTRL_TYPE="$HW_CTRL_TYPE"
  CUR_MODE_SIG="$_new_sig"

  _tag="控制节点"
  [ "$_is_rebind" = "1" ] && _tag="模式已热切换"
  case "$CTRL_TYPE" in
    oplus_mmi)      log_i "${_tag}: $CONTROL_FILE（精确模式 · OPLUS mmi_charging_enable 1-100% 真旁路）" ;;
    oplus_up_limit) log_i "${_tag}: $CONTROL_FILE（精确模式 · OPLUS chg_up_limit 1-100% 真旁路）" ;;
    soc_limit)      log_i "${_tag}: $SOC_LIMIT_FILE（精确模式 · soc_limit 1-100%）" ;;
    smart_chg)      log_i "${_tag}: $SMART_CHG_FILE（精确模式 · Surge MCA smart_chg 1-100%）" ;;
    smart_chg_nav)  log_i "${_tag}: $SMART_CHG_FILE（精确模式 · smart_chg bit1 1-100%）" ;;
    *)
      if [ "$HW_DUAL_MODE" = "1" ] && [ "$MODE_PREF" = "compat" ]; then
        log_i "${_tag}: $CONTROL_FILE（兼容模式 80-100% · 用户手动指定）"
      elif [ -e "${CONTROL_FILE%/*}/soc_limit" ]; then
        log_w "${_tag}: $CONTROL_FILE（soc_limit 不可写，退回兼容模式 80-100%）"
      else
        log_i "${_tag}: $CONTROL_FILE（兼容模式 80-100%）"
      fi
      ;;
  esac
  return 0
}

bind_hw_mode 0 || exit 3

# ---------- 2. 单实例原子锁（带 cmdline 校验，防 PID 复用）----------
STALE_LOCK_RECOVERED=0
acquire_daemon_lock() {
  if mkdir "$DAEMON_LOCK" 2>/dev/null; then
    return 0
  fi
  _op=$(read_line "$DAEMON_LOCK/pid")
  if pid_is_daemon "$_op"; then
    log_w "已有守护进程 PID=$_op 持锁运行，本实例退出"
    return 1
  fi
  STALE_LOCK_RECOVERED=1
  log_w "回收残留单实例锁（旧 PID=${_op:-空} 已失效）"
  rm -rf "$DAEMON_LOCK" 2>/dev/null
  mkdir "$DAEMON_LOCK" 2>/dev/null && return 0
  log_w "单实例锁被并发实例抢先取得，本实例退出"
  return 1
}

acquire_daemon_lock || exit 0
printf '%s\n' "$SELF" > "$DAEMON_LOCK/pid" 2>/dev/null
printf '%s\n' "$SELF" > "$DAEMON_PID_FILE" 2>/dev/null
chmod 644 "$DAEMON_PID_FILE" 2>/dev/null

# 仅在回收异常崩溃残留锁时执行全量 pgrep 扫尾（正常启停跳过 4x pgrep，启动提速 ~150ms）
kill_stray_daemons() {
  if [ "$STALE_LOCK_RECOVERED" = "1" ] && command -v pgrep >/dev/null 2>&1; then
    for _p in $(pgrep -f "$MODULE_DIR/bypassd.sh" 2>/dev/null) \
              $(pgrep -f "bypass_charger/auto_bypass.sh" 2>/dev/null); do
      is_uint "$_p" || continue
      [ "$_p" = "$SELF" ] && continue
      if pid_is_daemon "$_p" || pid_is_legacy_daemon "$_p"; then
        log_w "清理残留旧守护实例 PID=$_p"
        kill "$_p" 2>/dev/null
        sleep 0.05
        [ -d "$PROC_ROOT/$_p" ] && kill_tree "$_p"
      fi
    done
    cleanup_daemon_children force
  else
    cleanup_daemon_children
  fi
}
kill_stray_daemons

# ---------- 3. 事件 FIFO 与子进程管理 ----------
FEEDER_PID=""
FEEDER_ALIVE=0
FEEDER_HEALTHY=1
FEEDER_FAILS=0
FEEDER_START_TS=0
FEEDER_NEXT_RETRY_TS=0
LOGCAT_TS_MODE=0

APP_FEEDER_PID=""
APP_FEEDER_ALIVE=0
APP_FEEDER_GEN=0
APP_FEEDER_FAILS=0
APP_FEEDER_START_TS=0
APP_FEEDER_NEXT_RETRY_TS=0

TIMER_PID=""
TIMER_GEN=0
TIMER_DEADLINE=0
STOPPING=0

LOGCAT_BIN="${BYPASS_LOGCAT_BIN:-}"
if [ -z "$LOGCAT_BIN" ]; then
  if [ -x /system/bin/logcat ]; then
    LOGCAT_BIN=/system/bin/logcat
  else
    LOGCAT_BIN=$(command -v logcat 2>/dev/null)
  fi
fi
APP_LOGCAT_BIN="${BYPASS_APP_LOGCAT_BIN:-$LOGCAT_BIN}"

set_engine_state() {
  printf '%s\n' "$1" > "$ENGINE_FILE" 2>/dev/null
}

cancel_timer() {
  if [ -f "$TIMER_SLEEP_PID_FILE" ]; then
    _tsp=$(read_line "$TIMER_SLEEP_PID_FILE")
    pid_is_sleep "$_tsp" && kill -9 "$_tsp" 2>/dev/null
  fi
  if [ -n "$TIMER_PID" ]; then
    kill_tree "$TIMER_PID"
    wait "$TIMER_PID" 2>/dev/null
    TIMER_PID=""
  fi
  # 再兜底检查一次（防极短竞态窗口内子 shell 刚写出 sleep pid）
  if [ -f "$TIMER_SLEEP_PID_FILE" ]; then
    _tsp=$(read_line "$TIMER_SLEEP_PID_FILE")
    pid_is_sleep "$_tsp" && kill -9 "$_tsp" 2>/dev/null
  fi
  TIMER_DEADLINE=0
  rm -f "$TIMER_PID_FILE" "$TIMER_SLEEP_PID_FILE" 2>/dev/null
}

arm_timer() {
  _sec="$1"
  cancel_timer
  is_uint "$_sec" || return 0
  [ "$_sec" -le 0 ] && return 0
  TIMER_GEN=$((TIMER_GEN + 1))
  _gen="$TIMER_GEN"
  TIMER_DEADLINE=$(( $(date +%s) + _sec ))
  (
    trap - EXIT INT TERM USR1
    sleep "$_sec" &
    _sp=$!
    printf '%s\n' "$_sp" > "$TIMER_SLEEP_PID_FILE" 2>/dev/null
    wait "$_sp" 2>/dev/null
    _rc=$?
    rm -f "$TIMER_SLEEP_PID_FILE" 2>/dev/null
    [ "$_rc" -eq 0 ] && printf 'EVT:TIMER:%s\n' "$_gen" >&3 2>/dev/null
  ) &
  TIMER_PID=$!
  printf '%s\n' "$TIMER_PID" > "$TIMER_PID_FILE" 2>/dev/null
}

stop_feeder() {
  if [ -f "$LOGCAT_PID_FILE" ]; then
    _lp=$(read_line "$LOGCAT_PID_FILE")
    pid_is_logcat "$_lp" && kill -9 "$_lp" 2>/dev/null
    rm -f "$LOGCAT_PID_FILE" 2>/dev/null
  fi
  if [ -n "$FEEDER_PID" ]; then
    kill_tree "$FEEDER_PID"
    wait "$FEEDER_PID" 2>/dev/null
    FEEDER_PID=""
  fi
  rm -f "$FEEDER_PID_FILE" 2>/dev/null
  FEEDER_ALIVE=0
}

start_feeder() {
  stop_feeder
  if [ -z "$LOGCAT_BIN" ] || [ ! -x "$LOGCAT_BIN" ]; then
    FEEDER_HEALTHY=0
    FEEDER_ALIVE=0
    set_engine_state "degraded"
    return 1
  fi
  FEEDER_START_TS=$(date +%s)
  if [ "$LOGCAT_TS_MODE" = "1" ]; then
    _arg_t=$(date '+%m-%d %H:%M:%S.000')
  else
    _arg_t="1"
  fi
  (
    trap - EXIT INT TERM USR1
    "$LOGCAT_BIN" -b events -v tag -T "$_arg_t" -s battery_level:I battery_status:I >&3 2>/dev/null &
    _lp=$!
    printf '%s\n' "$_lp" > "$LOGCAT_PID_FILE" 2>/dev/null
    wait "$_lp" 2>/dev/null
    _rc=$?
    rm -f "$LOGCAT_PID_FILE" 2>/dev/null
    printf 'EVT:FEEDER_EXIT:%s\n' "$_rc" >&3 2>/dev/null
  ) &
  FEEDER_PID=$!
  printf '%s\n' "$FEEDER_PID" > "$FEEDER_PID_FILE" 2>/dev/null
  FEEDER_ALIVE=1
  return 0
}

stop_app_feeder() {
  APP_FEEDER_GEN=$((APP_FEEDER_GEN + 1))
  if [ -f "$APP_LOGCAT_PID_FILE" ]; then
    _alp=$(read_line "$APP_LOGCAT_PID_FILE")
    pid_is_app_logcat "$_alp" && kill -9 "$_alp" 2>/dev/null
    rm -f "$APP_LOGCAT_PID_FILE" 2>/dev/null
  fi
  if [ -n "$APP_FEEDER_PID" ]; then
    kill_tree "$APP_FEEDER_PID"
    wait "$APP_FEEDER_PID" 2>/dev/null
    APP_FEEDER_PID=""
  fi
  rm -f "$APP_FEEDER_PID_FILE" 2>/dev/null
  APP_FEEDER_ALIVE=0
}

# 按需启动前台应用事件流（仅在「已插电 + APP_BYPASS=1 + 名单非空」时运行，未插电零进程零唤醒）
start_app_feeder() {
  stop_app_feeder
  if [ -z "$APP_LOGCAT_BIN" ] || [ ! -x "$APP_LOGCAT_BIN" ]; then
    APP_FEEDER_ALIVE=0
    return 1
  fi
  APP_FEEDER_GEN=$((APP_FEEDER_GEN + 1))
  _agen="$APP_FEEDER_GEN"
  APP_FEEDER_START_TS=$(date +%s)
  _app_t=$(date '+%m-%d %H:%M:%S.000' 2>/dev/null)
  [ -z "$_app_t" ] && _app_t="1"
  (
    trap - EXIT INT TERM USR1
    "$APP_LOGCAT_BIN" -b events -v tag -T "$_app_t" -s wm_set_resumed_activity:I wm_resume_activity:I am_resume_activity:I screen_toggled:I >&3 2>/dev/null &
    _alp=$!
    printf '%s\n' "$_alp" > "$APP_LOGCAT_PID_FILE" 2>/dev/null
    wait "$_alp" 2>/dev/null
    _rc=$?
    rm -f "$APP_LOGCAT_PID_FILE" 2>/dev/null
    printf 'EVT:APP_FEEDER_EXIT:%s:%s\n' "$_agen" "$_rc" >&3 2>/dev/null
  ) &
  APP_FEEDER_PID=$!
  printf '%s\n' "$APP_FEEDER_PID" > "$APP_FEEDER_PID_FILE" 2>/dev/null
  APP_FEEDER_ALIVE=1
  return 0
}

cleanup() {
  STOPPING=1
  cancel_timer
  stop_app_feeder
  stop_feeder
  restore_nodes "$CONTROL_FILE" "$SOC_LIMIT_FILE" "$SMART_CHG_FILE"
  exec 3>&- 2>/dev/null
  _lp=$(read_line "$DAEMON_LOCK/pid")
  if [ "$_lp" = "$SELF" ]; then
    rm -f "$DAEMON_PID_FILE" "$EVENT_FIFO" "$ENGINE_FILE" "$THERMAL_FILE" "$APP_STATE_FILE" 2>/dev/null
    rm -rf "$DAEMON_LOCK" 2>/dev/null
  fi
  sync_tile_state_fast
  log_i "守护进程退出（PID=$SELF），已恢复正常充电"
}

trap cleanup EXIT
trap 'exit 0' INT TERM

# 建立 FIFO（权限 600，仅 root 可写）
rm -f "$EVENT_FIFO" 2>/dev/null
if ! mkfifo -m 600 "$EVENT_FIFO" 2>/dev/null; then
  log_e "无法创建事件管道 $EVENT_FIFO"
  exit 1
fi
exec 3<>"$EVENT_FIFO"
# 兼容旧习惯：收到 SIGUSR1 也注入事件立即重新裁决
trap 'printf "EVT:RELOAD\n" >&3 2>/dev/null' USR1

# ---------- 4. 裁决状态机 ----------
LAST_EN=""
LAST_DI=""
HYST_BYPASS=""
LAST_SMART_CHG_TARGET=""
LAST_WARN_FLOOR=""
IDLE_STATE=""
LAST_PLUGGED=""
LAST_SEEN_CAP=""
THERMAL_PAUSED=0
VERIFY_LEFT=0
VERIFY_AT=0
NODE_WRITE_DEFER_SEC=0

# 非阻塞硬件写冷却合并防抖：若距上次真实写 sysfs 充电节点不足冷却期，推迟到短定时器再统一落盘，
# 彻底避免连点磁贴/WebUI 撞上小米 mca_smart_charge.ko cancel_delayed_work_sync AB-BA 内核死锁
_defer_if_cooling() {
  node_write_cooldown_rem
  if [ "$NODE_CD_REM_CS" -gt 0 ]; then
    _dsec=$(( (NODE_CD_REM_CS + 99) / 100 ))
    [ "$_dsec" -lt 1 ] && _dsec=1
    if [ "$NODE_WRITE_DEFER_SEC" -eq 0 ] || [ "$_dsec" -lt "$NODE_WRITE_DEFER_SEC" ]; then
      NODE_WRITE_DEFER_SEC="$_dsec"
    fi
    return 0
  fi
  return 1
}

# 立即旁路联动开启总开关后的统一自动还原退出（拔电 / 触及安全线 / 兼容下限不足）
auto_disable_linked_master() {
  clear_override
  ENABLED=0
  save_config "$CONF_FILE"
  restore_nodes "$CONTROL_FILE" "$SOC_LIMIT_FILE" "$SMART_CHG_FILE"
  log_i "$1"
  exit 4
}

# 指定应用自动旁路运行态
APP_BYPASS_ACTIVE=0
APP_BYPASS_PKG=""
APP_BYPASS_SRC=""
APP_LOCK_CAP=""
APP_LEAVE_DEADLINE=0
APP_RELOAD_CHECK=0

set_thermal_state() {
  printf '%s\n' "$1" > "$THERMAL_FILE" 2>/dev/null
}

set_app_state() {
  if [ -n "$1" ]; then
    printf '%s\n' "$1" > "$APP_STATE_FILE" 2>/dev/null
  else
    rm -f "$APP_STATE_FILE" 2>/dev/null
  fi
}

clear_app_bypass() {
  _was="$APP_BYPASS_ACTIVE"
  _oldp="$APP_BYPASS_PKG"
  APP_BYPASS_ACTIVE=0
  APP_BYPASS_PKG=""
  APP_BYPASS_SRC=""
  APP_LOCK_CAP=""
  APP_LEAVE_DEADLINE=0
  set_app_state ""
  if [ "$_was" = "1" ]; then
    # 保留进入应用前的 HYST_BYPASS / LAST_EN / LAST_DI：
    # 原本在充电(0)则退出应用后立即恢复充电；原本已在常规滞回旁路(1)则退出应用后继续维持旁路
    [ -n "${1:-}" ] && log_i "$1"
  fi
}

sync_foreground_app() {
  if [ "$APP_BYPASS_BG" = "1" ] && get_bg_bypass_pkg; then
    APP_LEAVE_DEADLINE=0
    APP_BYPASS_SRC="bg"
    if [ "$APP_BYPASS_ACTIVE" != "1" ] || [ "$APP_BYPASS_PKG" != "$BG_PKG" ]; then
      APP_BYPASS_ACTIVE=1
      APP_BYPASS_PKG="$BG_PKG"
      is_uint "$BAT_CAP" && APP_LOCK_CAP="$BAT_CAP"
      set_app_state "$BG_PKG"
      log_i "检测到后台/投屏运行指定应用（$BG_PKG），进入应用自动旁路"
    fi
    return 0
  fi
  get_foreground_pkg || return 1
  if app_in_list "$FG_PKG"; then
    APP_LEAVE_DEADLINE=0
    APP_BYPASS_SRC="fg"
    if [ "$APP_BYPASS_ACTIVE" != "1" ] || [ "$APP_BYPASS_PKG" != "$FG_PKG" ]; then
      APP_BYPASS_ACTIVE=1
      APP_BYPASS_PKG="$FG_PKG"
      is_uint "$BAT_CAP" && APP_LOCK_CAP="$BAT_CAP"
      set_app_state "$FG_PKG"
      log_i "前台命中指定应用（$FG_PKG），进入应用自动旁路"
    fi
    return 0
  fi
  return 1
}

# 计算精确模式目标 soc_limit（比阈值低 1%，最低 1%）
calc_soc_limit() {
  _t=$(( $1 - 1 ))
  [ "$_t" -lt 1 ] && _t=1
  printf '%d' "$_t"
}

# 应用停充（支持 OPLUS mmi/chg_up_limit、soc_limit、Surge MCA/MTK smart_chg 与 smart_night，零冗余 subshell）
apply_pause() {
  _reason="$1"
  _target_cap="$2"

  if [ "$CTRL_TYPE" = "oplus_mmi" ]; then
    read_fast "$CONTROL_FILE"
    if [ "$RVAL" != "0" ]; then
      _defer_if_cooling && return 0
      if write_node "$CONTROL_FILE" 0; then
        log_i "$_reason -> 停充真旁路（mmi_charging_enable=0）"
      else
        log_e "写入 mmi_charging_enable 失败: $CONTROL_FILE"
      fi
    fi
    return 0
  fi

  if [ "$CTRL_TYPE" = "oplus_up_limit" ]; then
    _wl="$_target_cap"
    is_uint "$BAT_CAP" && [ "$BAT_CAP" -lt "$_wl" ] && _wl="$BAT_CAP"
    [ "$_wl" -gt 99 ] && _wl=99
    [ "$_wl" -lt 1 ] && _wl=1
    _rl=$(( _wl - 5 ))
    [ "$_rl" -lt 1 ] && _rl=1
    _want_u="1,${_wl},0,${_rl},2"
    read_fast "$CONTROL_FILE"
    if [ "$RVAL" != "$_want_u" ]; then
      _defer_if_cooling && return 0
      if write_node "$CONTROL_FILE" "$_want_u"; then
        log_i "$_reason -> 停充真旁路（chg_up_limit=$_want_u）"
      else
        log_e "写入 chg_up_limit 失败: $CONTROL_FILE"
      fi
    fi
    return 0
  fi

  if [ "$CTRL_TYPE" = "soc_limit" ]; then
    read_fast "$CONTROL_FILE"
    if [ "$RVAL" != "0" ]; then
      _defer_if_cooling && return 0
      write_node "$CONTROL_FILE" 0
    fi

    _wl=$(( _target_cap - 1 ))
    [ "$_wl" -lt 1 ] && _wl=1
    read_fast "$SOC_LIMIT_FILE"; _cur_l="$RVAL"
    is_uint "$_cur_l" || _cur_l=100
    if [ "$_wl" != "$_cur_l" ]; then
      _defer_if_cooling && return 0
      if write_node "$SOC_LIMIT_FILE" "$_wl"; then
        log_i "$_reason -> 停充（soc_limit=${_wl}%）"
      else
        log_e "写入 soc_limit 失败: $SOC_LIMIT_FILE"
      fi
    fi
    return 0
  fi

  if [ "$CTRL_TYPE" = "smart_chg" ] || [ "$CTRL_TYPE" = "smart_chg_nav" ]; then
    read_fast "$CONTROL_FILE"
    if [ "$RVAL" != "0" ]; then
      _defer_if_cooling && return 0
      write_node "$CONTROL_FILE" 0
    fi

    _eff_t="$_target_cap"
    is_uint "$BAT_CAP" && [ "$BAT_CAP" -lt "$_eff_t" ] && _eff_t="$BAT_CAP"
    _wl=$(( _eff_t - 1 ))
    [ "$_wl" -lt 1 ] && _wl=1
    if [ "$CTRL_TYPE" = "smart_chg_nav" ]; then
      _cmd=$(( _wl * 65536 + 3 ))
      _on=0
      smart_chg_nav_on "$SMART_CHG_FILE" && _on=1
    else
      _cmd=$(( _wl * 65536 + 17 ))
      _on=0
      smart_chg_endurance_on "$SMART_CHG_FILE" && _on=1
    fi
    if [ "$_on" = "0" ] || [ "$LAST_SMART_CHG_TARGET" != "$_wl" ]; then
      _defer_if_cooling && return 0
      if write_node "$SMART_CHG_FILE" "$_cmd"; then
        LAST_SMART_CHG_TARGET="$_wl"
        log_i "$_reason -> 停充（smart_chg 上限 ${_wl}%）"
      else
        log_e "写入 smart_chg 失败: $SMART_CHG_FILE"
      fi
    fi
    return 0
  fi

  # 兼容模式（smart_night / night_charging）
  _now_ts=$(date +%s)
  read_fast "$CONTROL_FILE"; _cur="$RVAL"
  if [ "$_cur" != "1" ]; then
    _defer_if_cooling && return 0
    if write_node "$CONTROL_FILE" 1; then
      log_i "$_reason -> 开启旁路 [$BAT_STATUS]"
      VERIFY_LEFT=3
      VERIFY_AT=$(( _now_ts + 20 ))
    else
      log_e "写入控制节点失败: $CONTROL_FILE"
    fi
  elif [ "$VERIFY_LEFT" -gt 0 ] && [ "$_now_ts" -ge "$VERIFY_AT" ]; then
    if is_actively_charging; then
      _defer_if_cooling && return 0
      _abs_cur="${BAT_CUR_UA#-}"
      VERIFY_LEFT=$((VERIFY_LEFT - 1))
      VERIFY_AT=$(( _now_ts + 20 ))
      if [ "$VERIFY_LEFT" -gt 0 ]; then
        log_w "写入旁路后仍在充电（-$((_abs_cur / 1000))mA），重试写入（剩 ${VERIFY_LEFT} 次）"
      else
        log_w "多次重试旁路后仍在充电（-$((_abs_cur / 1000))mA），暂停重试，等待下次状态变化"
      fi
      write_node "$CONTROL_FILE" 1
    else
      VERIFY_LEFT=0
    fi
  fi
}

# 应用恢复充电（零冗余 subshell）
apply_resume() {
  _reason="$1"
  VERIFY_LEFT=0

  if [ "$CTRL_TYPE" = "oplus_mmi" ]; then
    read_fast "$CONTROL_FILE"
    if [ "$RVAL" != "1" ]; then
      _defer_if_cooling && return 0
      if write_node "$CONTROL_FILE" 1; then
        log_i "$_reason -> 恢复正常充电（mmi_charging_enable=1）"
      else
        log_e "恢复 mmi_charging_enable 失败: $CONTROL_FILE"
      fi
    fi
    return 0
  fi

  if [ "$CTRL_TYPE" = "oplus_up_limit" ]; then
    read_fast "$CONTROL_FILE"
    case "$RVAL" in
      1,*)
        _defer_if_cooling && return 0
        if write_node "$CONTROL_FILE" "0,80,0,80,2"; then
          log_i "$_reason -> 解除 chg_up_limit 上限，恢复充电"
        else
          log_e "解除 chg_up_limit 失败: $CONTROL_FILE"
        fi
        ;;
    esac
    return 0
  fi

  if [ "$CTRL_TYPE" = "soc_limit" ]; then
    read_fast "$CONTROL_FILE"
    if [ "$RVAL" != "0" ]; then
      _defer_if_cooling && return 0
      write_node "$CONTROL_FILE" 0
    fi
    read_fast "$SOC_LIMIT_FILE"
    if [ "$RVAL" != "100" ]; then
      _defer_if_cooling && return 0
      if write_node "$SOC_LIMIT_FILE" 100; then
        log_i "$_reason -> 放开充电上限（100%）"
      else
        log_e "恢复 soc_limit 失败: $SOC_LIMIT_FILE"
      fi
    fi
    return 0
  fi

  if [ "$CTRL_TYPE" = "smart_chg" ] || [ "$CTRL_TYPE" = "smart_chg_nav" ]; then
    read_fast "$CONTROL_FILE"
    if [ "$RVAL" != "0" ]; then
      _defer_if_cooling && return 0
      write_node "$CONTROL_FILE" 0
    fi
    if [ "$CTRL_TYPE" = "smart_chg_nav" ]; then
      _rel_cmd=2
      _on=0
      smart_chg_nav_on "$SMART_CHG_FILE" && _on=1
    else
      _rel_cmd=16
      _on=0
      smart_chg_endurance_on "$SMART_CHG_FILE" && _on=1
    fi
    if [ "$_on" = "1" ] || [ -n "$LAST_SMART_CHG_TARGET" ]; then
      _defer_if_cooling && return 0
      if write_node "$SMART_CHG_FILE" "$_rel_cmd"; then
        LAST_SMART_CHG_TARGET=""
        log_i "$_reason -> 解除 smart_chg 上限，恢复充电"
      else
        log_e "解除 smart_chg 失败: $SMART_CHG_FILE"
      fi
    fi
    return 0
  fi

  read_fast "$CONTROL_FILE"
  if [ "$RVAL" != "0" ]; then
    _defer_if_cooling && return 0
    if write_node "$CONTROL_FILE" 0; then
      log_i "$_reason -> 恢复正常充电 [$BAT_STATUS]"
    else
      log_e "恢复控制节点失败: $CONTROL_FILE"
    fi
  fi
}

# 按需挂单次定时器（未插电零定时器！）
# $1=期望秒数（0 表示不挂定时器）
schedule_timer_smart() {
  _want="$1"
  _now_ts=$(date +%s)

  # 若有因内核写冷却被推迟的落盘请求，优先在冷却到期瞬间唤醒落盘最终态
  if [ "${NODE_WRITE_DEFER_SEC:-0}" -gt 0 ]; then
    if [ "$_want" -eq 0 ] || [ "$NODE_WRITE_DEFER_SEC" -lt "$_want" ]; then
      _want="$NODE_WRITE_DEFER_SEC"
    fi
  fi

  # 若事件流挂了且到了重试时间，顺手拉起
  if [ "$FEEDER_ALIVE" = "0" ] && [ "$FEEDER_NEXT_RETRY_TS" -gt 0 ] && [ "$_now_ts" -ge "$FEEDER_NEXT_RETRY_TS" ]; then
    FEEDER_NEXT_RETRY_TS=0
    start_feeder
  fi

  # 若事件流等待退避重试，且当前有定时器需求（或处于降级态），确保不会错过重试点
  if [ "$FEEDER_ALIVE" = "0" ] && [ "$FEEDER_NEXT_RETRY_TS" -gt "$_now_ts" ]; then
    _rwait=$(( FEEDER_NEXT_RETRY_TS - _now_ts ))
    if [ "$_want" -eq 0 ] || [ "$_rwait" -lt "$_want" ]; then
      _want="$_rwait"
    fi
  fi

  if [ "$_want" -le 0 ]; then
    cancel_timer
  else
    [ "$_want" -lt 1 ] && _want=1
    _target_dl=$(( _now_ts + _want ))
    _slack=2
    [ "${NODE_WRITE_DEFER_SEC:-0}" -gt 0 ] && _slack=1
    # 若已有存活定时器且会在期望截止时间之前/附近触发，复用之，避免事件突发时反复 fork sleep
    if [ -n "$TIMER_PID" ] && [ -d "$PROC_ROOT/$TIMER_PID" ] && [ "$TIMER_DEADLINE" -gt "$_now_ts" ] && [ "$TIMER_DEADLINE" -le $(( _target_dl + _slack )) ]; then
      return 0
    fi
    arm_timer "$_want"
  fi
}

_reconcile_core() {
  NODE_WRITE_DEFER_SEC=0
  # 1. 退出哨兵：KSU 禁用或手动停止
  if [ -f "$MODULE_DIR/disable" ]; then
    stop_tile_bridge
    log_w "检测到模块 disable 标记，恢复充电并退出"
    exit 4
  fi
  if [ -f "$STOP_FLAG" ]; then
    log_i "检测到停止标记，退出守护进程"
    exit 4
  fi

  # 2. 补写 PID 文件（零 fork 检查）
  read_fast "$DAEMON_PID_FILE"
  [ "$RVAL" = "$SELF" ] || printf '%s\n' "$SELF" > "$DAEMON_PID_FILE" 2>/dev/null

  # 3. 安全重载配置、热切换模式偏好并加载应用名单（零 source、零 fork）
  load_config "$CONF_FILE" "precise"
  bind_hw_mode 1
  clamp_config_for_mode "$MODE"
  load_apps_fast

  # 4. 模块关闭 → 恢复充电并退出（退出码 4 告知看护不再拉起）
  if [ "$ENABLED" != "1" ]; then
    log_i "模块已关闭（ENABLED=0），恢复充电并退出"
    exit 4
  fi

  # 兼容模式 80% 硬件下限提示（仅在阈值变化时提示一次）
  if [ "$MODE" = "compat" ] && [ "$RAW_ENABLE_THRESHOLD" -lt 80 ]; then
    if [ "$LAST_WARN_FLOOR" != "$RAW_ENABLE_THRESHOLD" ]; then
      log_w "停止阈值 ${RAW_ENABLE_THRESHOLD}% 低于兼容模式硬件下限 80%，已按 80% 执行"
      LAST_WARN_FLOOR="$RAW_ENABLE_THRESHOLD"
    fi
  else
    LAST_WARN_FLOOR=""
  fi

  # 5. 读取电池实时状态
  read_battery
  if [ -z "$BAT_CAP" ]; then
    schedule_timer_smart 10
    return 0
  fi
  LAST_SEEN_CAP="$BAT_CAP"
  # 首次裁决同步初始插拔态，防止 logcat -T 1 回放旧事件产生误报插拔日志
  if [ -z "$LAST_PLUGGED" ]; then
    [ "$BAT_POWERED" = "0" ] && LAST_PLUGGED="0" || LAST_PLUGGED="1"
  fi

  # 6. 未插电 → 恢复充电、停前台监听、清除临时覆盖与滞回记忆、撤除定时器（零唤醒省电！）
  if [ "$BAT_POWERED" = "0" ]; then
    [ "$APP_FEEDER_ALIVE" = "1" ] && stop_app_feeder
    APP_FEEDER_FAILS=0
    APP_FEEDER_NEXT_RETRY_TS=0
    APP_RELOAD_CHECK=0
    clear_app_bypass
    read_override_fast; _ov="$OV_VAL"; _ov_ae="$OV_AUTO_EN"
    if [ "$_ov_ae" = "1" ]; then
      auto_disable_linked_master "拔出电源，已解除立即旁路并联动关闭旁路总开关"
    fi
    if [ "$_ov" != "auto" ]; then
      clear_override
    fi
    apply_resume "未接电源（电量 ${BAT_CAP}%）"
    LAST_EN=""
    LAST_DI=""
    HYST_BYPASS=""
    [ "$NODE_WRITE_DEFER_SEC" -eq 0 ] && LAST_SMART_CHG_TARGET=""
    VERIFY_LEFT=0
    if [ "$THERMAL_PAUSED" != "0" ]; then
      THERMAL_PAUSED=0
      set_thermal_state 0
    fi
    if [ "$FEEDER_HEALTHY" = "1" ]; then
      # 纯事件驱动：未插电立即撤除全部定时器！
      schedule_timer_smart 0
    else
      # 仅当 logd 损坏降级时才挂 120 秒兜底
      schedule_timer_smart 120
    fi
    [ "$_ov" != "auto" ] && log_i "拔出电源，已自动解除临时模式（$_ov）"
    if [ "$IDLE_STATE" != "unplugged" ]; then
      log_i "未接电源（电量 ${BAT_CAP}%），已恢复正常状态并进入零唤醒待机"
      IDLE_STATE="unplugged"
    fi
    return 0
  fi

  # 6.5 已插电：按需启停前台应用事件流 + 退场防抖到期结算
  if [ "$APP_BYPASS" = "1" ] && [ "$APP_COUNT" -gt 0 ]; then
    _now_app_ts=$(date +%s)
    if [ "$APP_BYPASS_ACTIVE" = "1" ] && ! app_in_list "$APP_BYPASS_PKG"; then
      clear_app_bypass "已从名单移除应用（$APP_BYPASS_PKG），退出应用旁路"
    fi
    if [ "$APP_FEEDER_ALIVE" = "0" ] && [ "$_now_app_ts" -ge "$APP_FEEDER_NEXT_RETRY_TS" ]; then
      start_app_feeder
      sync_foreground_app
      APP_RELOAD_CHECK=0
    elif [ "$APP_RELOAD_CHECK" = "1" ]; then
      APP_RELOAD_CHECK=0
      if [ "$APP_BYPASS_ACTIVE" != "1" ]; then
        sync_foreground_app
      fi
    fi
    if [ "$APP_BYPASS_ACTIVE" = "1" ] && [ "$APP_LEAVE_DEADLINE" -gt 0 ] && [ "$_now_app_ts" -ge "$APP_LEAVE_DEADLINE" ]; then
      if [ "$APP_BYPASS_BG" = "1" ] && get_bg_bypass_pkg; then
        APP_LEAVE_DEADLINE=0
        APP_BYPASS_SRC="bg"
        if [ "$APP_BYPASS_PKG" != "$BG_PKG" ]; then
          APP_BYPASS_PKG="$BG_PKG"
          set_app_state "$BG_PKG"
        fi
      else
        clear_app_bypass "已离开指定应用（$APP_BYPASS_PKG）超过 ${APP_EXIT_DELAY}s，恢复常规充电规则"
      fi
    fi
    # 后台/投屏保活模式（仅在已插电且用户开启 APP_BYPASS_BG=1 时）：
    #   · 若未激活，检测是否有白名单应用正在后台活跃(FGS/音乐/导航)或车机副屏投屏，自动切入旁路；
    #   · 若当前由后台/投屏保活维持（APP_BYPASS_SRC=bg），周期复核其活跃态（结束即恢复充电）；
    #   · 若用户关闭了 APP_BYPASS_BG 且当前靠后台保活维持，检查主屏前台，未命中则立即退出。
    if [ "$APP_BYPASS_BG" = "1" ]; then
      if [ "$APP_BYPASS_ACTIVE" != "1" ]; then
        sync_foreground_app
      elif [ "$APP_BYPASS_SRC" = "bg" ] && [ "$APP_LEAVE_DEADLINE" -eq 0 ]; then
        if get_bg_bypass_pkg; then
          if [ "$APP_BYPASS_PKG" != "$BG_PKG" ]; then
            APP_BYPASS_PKG="$BG_PKG"
            set_app_state "$BG_PKG"
          fi
        else
          clear_app_bypass "后台/投屏应用（$APP_BYPASS_PKG）已结束活跃运行，恢复常规充电规则"
        fi
      fi
    elif [ "$APP_BYPASS_ACTIVE" = "1" ] && [ "$APP_BYPASS_SRC" = "bg" ]; then
      if get_foreground_pkg && app_in_list "$FG_PKG"; then
        APP_BYPASS_SRC="fg"
        APP_BYPASS_PKG="$FG_PKG"
        set_app_state "$FG_PKG"
      else
        clear_app_bypass "已关闭后台/投屏保活，退出后台应用旁路"
      fi
    fi
  else
    [ "$APP_FEEDER_ALIVE" = "1" ] && stop_app_feeder
    APP_FEEDER_FAILS=0
    APP_FEEDER_NEXT_RETRY_TS=0
    APP_RELOAD_CHECK=0
    clear_app_bypass "已关闭指定应用自动旁路，恢复常规充电规则"
  fi

  # 7. 已插电：先处理临时覆盖（立即旁路 / 临时充满一次）
  read_override_fast; _ov="$OV_VAL"; _ov_ae="$OV_AUTO_EN"
  case "$_ov" in
    full)
      LAST_EN=""
      LAST_DI=""
      HYST_BYPASS=""
      VERIFY_LEFT=0
      if [ "$THERMAL_PAUSED" != "0" ]; then
        THERMAL_PAUSED=0
        set_thermal_state 0
      fi
      apply_resume "临时充满模式（电量 ${BAT_CAP}%）"
      if [ "$IDLE_STATE" != "override_full" ]; then
        log_i "进入临时充满模式（电量 ${BAT_CAP}%），拔出电源后自动恢复旁路规则"
        IDLE_STATE="override_full"
      fi
      # 市电供电，仅挂低频守卫
      schedule_timer_smart 180
      return 0
      ;;
    bypass:*)
      LAST_EN=""
      LAST_DI=""
      HYST_BYPASS=""
      _oc="${_ov#bypass:}"
      if [ "$BAT_CAP" -le "$LOW_BATT_SAFETY" ]; then
        if [ "$_ov_ae" = "1" ]; then
          auto_disable_linked_master "电量降至 ${BAT_CAP}%（≤${LOW_BATT_SAFETY}% 安全线），已解除立即旁路并联动关闭旁路总开关"
        fi
        clear_override
        log_w "电量降至 ${BAT_CAP}%（≤${LOW_BATT_SAFETY}% 安全线），自动取消临时旁路"
      else
        if [ "$IDLE_STATE" != "override_bypass" ]; then
          log_i "进入立即旁路模式（锁定电量 ${_oc}%），拔出电源后自动恢复"
          IDLE_STATE="override_bypass"
        fi
        if [ "$MODE" = "precise" ]; then
          # 若当前电量低于锁定位但未触发安全线，按较小者压住以维持停充
          _target="$_oc"
          [ "$BAT_CAP" -lt "$_target" ] && _target="$BAT_CAP"
          apply_pause "立即旁路（电量 ${BAT_CAP}%）" "$_target"
        elif [ "$BAT_CAP" -ge 80 ]; then
          apply_pause "立即旁路（电量 ${BAT_CAP}%）" 80
        else
          if [ "$_ov_ae" = "1" ]; then
            auto_disable_linked_master "兼容模式硬件下限 80%，当前 ${BAT_CAP}% 无法立即旁路，已联动关闭旁路总开关"
          fi
          clear_override
          log_w "兼容模式硬件下限 80%，当前 ${BAT_CAP}% 无法立即旁路，已退回自动模式"
        fi
        _w=180
        if [ "$VERIFY_LEFT" -gt 0 ]; then
          _now_ts=$(date +%s)
          _w=$(( VERIFY_AT - _now_ts ))
          [ "$_w" -lt 2 ] && _w=2
        fi
        schedule_timer_smart "$_w"
        return 0
      fi
      ;;
  esac

  # 7.5 指定应用自动旁路（插电打开名单内应用即刻旁路，无视定时窗口，带 ≤15% 低电安全线）
  if [ "$APP_BYPASS" = "1" ] && [ "$APP_BYPASS_ACTIVE" = "1" ]; then
    if [ "$BAT_CAP" -le "$LOW_BATT_SAFETY" ]; then
      clear_app_bypass "电量降至 ${BAT_CAP}%（≤${LOW_BATT_SAFETY}% 安全线），暂缓应用旁路以优先补电"
    elif [ "$MODE" = "precise" ] || [ "$BAT_CAP" -ge 80 ]; then
      IDLE_STATE="app_bypass"
      if [ "$MODE" = "precise" ]; then
        [ -z "$APP_LOCK_CAP" ] && is_uint "$BAT_CAP" && APP_LOCK_CAP="$BAT_CAP"
        _target="${APP_LOCK_CAP:-$BAT_CAP}"
        [ "$BAT_CAP" -lt "$_target" ] && _target="$BAT_CAP"
        apply_pause "应用旁路（$APP_BYPASS_PKG · ${BAT_CAP}%）" "$_target"
      else
        apply_pause "应用旁路（$APP_BYPASS_PKG · ${BAT_CAP}%）" 80
      fi
      _w=180
      [ "$APP_BYPASS_BG" = "1" ] && _w=30
      _now_ts=$(date +%s)
      if [ "$APP_LEAVE_DEADLINE" -gt 0 ]; then
        _lw=$(( APP_LEAVE_DEADLINE - _now_ts ))
        [ "$_lw" -lt 1 ] && _lw=1
        [ "$_lw" -lt "$_w" ] && _w="$_lw"
      fi
      if [ "$VERIFY_LEFT" -gt 0 ]; then
        _vw=$(( VERIFY_AT - _now_ts ))
        [ "$_vw" -lt 2 ] && _vw=2
        [ "$_vw" -lt "$_w" ] && _w="$_vw"
      fi
      schedule_timer_smart "$_w"
      return 0
    fi
  fi

  # 8. 定时窗口判断（半开区间 [START, END)）
  if [ "$SCHEDULE_ENABLED" = "1" ] && ! in_schedule "$SCHEDULE_START" "$SCHEDULE_END"; then
    apply_resume "定时窗口外（${SCHEDULE_START}~${SCHEDULE_END}）"
    LAST_EN=""
    LAST_DI=""
    HYST_BYPASS=""
    [ "$NODE_WRITE_DEFER_SEC" -eq 0 ] && LAST_SMART_CHG_TARGET=""
    VERIFY_LEFT=0
    if [ "$THERMAL_PAUSED" != "0" ]; then
      THERMAL_PAUSED=0
      set_thermal_state 0
    fi
    if [ "$IDLE_STATE" != "schedule" ]; then
      log_i "定时窗口外（${SCHEDULE_START}~${SCHEDULE_END}），已恢复充电，将于 ${SCHEDULE_START} 精确唤醒"
      IDLE_STATE="schedule"
    fi
    _until=$(secs_until_hhmm "$SCHEDULE_START")
    # 封顶 1 小时兜底（兼容 NTP 校时 / 时区变化）
    [ "$_until" -gt 3600 ] && _until=3600
    schedule_timer_smart "$_until"
    return 0
  fi

  # 进入正常插电控制态
  if [ "$IDLE_STATE" = "schedule" ]; then
    if [ "$SCHEDULE_ENABLED" = "1" ]; then
      log_i "进入定时旁路窗口（${SCHEDULE_START}~${SCHEDULE_END}），当前电量 ${BAT_CAP}%"
    else
      log_i "已关闭定时旁路，恢复全天规则（当前电量 ${BAT_CAP}%）"
    fi
  fi
  IDLE_STATE="active"

  # 9. 高温保护暂停充电（含滞回：TEMP_HIGH 触发，TEMP_LOW 解除）
  if [ "$TEMP_PROTECT" = "1" ] && is_int "$BAT_TEMP_DC"; then
    _hi_dc=$(( TEMP_HIGH * 10 ))
    _lo_dc=$(( TEMP_LOW * 10 ))
    if [ "$THERMAL_PAUSED" = "0" ] && [ "$BAT_TEMP_DC" -ge "$_hi_dc" ]; then
      if [ "$MODE" = "precise" ] || [ "$BAT_CAP" -ge 80 ]; then
        THERMAL_PAUSED=1
        set_thermal_state 1
        log_w "电池温度 $((BAT_TEMP_DC / 10)).$((BAT_TEMP_DC % 10))°C ≥ ${TEMP_HIGH}°C，触发高温保护暂停充电"
      fi
    elif [ "$THERMAL_PAUSED" = "1" ] && [ "$BAT_TEMP_DC" -le "$_lo_dc" ]; then
      THERMAL_PAUSED=0
      set_thermal_state 0
      LAST_EN=""
      HYST_BYPASS=""
      log_i "电池温度降至 $((BAT_TEMP_DC / 10)).$((BAT_TEMP_DC % 10))°C ≤ ${TEMP_LOW}°C，解除高温保护"
    fi
  elif [ "$THERMAL_PAUSED" != "0" ]; then
    THERMAL_PAUSED=0
    set_thermal_state 0
    LAST_EN=""
    HYST_BYPASS=""
  fi

  # 若处于高温保护态，直接维持停充并挂 45s 温度复查（温度降温不一定会触发电量变化事件）
  if [ "$THERMAL_PAUSED" = "1" ]; then
    apply_pause "高温保护（${BAT_CAP}% / $((BAT_TEMP_DC / 10)).$((BAT_TEMP_DC % 10))°C）" "$BAT_CAP"
    _wait=45
    if [ "$VERIFY_LEFT" -gt 0 ]; then
      _vwait=$(( VERIFY_AT - $(date +%s) ))
      [ "$_vwait" -lt 2 ] && _vwait=2
      [ "$_vwait" -lt "$_wait" ] && _wait="$_vwait"
    fi
    if [ "$SCHEDULE_ENABLED" = "1" ]; then
      _to_end=$(secs_until_hhmm "$SCHEDULE_END")
      [ "$_to_end" -lt "$_wait" ] && _wait="$_to_end"
    fi
    schedule_timer_smart "$_wait"
    return 0
  fi

  # 10. 正常双向阈值裁决（维护逻辑滞回态 HYST_BYPASS，防止厂商 HAL 静默清零节点时提前恢复充电）
  _en="$EFF_ENABLE_THRESHOLD"
  _di="$EFF_DISABLE_THRESHOLD"
  if [ "$_en" != "$LAST_EN" ] || [ "$_di" != "$LAST_DI" ] || [ -z "$HYST_BYPASS" ]; then
    if [ "$BAT_CAP" -ge "$_en" ]; then
      _want_bypass=1
    else
      _want_bypass=0
    fi
    LAST_EN="$_en"
    LAST_DI="$_di"
  elif [ "$BAT_CAP" -ge "$_en" ]; then
    _want_bypass=1
  elif [ "$BAT_CAP" -le "$_di" ]; then
    _want_bypass=0
  else
    _want_bypass="$HYST_BYPASS"
  fi
  HYST_BYPASS="$_want_bypass"

  if [ "$_want_bypass" = "1" ]; then
    apply_pause "电量 ${BAT_CAP}%（停止阈值 ${_en}%）" "$_en"
  else
    apply_resume "电量 ${BAT_CAP}%（停止 ${_en}% / 恢复 ${_di}%）"
  fi

  # 11. 挂市电安全守卫定时器（绝不构成未插电轮询；事件流健康时温度/电量均由事件直驱，统一 180s 低频守卫）
  _now_ts=$(date +%s)
  if [ "$VERIFY_LEFT" -gt 0 ]; then
    _wait=$(( VERIFY_AT - _now_ts ))
    [ "$_wait" -lt 2 ] && _wait=2
  elif [ "$FEEDER_HEALTHY" = "0" ]; then
    # 降级兜底：快充临近阈值自动提速，避免过冲
    _gap=$(( _en - BAT_CAP ))
    if [ "$_want_bypass" = "1" ]; then
      _wait=60
    elif [ "$_gap" -gt 0 ] && [ "$_gap" -le 3 ]; then
      _wait=5
    else
      _wait=20
    fi
  else
    _wait=180
    if [ "$APP_BYPASS" = "1" ] && [ "$APP_BYPASS_BG" = "1" ] && [ "$APP_COUNT" -gt 0 ]; then
      _wait=30
    fi
  fi

  # 不越过定时结束边界
  if [ "$SCHEDULE_ENABLED" = "1" ]; then
    _to_end=$(secs_until_hhmm "$SCHEDULE_END")
    [ "$_to_end" -lt "$_wait" ] && _wait="$_to_end"
  fi

  schedule_timer_smart "$_wait"
}

reconcile() {
  _reconcile_core
  _rc=$?
  # 若安装了伴生壳且哨兵未启动（如重启解锁后或临时 Root 刚激活），自动零开销拉起
  if [ -z "$SYS_ROOT" ] && [ -d "$TILE_APP_DIR" ] && ! tile_bridge_pid_fast; then
    _ce=$(getprop sys.user.0.ce_available 2>/dev/null)
    if [ "$_ce" = "true" ] || [ -z "$_ce" ]; then
      start_tile_bridge
    fi
  fi
  sync_tile_state_fast
  return "$_rc"
}

# ---------- 5. 启动事件流并进入零轮询主循环 ----------
set_engine_state "event"
set_thermal_state 0
log_i "守护进程启动（PID=$SELF，事件驱动零轮询引擎）"
start_feeder || log_w "未找到可用 logcat，已切换自动兜底模式"
reconcile

while IFS= read -r _evt <&3; do
  case "$_evt" in
    EVT:STOP)
      log_i "收到停止指令，正在优雅退出"
      exit 4
      ;;

    EVT:RELOAD|EVT:WAKE)
      APP_RELOAD_CHECK=1
      reconcile
      ;;

    EVT:TIMER:*)
      _tgen="${_evt#EVT:TIMER:}"
      [ "$_tgen" != "$TIMER_GEN" ] && continue
      wait "$TIMER_PID" 2>/dev/null
      TIMER_PID=""
      TIMER_DEADLINE=0
      rm -f "$TIMER_PID_FILE" 2>/dev/null
      reconcile
      ;;

    EVT:FEEDER_EXIT:*)
      [ "$STOPPING" = "1" ] && break
      FEEDER_ALIVE=0
      FEEDER_PID=""
      rm -f "$FEEDER_PID_FILE" 2>/dev/null
      _now_ts=$(date +%s)
      _dur=$(( _now_ts - FEEDER_START_TS ))
      if [ "$_dur" -lt 5 ]; then
        FEEDER_FAILS=$((FEEDER_FAILS + 1))
        if [ "$FEEDER_FAILS" -eq 1 ] && [ "$LOGCAT_TS_MODE" = "0" ]; then
          # 兼容极少数不支持 -T 1 的旧版 logcat，切回时间戳格式再试
          LOGCAT_TS_MODE=1
          FEEDER_NEXT_RETRY_TS=$(( _now_ts + 2 ))
        elif [ "$FEEDER_FAILS" -ge 3 ]; then
          if [ "$FEEDER_HEALTHY" != "0" ]; then
            FEEDER_HEALTHY=0
            set_engine_state "degraded"
            log_w "事件流连续异常（logd 可能被关闭），已切入自动兜底模式"
          fi
          _bk=$(( FEEDER_FAILS * 30 ))
          [ "$_bk" -gt 300 ] && _bk=300
          FEEDER_NEXT_RETRY_TS=$(( _now_ts + _bk ))
        else
          FEEDER_NEXT_RETRY_TS=$(( _now_ts + 5 ))
        fi
      else
        FEEDER_FAILS=0
        FEEDER_NEXT_RETRY_TS=$(( _now_ts + 2 ))
      fi
      reconcile
      ;;

    EVT:APP_FEEDER_EXIT:*)
      [ "$STOPPING" = "1" ] && break
      _af_rest="${_evt#EVT:APP_FEEDER_EXIT:}"
      _af_gen="${_af_rest%%:*}"
      [ "$_af_gen" != "$APP_FEEDER_GEN" ] && continue
      APP_FEEDER_ALIVE=0
      APP_FEEDER_PID=""
      rm -f "$APP_FEEDER_PID_FILE" 2>/dev/null
      _now_ts=$(date +%s)
      _dur=$(( _now_ts - APP_FEEDER_START_TS ))
      if [ "$_dur" -lt 5 ]; then
        APP_FEEDER_FAILS=$((APP_FEEDER_FAILS + 1))
        _abk=$(( APP_FEEDER_FAILS * 15 ))
        [ "$_abk" -gt 120 ] && _abk=120
        APP_FEEDER_NEXT_RETRY_TS=$(( _now_ts + _abk ))
      else
        APP_FEEDER_FAILS=0
        APP_FEEDER_NEXT_RETRY_TS=$(( _now_ts + 3 ))
      fi
      ;;

    *wm_set_resumed_activity:*|*wm_resume_activity:*|*am_resume_activity:*)
      [ "$IDLE_STATE" = "unplugged" ] && continue
      [ "$APP_BYPASS" = "1" ] && [ "$APP_COUNT" -gt 0 ] || continue
      extract_pkg_from_event "$_evt" || continue
      if app_in_list "$EVT_PKG"; then
        APP_LEAVE_DEADLINE=0
        APP_BYPASS_SRC="fg"
        if [ "$APP_BYPASS_ACTIVE" != "1" ] || [ "$APP_BYPASS_PKG" != "$EVT_PKG" ]; then
          APP_BYPASS_ACTIVE=1
          APP_BYPASS_PKG="$EVT_PKG"
          APP_LOCK_CAP=""
          set_app_state "$EVT_PKG"
          log_i "事件：打开指定应用（$EVT_PKG），立即触发旁路"
          reconcile
        fi
      elif [ "$APP_BYPASS_ACTIVE" = "1" ]; then
        if [ "$APP_EXIT_DELAY" -le 0 ]; then
          if [ "$APP_BYPASS_BG" = "1" ] && get_bg_bypass_pkg; then
            APP_LEAVE_DEADLINE=0
            APP_BYPASS_SRC="bg"
            if [ "$APP_BYPASS_PKG" != "$BG_PKG" ]; then
              APP_BYPASS_PKG="$BG_PKG"
              set_app_state "$BG_PKG"
            fi
          else
            clear_app_bypass "事件：切换至 $EVT_PKG，退出应用旁路"
            reconcile
          fi
        elif [ "$APP_LEAVE_DEADLINE" -eq 0 ]; then
          APP_LEAVE_DEADLINE=$(( $(date +%s) + APP_EXIT_DELAY ))
          schedule_timer_smart "$APP_EXIT_DELAY"
        fi
      fi
      ;;

    *screen_toggled:*)
      [ "$IDLE_STATE" = "unplugged" ] && continue
      [ "$APP_BYPASS" = "1" ] && [ "$APP_COUNT" -gt 0 ] || continue
      _st_val="${_evt#*screen_toggled:}"
      _st_val="${_st_val#"${_st_val%%[! 	]*}"}"
      case "$_st_val" in
        0*)
          if [ "$APP_BYPASS_ACTIVE" = "1" ]; then
            if [ "$APP_BYPASS_BG" = "1" ] && get_bg_bypass_pkg; then
              APP_LEAVE_DEADLINE=0
              APP_BYPASS_SRC="bg"
              if [ "$APP_BYPASS_PKG" != "$BG_PKG" ]; then
                APP_BYPASS_PKG="$BG_PKG"
                set_app_state "$BG_PKG"
              fi
              log_i "事件：屏幕关闭，检测到后台/投屏应用（$APP_BYPASS_PKG）仍在活跃运行，继续保持旁路"
            else
              clear_app_bypass "事件：屏幕关闭，暂停应用旁路并恢复常规充电规则"
              reconcile
            fi
          fi
          ;;
        1*)
          if [ "$APP_BYPASS_ACTIVE" != "1" ] && sync_foreground_app; then
            reconcile
          fi
          ;;
      esac
      ;;

    *battery_level:*)
      if [ "$FEEDER_HEALTHY" != "1" ]; then
        FEEDER_HEALTHY=1
        FEEDER_FAILS=0
        set_engine_state "event"
        log_i "事件流已恢复，切回零轮询事件驱动模式"
      fi
      # 未插电时电池掉电 1% 完全无需处理：0 fork、0 sysfs 读取直接继续阻塞！
      [ "$IDLE_STATE" = "unplugged" ] && continue
      # 提取电量与温度：[80,4250,315]（第 3 字段为 0.1°C 电池温度，零 fork 过滤电压微变抖动）
      _rest="${_evt#*battery_level:}"
      _rest="${_rest#*[}"
      _lvl="${_rest%%,*}"
      _tmp_part="${_rest##*,}"
      _tmp_dc="${_tmp_part%]*}"
      if is_uint "$_lvl" && [ "$_lvl" = "$LAST_SEEN_CAP" ] && [ "$VERIFY_LEFT" = "0" ]; then
        if [ "$TEMP_PROTECT" != "1" ]; then
          continue
        elif is_int "$_tmp_dc"; then
          if [ "$THERMAL_PAUSED" = "0" ] && [ "$_tmp_dc" -lt $(( TEMP_HIGH * 10 )) ]; then
            continue
          elif [ "$THERMAL_PAUSED" = "1" ] && [ "$_tmp_dc" -gt $(( TEMP_LOW * 10 )) ]; then
            continue
          fi
        fi
      fi
      reconcile
      ;;

    *battery_status:*)
      if [ "$FEEDER_HEALTHY" != "1" ]; then
        FEEDER_HEALTHY=1
        FEEDER_FAILS=0
        set_engine_state "event"
        log_i "事件流已恢复，切回零轮询事件驱动模式"
      fi
      # 解析 [status,health,present,plugged,tech]
      _rest="${_evt#*battery_status:}"
      _rest="${_rest#*[}"
      _rest="${_rest#*,}"   # skip status
      _rest="${_rest#*,}"   # skip health
      _rest="${_rest#*,}"   # skip present
      _pl="${_rest%%,*}"
      # 未插电且仍未插电 → 直接忽略 status 抖动
      if [ "$IDLE_STATE" = "unplugged" ] && [ "$_pl" = "0" ]; then
        continue
      fi
      if is_uint "$_pl" && [ "$_pl" != "$LAST_PLUGGED" ]; then
        if [ -n "$LAST_PLUGGED" ]; then
          case "$_pl" in
            0) log_i "事件：检测到拔出电源" ;;
            1) log_i "事件：检测到接入 AC 电源" ;;
            2) log_i "事件：检测到接入 USB 电源" ;;
            4) log_i "事件：检测到接入无线电源" ;;
            *) log_i "事件：电源状态变化（plugged=$_pl）" ;;
          esac
        fi
        LAST_PLUGGED="$_pl"
      fi
      reconcile
      ;;
  esac
done
