#!/system/bin/sh
# ============================================================
# 卸载清理：还原充电节点原始值/权限，删除配置与运行数据
# ============================================================

# 管理器用绝对路径调用；兼容手工相对路径调用的情况
case "$0" in
  */*) MODDIR=${0%/*} ;;
  *)   MODDIR=/data/adb/modules/bypass_charger ;;
esac
# 路径安全：$0 异常时 MODDIR 可能为 "" 或 "/"，rm -rf "$MODDIR/..." 会落到根目录。
case "$MODDIR" in
  ""|/) MODDIR=/data/adb/modules/bypass_charger ;;
  */bypass_charger) ;;
  *) [ -d "$MODDIR" ] || MODDIR=/data/adb/modules/bypass_charger ;;
esac
MODULE_DIR="$MODDIR"
# 充电控制节点写操作的串行化锁（与守护进程共用，杜绝并发写死锁）
. "$MODDIR/common.sh"
DATA=/data/adb/bypass_charger
ORIG_ENV="$DATA/orig.env"

# 0. 先停看护与监听器（-9 立即生效，避免它们再把守护拉起）
#    注意要杀整棵进程树：watch.sh 是 logcat 管道的父进程，只杀主进程会留下孤儿。
#    kill_tree / sweep_logcat 定义在 common.sh（上面已 source）
: > "$MODDIR/.stop" 2>/dev/null
SLOCK="$MODDIR/.supervise.lock"
if [ -f "$SLOCK/pid" ]; then
  SPID=""; read -r SPID 2>/dev/null < "$SLOCK/pid"
  # 锁内 pid 可能残留并被系统复用：只杀 cmdline 确为看护进程的树
  kill_tree_if "$SPID" "*supervise.sh*"
fi
WLOCK="$DATA/.watch.lock"
if [ -f "$WLOCK/pid" ]; then
  WPID=""; read -r WPID 2>/dev/null < "$WLOCK/pid"
  kill_tree_if "$WPID" "*watch.sh*"
fi
rm -rf "$SLOCK" "$WLOCK" 2>/dev/null
sweep_logcat

# 1. 停止守护进程并确认真的退出，否则它会继续写节点、把下面的还原值覆盖回去
#    用 daemon_pid()：daemon.pid 与 .lock/pid 双来源 + /proc cmdline 校验，
#    既能在 daemon.pid 丢失时兜底，也能避免残留 PID 被系统复用后误杀无关进程。
DPID=$(daemon_pid)
if [ -n "$DPID" ]; then
  kill "$DPID" 2>/dev/null
  i=0
  while [ -d "/proc/$DPID" ] && [ "$i" -lt 15 ]; do
    sleep 0.2; i=$((i + 1))
  done
  # TERM 后仍存活（nap 中信号被延迟）→ 再次确认 cmdline 后整树强杀
  if [ -d "/proc/$DPID" ] && pid_is_daemon "$DPID"; then
    kill_tree "$DPID"
  fi
  sleep 0.5
fi

# 2. 还原节点原始值 + 原始权限
if [ -f "$ORIG_ENV" ]; then
  NODE=$(grep -m1 '^ORIG_NODE=' "$ORIG_ENV" | cut -d= -f2-)
  VAL=$(grep -m1 '^ORIG_NIGHT_VAL=' "$ORIG_ENV" | cut -d= -f2-)
  MODE=$(grep -m1 '^ORIG_NIGHT_MODE=' "$ORIG_ENV" | cut -d= -f2-)
  SOC_FILE=$(grep -m1 '^ORIG_SOC_FILE=' "$ORIG_ENV" | cut -d= -f2-)
  SOC_VAL=$(grep -m1 '^ORIG_SOC_VAL=' "$ORIG_ENV" | cut -d= -f2-)
  [ -z "$VAL" ] && VAL=0
  [ -z "$MODE" ] && MODE=644
  # orig.env 是磁盘记录，可能被污染：还原/chmod 前必须过节点白名单
  if [ -n "$NODE" ] && [ -e "$NODE" ] && node_path_ok "$NODE"; then
    chmod 0660 "$NODE" 2>/dev/null
    write_node "$NODE" "$VAL"
    chmod "$MODE" "$NODE" 2>/dev/null
    echo "- 已还原充电节点 $NODE = $VAL（权限 $MODE）"
  else
    echo "- 未找到控制节点，跳过还原"
  fi
else
  NODE=""; SOC_FILE=""
  # 无记录时兜底：把已知节点复位为 0
  for n in \
    /sys/class/power_supply/battery/night_charging \
    /sys/class/qcom-battery/night_charging \
    /sys/devices/platform/smart_charge/smart_night \
    /sys/devices/platform/soc/soc:smart_charge/smart_night
  do
    [ -e "$n" ] && write_node "$n" 0 && NODE="$n"
  done
  echo "- 无原始记录，已按默认值复位充电节点"
fi

# 3. 精确模式：无论有无 orig.env 记录，都必须复位 soc_limit。
# 老版本 orig.env 没有 ORIG_SOC_FILE，只走上面的分支会让上限残留（实测残留 68，卸载后充不满）。
# 没有原始值时按 100（不限制）复位。
[ -z "$SOC_VAL" ] && SOC_VAL=100
# 候选路径：记录中的路径 / 控制节点同级推导 / 已知兜底路径（路径无空格，重复写无害）
set -- /sys/devices/platform/smart_charge/soc_limit \
       /sys/devices/platform/soc/soc:smart_charge/soc_limit
[ -n "$NODE" ] && set -- "$(dirname "$NODE")/soc_limit" "$@"
[ -n "$SOC_FILE" ] && set -- "$SOC_FILE" "$@"
SOC_DONE=""
for s in "$@"; do
  [ -n "$s" ] && [ -e "$s" ] && node_path_ok "$s" && {
    case "
$SOC_DONE
" in *"
$s
"*) ;; *)
      write_node "$s" "$SOC_VAL"
      echo "- 已复位充电上限 $s = $SOC_VAL"
      SOC_DONE="$SOC_DONE
$s"
      ;;
    esac
  }
done

# 4. 删除配置与运行数据
rm -rf "$DATA"
echo "- 配置与运行数据已删除"
