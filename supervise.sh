#!/system/bin/sh
# supervise.sh —— 看护进程：守护进程 / 插拔监听 双双保活
#
# 为什么需要它：守护进程是 while 死循环，但仍可能被内核 OOM 杀掉、或遇到意外信号
# 退出；监听器 watch.sh 同样可能挂掉。看护每 5 秒巡检一次，谁没了就把谁拉起来。
#
# 退出条件（都不再重启）：
#   1. 模块被 KernelSU 禁用（$MODDIR/disable 存在）
#   2. 用户手动 stop（$MODDIR/.stop 存在，由 webui.sh stop 写入、start 清除）
#   3. 守护进程连续多次返回退出码 3（本机型没有充电控制节点，重启无意义）
#
# 退出码约定（auto_bypass.sh）：
#   3 = 没找到控制节点（致命，不再重启）
#   其它 = 被信号结束 / 正常退出，按「异常」处理并退避重启
#   注意：mksh 下被 TERM/INT 结束的脚本退出码是 1，所以不能用 1 当致命标记。

MODDIR=${0%/*}
# 路径安全：$0 异常（相对调用 / 根路径 / 空）时 MODDIR 可能被推导成 "" 或 "/"，
# 后续 rm -rf "$MODDIR/..." 会落到根目录下。异常一律回退标准模块路径。
case "$MODDIR" in
  ""|/) MODDIR=/data/adb/modules/bypass_charger ;;
  */bypass_charger) ;;
  *) [ -d "$MODDIR" ] || MODDIR=/data/adb/modules/bypass_charger ;;
esac
LOCK="$MODDIR/.supervise.lock"
LOG="$MODDIR/bypass.log"
WATCH_LOCK="/data/adb/bypass_charger/.watch.lock"
DPID=""

# kill_tree / sweep_logcat 等公共函数（与守护进程、WebUI、卸载共用）
. "$MODDIR/common.sh"

slog() {
  echo "$(date '+%m-%d %H:%M:%S') [W] 看护($$)：$*" >> "$LOG" 2>/dev/null
}

# 监听器是否活着（认锁里的 pid + cmdline，防 pid 复用）
watch_alive() {
  _w=""
  [ -f "$WATCH_LOCK/pid" ] && { _w=""; read -r _w 2>/dev/null < "$WATCH_LOCK/pid"; }
  case "$_w" in ''|*[!0-9]*) return 1 ;; esac
  [ -r "/proc/$_w/cmdline" ] || return 1
  case "$(tr '\0' ' ' 2>/dev/null < "/proc/$_w/cmdline")" in
    *watch.sh*) return 0 ;;
  esac
  return 1
}

# 停掉监听器：按锁文件 pid 认，再兜底清锁目录与孤儿 logcat
kill_watch() {
  if watch_alive; then
    _w=""; read -r _w 2>/dev/null < "$WATCH_LOCK/pid"
    kill_tree "$_w"
  fi
  rm -rf "$WATCH_LOCK" 2>/dev/null
  sweep_logcat
}

# 停守护：先 TERM 让它走 cleanup（恢复充电），超时才 -9
kill_daemon() {
  # 看护可能是重启后“接管”已有守护（此时 DPID 为空）；退出时必须用 daemon_pid()
  # 把它找出来一起停掉，否则 disable/stop 后它仍会在后台控制节点。
  [ -z "$DPID" ] && DPID=$(daemon_pid)
  [ -z "$DPID" ] && return 0
  kill "$DPID" 2>/dev/null
  _i=0
  while [ -d "/proc/$DPID" ] && [ "$_i" -lt 15 ]; do
    sleep 0.2; _i=$((_i + 1))
  done
  [ -d "/proc/$DPID" ] && kill_tree "$DPID"
  wait "$DPID" 2>/dev/null
  DPID=""
}

# 看护退出前兜底恢复充电节点：
# 守护在 nap 中时 mksh 会延迟处理 TERM，3 秒后整树 -9 就来不及执行它的 cleanup；
# 接管态或异常退出也可能留下 smart_night=1 / soc_limit<100。
restore_nodes() {
  _nd=""
  if [ -f "$MODDIR/node.path" ]; then
    _nd=""; read -r _nd 2>/dev/null < "$MODDIR/node.path"
    { [ -n "$_nd" ] && [ -e "$_nd" ] && node_path_ok "$_nd"; } || _nd=""
  fi
  [ -z "$_nd" ] && _nd=$(find_control_node)
  [ -n "$_nd" ] || return 0
  write_node "$_nd" 0
  _soc="${_nd%/*}/soc_limit"
  [ -e "$_soc" ] && write_node "$_soc" 100
}

cleanup() {
  kill_daemon
  kill_watch
  restore_nodes
  rm -rf "$LOCK" 2>/dev/null
}

# 单实例：mkdir 原子锁 + /proc cmdline 校验（光看 pid 会被复用骗到）
if ! mkdir "$LOCK" 2>/dev/null; then
  _op=""; read -r _op 2>/dev/null < "$LOCK/pid"
  if [ -n "$_op" ] && [ -r "/proc/$_op/cmdline" ]; then
    case "$(tr '\0' ' ' 2>/dev/null < "/proc/$_op/cmdline")" in
      *supervise.sh*) exit 0 ;;
    esac
  fi
  rm -rf "$LOCK" 2>/dev/null
  mkdir "$LOCK" 2>/dev/null || exit 0
fi
echo $$ > "$LOCK/pid" 2>/dev/null
trap cleanup EXIT

FAST=0          # 连续「秒退」次数，用来做退避，避免看护把电池烧在这上面
NODE_FAIL=0     # 连续「找不到控制节点」次数，认定不支持前不轻易放弃
NAP=0           # 本次重启前要等的秒数
T0=0
ADOPTED=""      # 已在监控的外部守护 PID，避免重复记录接管日志

while :; do
  # 被禁用 / 手动停止 → 看护退出，不再拉起
  [ -f "$MODDIR/disable" ] && break
  [ -f "$MODDIR/.stop" ] && break

  # ---------- 插拔监听：没了就拉起 ----------
  if ! watch_alive; then
    rm -rf "$WATCH_LOCK" 2>/dev/null
    sweep_logcat
    sh "$MODDIR/watch.sh" >/dev/null 2>&1 &
    sleep 1
  fi

  # ---------- 守护进程：没了就按退避策略重启 ----------
  if [ -n "$DPID" ] && [ -d "/proc/$DPID" ]; then
    sleep 5
    continue
  fi

  if [ -n "$DPID" ]; then
    # 上一轮拉起的守护已经退出，先收尸并判断退出原因
    wait "$DPID" 2>/dev/null
    RC=$?
    DUR=$(( $(date +%s) - T0 ))
    DPID=""

    # 退出码 4 = 模块被关闭（ENABLED=0）。看护也退出，不再拉起任何进程。
    if [ "$RC" = "4" ]; then
      slog "模块已关闭（ENABLED=0），看护退出"
      break
    fi

    if [ "$RC" = "3" ]; then
      # 找不到控制节点：可能只是 sysfs 节点被系统重建的瞬时窗口（实测遇到过），
      # 连续 5 次才认定本机型不支持。
      NODE_FAIL=$((NODE_FAIL + 1))
      if [ "$NODE_FAIL" -ge 5 ]; then
        slog "连续 ${NODE_FAIL} 次未找到充电控制节点，认定本机型不支持，停止自动重启"
        break
      fi
      slog "未找到充电控制节点（第 ${NODE_FAIL} 次），10 秒后重试"
      NAP=10
    else
      # 正常被停止（stop/disable）时循环开头就会 break，走到这里基本是异常退出。
      # 跑够 30 秒才算「正常运行后崩溃」（如被 OOM 杀）→ 立即拉起；
      # 短命反复退出 → 逐步退避，避免 3 秒一次的空转把电烧掉。
      if [ "$DUR" -ge 30 ]; then
        FAST=0
        NAP=0
      else
        FAST=$((FAST + 1))
        NAP=3
        [ "$FAST" -gt 3 ] && NAP=$((FAST * 5))
        [ "$NAP" -gt 60 ] && NAP=60
      fi
      [ "$FAST" -ge 3 ] && slog "守护进程 ${DUR} 秒内退出（rc=$RC），${NAP} 秒后重启"
    fi
  fi

  # 看护自身可能被重启而守护仍活着；锁里也可能已有一个真实守护。
  # 此时直接转为监控，不能反复启动新实例——新实例会因单实例锁 rc=0 退出，
  # 旧实现于是每分钟刷一次「2 秒内退出」，形成持续重启循环。
  if [ -z "$DPID" ]; then
    _existing=$(daemon_pid)
    if [ -n "$_existing" ]; then
      if [ "$ADOPTED" != "$_existing" ]; then
        slog "发现已有守护进程 PID=$_existing，转为监控，不再重复拉起"
        ADOPTED=$_existing
      fi
      sleep 5
      continue
    fi
    ADOPTED=""
  fi

  [ "$NAP" -gt 0 ] && sleep "$NAP"
  NAP=0
  T0=$(date +%s)
  sh "$MODDIR/auto_bypass.sh" >/dev/null 2>&1 &
  DPID=$!
  sleep 2
done
