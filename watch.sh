#!/system/bin/sh
# watch.sh —— 充电插拔监听器（事件唤醒）
#
# 纯 shell 无法监听 sysfs 变化（不支持 inotify），唯一的"真事件源"是
# Android 的 events 缓冲：
#   battery_status: [status, health, present, plugged, technology]
#      plugged: 1=AC 2=USB 4=无线 0=未插
# 只在 plugged 变化时叫醒守护，status 的抖动不管。
#
# 叫醒方式：直接杀掉守护 nap 里的 sleep 子进程，wait 立刻返回、守护马上跑一轮
# （mksh 在 wait 子进程时用 sigsuspend，发信号会被屏蔽，故不靠信号）。
# 只杀 cmdline 含 sleep 的子进程：守护写节点时也会 fork 子 shell，
# 误杀正在写 soc_limit 的子 shell 可能写一半，风险很大。

MODDIR=${0%/*}
# 路径安全：$0 异常时 MODDIR 可能为 "" 或 "/"，rm -rf "$MODDIR/..." 会落到根目录。
case "$MODDIR" in
  ""|/) MODDIR=/data/adb/modules/bypass_charger ;;
  */bypass_charger) ;;
  *) [ -d "$MODDIR" ] || MODDIR=/data/adb/modules/bypass_charger ;;
esac
DATA_DIR=${DATA_DIR_OVERRIDE:-/data/adb/bypass_charger}
# DATA_DIR_OVERRIDE 是环境变量，可被外部注入；为空或 / 时 rm -rf "$DATA_DIR/.watch.lock"
# 会落到根目录，回退标准数据目录。
case "$DATA_DIR" in ""|/) DATA_DIR=/data/adb/bypass_charger ;; esac
LASTFILE="$DATA_DIR/.plugged"
LOCK="$DATA_DIR/.watch.lock"

# 公共函数：daemon_pid（找守护进程 pid，pid 文件被误删时用单实例锁兜底）
. "$MODDIR/common.sh"

mkdir -p "$DATA_DIR" 2>/dev/null

# 单实例：mkdir 原子锁 + /proc cmdline 校验（防 pid 复用）
if ! mkdir "$LOCK" 2>/dev/null; then
  _op=""; read -r _op 2>/dev/null < "$LOCK/pid"
  if [ -n "$_op" ] && [ -r "/proc/$_op/cmdline" ]; then
    case "$(tr '\0' ' ' 2>/dev/null < "/proc/$_op/cmdline")" in
      *watch.sh*) exit 0 ;;
    esac
  fi
  rm -rf "$LOCK" 2>/dev/null
  mkdir "$LOCK" 2>/dev/null || exit 0
fi
echo $$ > "$LOCK/pid" 2>/dev/null
trap 'rm -rf "$LOCK" 2>/dev/null' EXIT

wake_daemon() {
  _p=$(daemon_pid) || return 0
  # 杀掉 nap 里那个 sleep，wait 立刻返回
  for _c in $(pgrep -P "$_p" 2>/dev/null); do
    case "$(tr '\0' ' ' 2>/dev/null < "/proc/$_c/cmdline")" in
      *sleep*) kill "$_c" 2>/dev/null ;;
    esac
  done
}

while :; do
  # 被禁用 / 手动停止 → 退出
  [ -f "$MODDIR/disable" ] && break
  [ -f "$MODDIR/.stop" ] && break

  TS=$(date '+%m-%d %H:%M:%S.000')
  logcat -b events -s battery_status:I -T "$TS" 2>/dev/null | while IFS= read -r line; do
    case "$line" in *battery_status:*) ;; *) continue ;; esac
    # 剥掉 'battery_status: [' 之后，剩下 "3,2,1,0,Li-poly]"
    rest=${line#*battery_status:}
    rest=${rest#*[}
    rest=${rest#*,}    # status
    rest=${rest#*,}    # health
    rest=${rest#*,}    # present
    pl=${rest%%,*}     # plugged
    case "$pl" in ''|*[!0-9]*) continue ;; esac

    last=""; read -r last 2>/dev/null < "$LASTFILE"
    [ "$pl" = "$last" ] && continue
    echo "$pl" > "$LASTFILE" 2>/dev/null
    wake_daemon
  done
  # logcat 退出（重启 / buffer 重置）就重来
  sleep 5
done
