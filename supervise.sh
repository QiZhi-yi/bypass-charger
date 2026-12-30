#!/system/bin/sh
# ============================================================
# supervise.sh —— 零轮询进程看护
#
# 对比旧版每 5 秒醒一次（每天 17,280 次无效唤醒）的轮询看护：
#   新版将看护对象收敛为单个统一守护 bypassd.sh，
#   直接阻塞在内核 wait() 上——守护存活期间 0 CPU、0 唤醒！
#   守护意外崩溃（如被 OOM 杀）瞬间被 wait 感知并按退避策略拉起。
#
# 退出码语义（来自 bypassd.sh）：
#   3 = 找不到控制节点（瞬时重建重试 5 次后放弃）
#   4 = 主动停止 / ENABLED=0 / 模块被禁用（看护同步退出，不再拉起）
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

# 立即脱离宿主应用（管理器/WebUI）的 cgroup，防止退后台被系统墓碑/冻结器连带冻死
escape_cgroup "$$"
ensure_dirs

# ---------- 单实例原子锁 ----------
if ! mkdir "$SUPERVISE_LOCK" 2>/dev/null; then
  _op=$(read_line "$SUPERVISE_LOCK/pid")
  if pid_is_supervisor "$_op"; then
    exit 0
  fi
  rm -rf "$SUPERVISE_LOCK" 2>/dev/null
  mkdir "$SUPERVISE_LOCK" 2>/dev/null || exit 0
fi
printf '%s\n' "$$" > "$SUPERVISE_LOCK/pid" 2>/dev/null

DPID=""

cleanup() {
  if [ -n "$DPID" ] && [ -d "$PROC_ROOT/$DPID" ] && pid_is_daemon "$DPID"; then
    send_event "EVT:STOP" 2>/dev/null
    _i=0
    while [ -d "$PROC_ROOT/$DPID" ] && [ "$_i" -lt 10 ]; do
      sleep 0.05; _i=$((_i + 1))
    done
    if [ -d "$PROC_ROOT/$DPID" ] && pid_is_daemon "$DPID"; then
      kill "$DPID" 2>/dev/null
      _i=0
      while [ -d "$PROC_ROOT/$DPID" ] && [ "$_i" -lt 15 ]; do
        sleep 0.1; _i=$((_i + 1))
      done
    fi
    [ -d "$PROC_ROOT/$DPID" ] && pid_is_daemon "$DPID" && kill_tree "$DPID"
  fi
  cleanup_daemon_children
  restore_nodes
  _sp=$(read_line "$SUPERVISE_LOCK/pid")
  [ "$_sp" = "$$" ] && rm -rf "$SUPERVISE_LOCK" 2>/dev/null
}

trap cleanup EXIT
trap 'exit 0' INT TERM

FAST=0
NODE_FAIL=0

while :; do
  [ -f "$MODULE_DIR/disable" ] && break
  [ -f "$STOP_FLAG" ] && break

  # 若已有外部守护在运行（极端场景：看护单独被杀后重拉），先让其优雅交接，
  # 由本看护重新作为父进程拉起以恢复零轮询 wait() 监控。
  _existing=$(daemon_pid 2>/dev/null)
  if [ -n "$_existing" ]; then
    log_i "看护：接管已有守护进程 PID=$_existing"
    send_event "EVT:STOP" 2>/dev/null
    _i=0
    while [ -d "$PROC_ROOT/$_existing" ] && [ "$_i" -lt 20 ]; do
      sleep 0.1; _i=$((_i + 1))
    done
    if [ -d "$PROC_ROOT/$_existing" ] && pid_is_daemon "$_existing"; then
      kill "$_existing" 2>/dev/null
      sleep 0.5
      [ -d "$PROC_ROOT/$_existing" ] && pid_is_daemon "$_existing" && kill_tree "$_existing"
    fi
    cleanup_daemon_children
  fi

  T0=$(date +%s)
  sh "$MODULE_DIR/bypassd.sh" </dev/null >/dev/null 2>&1 &
  DPID=$!
  # 零轮询核心：静默阻塞在内核 wait，守护正常运行期间完全零唤醒！
  wait "$DPID" 2>/dev/null
  RC=$?
  DPID=""
  DUR=$(( $(date +%s) - T0 ))

  # 退出后立刻复核停止/禁用哨兵
  [ -f "$MODULE_DIR/disable" ] && break
  [ -f "$STOP_FLAG" ] && break

  # 退出码 4 = 主动关闭 / 禁用
  if [ "$RC" = "4" ]; then
    break
  fi

  # 退出码 3 = 找不到控制节点
  if [ "$RC" = "3" ]; then
    NODE_FAIL=$((NODE_FAIL + 1))
    if [ "$NODE_FAIL" -ge 5 ]; then
      log_e "看护：连续 ${NODE_FAIL} 次未找到控制节点，判定本机型不支持，停止重启"
      break
    fi
    log_w "看护：未找到控制节点（第 ${NODE_FAIL}/5 次），10 秒后重试"
    sleep 10
    continue
  fi

  # 意外退出（如 OOM kill -9）：先清理孤儿再按退避策略重启
  cleanup_daemon_children
  if [ "$DUR" -ge 30 ]; then
    FAST=0
    NAP=1
    log_w "看护：守护进程意外退出（运行 ${DUR}s，rc=$RC），1 秒后自愈重启"
  else
    FAST=$((FAST + 1))
    case "$FAST" in
      1) NAP=3 ;;
      2) NAP=10 ;;
      3) NAP=20 ;;
      4) NAP=30 ;;
      *) NAP=60 ;;
    esac
    log_w "看护：守护进程短时退出（${DUR}s，rc=$RC，连续 ${FAST} 次），${NAP} 秒后重启"
  fi
  sleep "$NAP"
done
