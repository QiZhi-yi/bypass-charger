#!/system/bin/sh
# ============================================================
# 公共函数：充电控制节点写操作的串行化锁
#
# auto_bypass.sh（守护进程）与 webui.sh（KsuWebUI 后端）共用本文件，
# 确保它们写 soc_limit / smart_night 时拿的是同一把 flock 锁，
# 从根上杜绝两者并发写触发厂商充电驱动内核死锁。
#
# 死锁教训（2026-11-10）：测试脚本与守护进程并发写 soc_limit，
# 导致厂商充电驱动内部死锁，守护进程卡在 D 状态、杀不掉、插电不充。
# flock 串行化后，同一时刻只有一个进程在写节点。
# flock 用 -n 非阻塞：拿不到锁就立即放弃本次写入（守护进程下一轮巡检重试），
# 绝不阻塞等待，避免任何进程因等锁而卡死。
# 注意：Android（toybox）的 flock 不支持 -w 超时，故必须用 -n。
# ============================================================

MODULE_DIR="${MODULE_DIR:-/data/adb/modules/bypass_charger}"
NODE_LOCK="$MODULE_DIR/.node_lock"

# 节点路径白名单：一切「写节点 / chmod 节点」的路径必须先过这关。
# 为什么需要：write_node 的目标路径可能来自磁盘文件——node.path 缓存、
# 卸载用的 orig.env 记录。这些文件一旦被污染（异常写坏、手动误改、其它 root 组件），
# 没有白名单时 write_node 会把值写进任意已存在的文件（守护每轮巡检都在写）。
# 规则：/sys/ 之下 + 三种已知叶子名 + 不含 ..（防 /sys/../data/... 穿越）。
node_path_ok() {
  case "$1" in
    *..*) return 1 ;;
    /sys/*/smart_night|/sys/*/night_charging|/sys/*/soc_limit) return 0 ;;
  esac
  return 1
}

# $1=节点路径 $2=待写值
# 返回 0 成功 / 非0 失败（路径非白名单 / 节点不存在 / 拿锁失败 / 写失败）
write_node() {
  node_path_ok "$1" || return 1
  [ ! -e "$1" ] && return 1
  (
    flock -n 9 || return 1
    echo "$2" > "$1" 2>/dev/null
  ) 9>"$NODE_LOCK"
}

# ============================================================
# 控制节点探测（安装脚本 customize.sh 与守护进程 auto_bypass.sh 共用）
#
# 只有一份探测逻辑，保证「安装时判定支持的机型」与「运行时实际用的节点」
# 永远一致，不会出现装得上却跑不了、或装不上其实能跑的情况。
#
# 只读探测：本函数绝不写任何节点。安装时旧守护可能仍在运行，
# 此时写节点正是 2026-11-10 厂商驱动死锁的根因场景。
# ============================================================

# 成功 echo 节点路径并返回 0，找不到返回 1。不写缓存（缓存由调用方自己决定）。
find_control_node() {
  # 1. 已知路径 + 通配。各机型 sysfs 层级不同：
  #    平板 25032RP42C -> platform/smart_charge/smart_night
  #    手机 pudding    -> platform/soc/soc:smart_charge/smart_night
  #    旧机型（Redmi K60 Pro 等）-> battery/night_charging
  for _fcn_p in \
    /sys/devices/platform/smart_charge/smart_night \
    /sys/devices/platform/*/smart_night \
    /sys/devices/platform/*/*/smart_night \
    /sys/class/power_supply/battery/night_charging \
    /sys/class/qcom-battery/night_charging
  do
    for _fcn_f in $_fcn_p; do
      [ -e "$_fcn_f" ] && { echo "$_fcn_f"; return 0; }
    done
  done

  # 2. 兜底：全盘搜一次（较慢，仅在已知路径都没命中时执行）
  _fcn_f=$(find /sys/devices -maxdepth 8 \( -name smart_night -o -name night_charging \) -type f 2>/dev/null | head -1)
  [ -n "$_fcn_f" ] && { echo "$_fcn_f"; return 0; }

  return 1
}

# 节点是否真的可写（只读判断，不做写入测试）。
# 不能只用 test -w：root 的 access(W_OK) 会被 CAP_DAC_OVERRIDE 放行，
# 权限为 0444 的只读节点在 root 下也会返回「可写」，所以必须再看权限位本身。
# 返回 0 = 可写；非 0 = 不存在 / 不可写。
node_writable() {
  [ -n "$1" ] && [ -e "$1" ] || return 1
  [ -w "$1" ] || return 1
  # 用权限字符串判断写位，不能对 %a 做算术前导 0：
  # Android mksh（MIRBSD KSH R59）把 0222 当十进制 222，444/440 只读节点会被误判可写。
  # %A 形如 -rw-r--r--，只要含 w 就至少有一个写位；stat 失败时交给 access 判断。
  _nw_a=$(stat -c '%A' "$1" 2>/dev/null)
  case "$_nw_a" in
    ''|*w*) return 0 ;;
  esac
  return 1
}

# PID 是否确实属于本模块守护进程。
# 不能只看 /proc/<pid> 是否存在：残留 PID 会被系统复用给无关进程。
# 限定完整 argv，避免把「命令行里碰巧提到 auto_bypass.sh」的诊断 shell 误认为守护。
pid_is_daemon() {
  case "$1" in ''|*[!0-9]*) return 1 ;; esac
  [ -r "${PROC_ROOT:-/proc}/$1/cmdline" ] || return 1
  case "$(tr '\0' ' ' 2>/dev/null < "${PROC_ROOT:-/proc}/$1/cmdline")" in
    "sh $MODULE_DIR/auto_bypass.sh "*|"/system/bin/sh $MODULE_DIR/auto_bypass.sh "*) return 0 ;;
  esac
  return 1
}

# 找守护进程 pid：先看 daemon.pid，再用单实例锁里的 pid 兜底
# （锁里的 pid 只有持有者自己会删；旧实例的 cleanup 误删 daemon.pid 时靠它兜住）
# 成功 echo pid 并返回 0，找不到返回 1
daemon_pid() {
  for _f in "$MODULE_DIR/daemon.pid" "$MODULE_DIR/.lock/pid"; do
    [ -f "$_f" ] || continue
    _p=""; read -r _p 2>/dev/null < "$_f"
    if pid_is_daemon "$_p"; then
      echo "$_p"; return 0
    fi
  done
  return 1
}

# ============================================================
# 进程树清理
#
# watch.sh 是 `logcat | while read` 管道的父进程，只 kill 主进程会把
# logcat 和 while 子 shell 留成 PPID=1 的孤儿（实测赖着不走、继续占 CPU 和锁），
# 所以停监听必须整棵树一起杀。
# ============================================================

# $1=进程 PID，递归杀掉它的所有子孙后再杀它自己
# 防误杀闸门：pid 必须是 >2 的纯数字（1=init、2=kthreadd，杀之即系统级事故），
# 且不允许杀调用者自己。pid 文件可能残留/被污染，调用方还应先校验 cmdline（见 kill_tree_if）。
kill_tree() {
  case "$1" in ''|*[!0-9]*) return 1 ;; esac
  [ "$1" -le 2 ] && return 1
  [ "$1" = "$$" ] && return 1
  for _c in $(pgrep -P "$1" 2>/dev/null); do
    kill_tree "$_c"
  done
  kill -9 "$1" 2>/dev/null
}

# 仅当 /proc/<pid>/cmdline 匹配给定模式（case 通配，如 "*supervise.sh*"）时才杀整棵树。
# 为什么需要：.supervise.lock/pid、.watch.lock/pid 都是残留文件，进程死后 pid 会被系统
# 复用给别的进程（甚至 zygote / system_server）。不认 cmdline 直接 kill_tree，
# 杀的就是复用该 pid 的无辜进程树 —— 与误删同级的 A0 事故。
# 多种模式就调用多次（case 的分支符 | 在参数展开前已定型，不能靠传 "*a*|*b*" 合并）。
kill_tree_if() {
  case "$1" in ''|*[!0-9]*) return 1 ;; esac
  [ "$1" -le 2 ] && return 1
  # PROC_ROOT 仅为仿真测试提供桩目录，生产环境固定 /proc
  [ -r "${PROC_ROOT:-/proc}/$1/cmdline" ] || return 1
  case "$(tr '\0' ' ' 2>/dev/null < "${PROC_ROOT:-/proc}/$1/cmdline")" in
    $2) kill_tree "$1" ;;
    *) return 1 ;;
  esac
}

# 清理监听器留下的 logcat 孤儿：watch 主进程被 -9 后，管道里的 logcat 会孤儿化，
# 杀掉它之后，读它输出的子 shell 会收到 EOF 自行退出。
# 只认 argv 为 logcat -b events -s battery_status:I 的进程，避免误杀别的 shell。
sweep_logcat() {
  for _p in $(pgrep -f "battery_status:I" 2>/dev/null); do
    case "$_p" in ''|*[!0-9]*) continue ;; esac
    case "$(tr '\0' ' ' 2>/dev/null < "/proc/$_p/cmdline")" in
      "logcat -b events -s battery_status:I"*) kill_tree "$_p" ;;
      "/system/bin/logcat -b events -s battery_status:I"*) kill_tree "$_p" ;;
    esac
  done
}

# ============================================================
# 配置文件合法性白名单（source 之前必须过这关）
#
# config.sh 权限是 666（历史原因：早期 WebUI 直接写文件）。一旦它被写入
#   ENABLED=$(reboot)        —— source 时命令替换以 root 执行
#   PATH=/tmp                —— 劫持后续所有命令的查找路径
#   ENABLED=1; reboot        —— 同行追加命令
# 而守护进程每轮巡检都 source 它、WebUI status 也 source 它，等同 root 命令执行通道。
# 规则：只允许 7 个已知键的「纯数字/时间值 + 可选行尾注释」、纯注释行、空行；
# 出现任何其它行即判污染。
# 值后允许「空白 + 可选注释」：兼容 CRLF 与尾随空格——\r/空格只是值的一部分，
# 会被守护的数值兜底或 WebUI 的 read_key 清洗，不构成注入；
# 而 ENABLED=1; reboot、ENABLED=1 $(...) 这类载荷依然被 $ 锚点拒绝。
# （若写成「空白后必须跟 #」，CRLF/尾随空格会被误判污染，导致 WebUI 把正常配置整份重置。）
# ============================================================
conf_sane() {
  [ -f "$1" ] || return 1
  # grep -qEv：存在违规行时返回 0，整体取反 → 有违规行则 conf_sane 返回 1
  ! grep -qEv '^((ENABLED|ENABLE_THRESHOLD|DISABLE_THRESHOLD|CHECK_INTERVAL|SCHEDULE_ENABLED|SCHEDULE_START|SCHEDULE_END)=[0-9:]+[[:space:]]*(#.*)?|[[:space:]]*|[[:space:]]*#.*)$' "$1" 2>/dev/null
}
