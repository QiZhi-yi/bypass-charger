#!/system/bin/sh
# ============================================================
# 自动旁路供电（版本号见 module.prop，不在此写死）
#
# 作者: 爱哭的小女孩龍（酷安）
# 原版: 酷安@柳下惠77  v9.9
#
# 说明: 本版由 爱哭的小女孩龍 在原模块基础上改进，使其适配 Android 17 /
#       HyperOS 4 等高版本系统，并新增 KsuWebUI 控制面板。
#       原版只测试过 MIUI / HyperOS 1，其写死的控制节点在新系统上已迁移，
#       因此原版在高版本机型上装好后完全不起作用。
#
# 主要改动:
#   1. 控制节点自动探测，不再写死路径（各机型层级不同，如
#      platform/smart_charge 与 platform/soc/soc:smart_charge）
#   2. 单实例守卫改用 mkdir 原子锁（原版 PID 判断在子 shell 中永远失效，
#      会导致每次启动叠加一个僵尸实例）
#   3. 滞回阈值 + 配置变更即时重新裁决（原版同一阈值会反复开关）
#   4. SIGUSR1 唤醒，改配置 1 秒内生效，不用等满巡检周期
#   5. 写入后回读校验，失败明确报错，不再静默失败
#   6. 新增 webui.sh / webroot，支持 KsuWebUI 图形控制
# ============================================================

MODULE_DIR="/data/adb/modules/bypass_charger"
# 配置放在模块目录外，更新模块时不会被清空（阈值/定时都能保留）
CONF_FILE="/data/adb/bypass_charger/config.sh"
PID_FILE="$MODULE_DIR/daemon.pid"
LOG_FILE="$MODULE_DIR/bypass.log"
CAP_FILE="/sys/class/power_supply/battery/capacity"
STAT_FILE="/sys/class/power_supply/battery/status"
# 电流（微安，负值=在充电）。兼容模式判断「厂商是否无视旁路标记仍在充」要用
CUR_FILE="/sys/class/power_supply/battery/current_now"
USB_ONLINE="/sys/class/power_supply/usb/online"
WL_ONLINE="/sys/class/power_supply/wireless/online"
# 空闲（未插电 / 模块关闭）时的巡检间隔，比正常巡检更长以省电。
# 未插电时仍需定期醒来检测「插上充电器」这一事件。
IDLE_INTERVAL=60
SLEEP_PID=""

# 日志分级：lg=信息 / lgw=警告 / lge=错误
lg()  { _lg I "$@"; }
lgw() { _lg W "$@"; }
lge() { _lg E "$@"; }

_lg() {
  _lvl=$1; shift
  echo "$(date '+%m-%d %H:%M:%S') [$_lvl] $*" >> "$LOG_FILE" 2>/dev/null
  # 必须用绝对路径，否则会递归调用本函数自身
  /system/bin/log -t bypass_charger "[$_lvl] $*" 2>/dev/null
  # 日志超过 200 行自动截断，保留最后 100 行
  if [ -f "$LOG_FILE" ]; then
    n=$(wc -l < "$LOG_FILE" 2>/dev/null)
    [ -n "$n" ] && [ "$n" -gt 200 ] && tail -100 "$LOG_FILE" > "$LOG_FILE.tmp" 2>/dev/null && mv "$LOG_FILE.tmp" "$LOG_FILE" 2>/dev/null
  fi
}

# 充电控制节点写操作的串行化锁在 common.sh 中定义，与 webui.sh / uninstall.sh 共用同一把 flock
. "$MODULE_DIR/common.sh"

# ---------- 探测控制节点（新系统在 smart_charge，旧系统在 battery） ----------
# 具体探测逻辑在 common.sh 的 find_control_node()，与安装脚本 customize.sh 共用，
# 这里只额外维护一份路径缓存，避免每次启动都做全盘搜索。
NODE_CACHE="$MODULE_DIR/node.path"
find_node() {
  # 1. 缓存路径仍有效就直接用（避免每次轮询都做搜索）
  if [ -f "$NODE_CACHE" ]; then
    _c=""; read -r _c 2>/dev/null < "$NODE_CACHE"
    # 缓存文件可能被污染：只采纳白名单内的节点路径，否则重新探测
    if [ -n "$_c" ] && [ -e "$_c" ] && node_path_ok "$_c"; then
      echo "$_c"; return 0
    fi
  fi

  # 2. 公共探测：已知路径 + 通配，最后全盘搜一次兜底
  _f=$(find_control_node)
  if [ -n "$_f" ]; then
    echo "$_f" > "$NODE_CACHE" 2>/dev/null
    chmod 644 "$NODE_CACHE" 2>/dev/null
    echo "$_f"; return 0
  fi

  return 1
}

CONTROL_FILE=$(find_node)
if [ -z "$CONTROL_FILE" ]; then
  lge "致命错误: 未找到夜间充电控制节点，本机型可能不支持"
  # 退出码 3 = 本机型没有控制节点（看护据此放弃重启）。
  # 不能用 1：mksh 下被 TERM/INT 结束的脚本退出码也是 1，会和「正常被停止」混淆。
  exit 3
fi
lg "控制节点: $CONTROL_FILE"

# ---------- 探测 soc_limit（优先使用）----------
# soc_limit 在 smart_night 同级目录下，是厂商真正的"充电上限"。
# 与 smart_night 的区别（实测）：
#   smart_night=1 → 只是"开启夜间充电"，充到 80% 就停，低于 80% 的阈值无效
#   soc_limit=N   → 精确上限，写 100 立刻恢复充电，写小于当前电量的值立刻停充
# 所以有 soc_limit 的机型走它，没有的才退回 smart_night。
SOC_LIMIT_FILE=""
_d=${CONTROL_FILE%/*}
if [ -e "$_d/soc_limit" ] && node_writable "$_d/soc_limit"; then
  SOC_LIMIT_FILE="$_d/soc_limit"
  lg "充电上限节点: $SOC_LIMIT_FILE（精确模式）"
else
  if [ -e "$_d/soc_limit" ]; then
    lgw "soc_limit 存在但不可写，退回夜间充电模式（阈值最低 80%）"
  else
    lgw "本机型无 soc_limit，退回夜间充电模式（阈值最低 80%）"
  fi
fi

# ---------- 单实例守卫：mkdir 原子锁 ----------
# 扫描 /proc 匹配 cmdline 的方式在 mksh 下不可靠（还容易误杀执行它的 shell），
# 改用 mkdir 的原子性做互斥锁：创建成功者即为唯一实例。
LOCK_DIR="$MODULE_DIR/.lock"
SELF=$$

LOCK_NOTE=""
acquire_lock() {
  LOCK_NOTE=""
  _proc=${PROC_ROOT:-/proc}
  mkdir "$LOCK_DIR" 2>/dev/null && return 0

  # 锁已存在：只有 PID 存活且 argv 确为本模块守护，才认它是真实持有者。
  # 旧实现只看 /proc/<pid>，PID 被无关进程复用后会永远误判「已有实例」，
  # 看护则每分钟重拉一次，形成 rc=0 的静默重启循环（2026-12-08 手机实测）。
  oldpid=""; read -r oldpid 2>/dev/null < "$LOCK_DIR/pid"
  if pid_is_daemon "$oldpid"; then
    LOCK_NOTE="已有守护进程 PID=$oldpid 持有单实例锁"
    return 1
  fi

  case "$oldpid" in
    ''|*[!0-9]*) _why="PID 文件为空或异常" ;;
    *)
      if [ -d "$_proc/$oldpid" ]; then
        _why="PID=$oldpid 被无关进程复用"
      else
        _why="PID=$oldpid 对应进程已退出"
      fi
      ;;
  esac

  # 僵尸锁，回收；并发实例若抢先创建新锁，本实例退出，由看护监控存活实例。
  rm -rf "$LOCK_DIR" 2>/dev/null
  if mkdir "$LOCK_DIR" 2>/dev/null; then
    LOCK_NOTE="回收残留单实例锁（$_why）"
    return 0
  fi
  LOCK_NOTE="单实例锁被并发实例抢先取得"
  return 1
}

if ! acquire_lock; then
  # 已有实例在跑，直接退出（不写 pid，避免覆盖）；留下原因，杜绝静默秒退。
  lgw "$LOCK_NOTE，本实例退出"
  exit 0
fi
[ -n "$LOCK_NOTE" ] && lgw "$LOCK_NOTE"

# 尽早安装 USR1 trap：pid 文件一写，WebUI 就可能发唤醒信号；
# 若 trap 还没装，USR1 的默认动作会直接终止新守护（清理旧实例耗时较长时尤其危险）。
trap 'if [ -n "$SLEEP_PID" ]; then kill "$SLEEP_PID" 2>/dev/null; fi' USR1

echo "$SELF" > "$LOCK_DIR/pid" 2>/dev/null
echo "$SELF" > "$PID_FILE" 2>/dev/null
chmod 644 "$PID_FILE" 2>/dev/null

# ---------- 旧实例清理（只用拿到锁的实例做，避免互相残杀）----------
# 模块升级会整个替换模块目录，连 .lock 一起没了，但旧守护进程还在跑
# （它的 fd 指向已删除的旧文件），新守护拿到新锁后两者并存、互抢节点（真机遇到过）。
# 只认 cmdline 恰为「sh <模块目录>/auto_bypass.sh」的进程，不碰任何 shell / 子 shell。
kill_old_instances() {
  for _p in $(pgrep -f "bypass_charger/auto_bypass.sh" 2>/dev/null); do
    case "$_p" in ''|*[!0-9]*) continue ;; esac
    [ "$_p" = "$SELF" ] && continue
    # 认 cmdline 的两种启动方式（sh / /system/bin/sh），避免漏清理绝对路径启动的旧守护
    pid_is_daemon "$_p" || continue
    lgw "发现旧守护实例 PID=$_p，已清理"
    kill "$_p" 2>/dev/null
    _i=0
    while [ -d "/proc/$_p" ] && [ "$_i" -lt 10 ]; do
      sleep 0.2; _i=$((_i + 1))
    done
    kill_tree "$_p"
  done
}
kill_old_instances

# ---------- 旧版本实例清理 ----------
# 注意：这里只做「同名进程」清理（见上面 kill_old_instances），
# 不做全 /proc 扫描 —— 遍历 800+ 进程逐个 fork tr 需要 20 秒，会严重拖延启动。
# mkdir 锁保证新版本只有一个实例，锁被模块升级冲掉的情况由上面的逻辑兜住。

# 退出时确保恢复充电并释放锁
cleanup() {
  # 长睡时 nap 拉起的 sleep 子进程，不杀会变孤儿继续挂 3600 秒
  [ -n "$SLEEP_PID" ] && kill "$SLEEP_PID" 2>/dev/null
  write_node "$CONTROL_FILE" 0
  # 精确模式：必须同时放开 soc_limit，否则停充后上限残留，设备充不到 100%
  [ -n "$SOC_LIMIT_FILE" ] && write_node "$SOC_LIMIT_FILE" 100
  # 只清理属于自己的运行文件：退出时可能已经有新实例在跑，
  # 无条件删除会把新实例的 pid / 锁删掉（真机遇到过：新守护还在跑但 daemon.pid 没了，
  # 结果 WebUI 显示「未运行」、插拔唤醒也找不到守护）
  _pd=""; read -r _pd 2>/dev/null < "$PID_FILE"
  [ "$_pd" = "$$" ] && rm -f "$PID_FILE"
  _ld=""; read -r _ld 2>/dev/null < "$LOCK_DIR/pid"
  [ "$_ld" = "$$" ] && rm -rf "$LOCK_DIR" 2>/dev/null
  lg "守护进程退出，已恢复充电"
}
# 只在真正退出时清理一次；INT/TERM 必须显式 exit，
# 否则 trap 跑完脚本会继续执行主循环 —— 锁已释放但进程还活着，
# 新实例又能拿到锁，造成双实例互抢节点。
trap cleanup EXIT
trap 'exit 0' INT TERM

# 可被打断的等待：WebUI 改完配置会发 SIGUSR1，立刻醒来重新裁决，
# 不用干等一整个巡检周期（间隔设成 120 秒时尤其重要）。
# 注意：USR1 trap 已在写 pid 文件前安装，避免初始化期间收到信号被默认动作终止。

nap() {
  sleep "${1:-$CHECK_INTERVAL}" &
  SLEEP_PID=$!
  wait "$SLEEP_PID" 2>/dev/null
  SLEEP_PID=""
}

# ---------- 定时窗口判断（HH:MM 字符串比较，支持跨午夜）----------
in_schedule() {
  _now=$(date '+%H:%M')
  if [ "$SCHEDULE_START" \< "$SCHEDULE_END" ]; then
    # 不跨天（如 08:00~20:00）：now < start 或 now > end 即不在窗口内
    { [ "$_now" \< "$SCHEDULE_START" ] || [ "$_now" \> "$SCHEDULE_END" ]; } && return 1
  else
    # 跨天（如 23:00~07:00）：start < now < end 的区间才是不在窗口内
    [ "$_now" \< "$SCHEDULE_START" ] && [ "$_now" \> "$SCHEDULE_END" ] && return 1
  fi
  return 0
}

# ---------- 计算距下一个 HH:MM 还有多少秒（今天已过则算明天）----------
# 不用 base#number 语法（部分机型 sh 不支持），改用去前导零。
strip0() { _v=${1#0}; echo "${_v:-0}"; }
secs_until() {
  _h=$(strip0 "${1%%:*}")
  _m=$(strip0 "${1##*:}")
  _now_h=$(strip0 "$(date +%H)")
  _now_m=$(strip0 "$(date +%M)")
  _now_s=$(strip0 "$(date +%S)")
  _d=$(( _h * 3600 + _m * 60 - _now_h * 3600 - _now_m * 60 - _now_s ))
  [ "$_d" -lt 0 ] && _d=$(( _d + 86400 ))
  echo "$_d"
}

# ---------- 恢复充电（进入任何空闲长睡前必须调用）----------
# 空闲时若不复位，之前压低的 soc_limit / 置 1 的 smart_night 会一直残留，
# 导致设备插着电却始终不充电。
restore_charge() {
  # 精确模式：放开充电上限
  if [ -n "$SOC_LIMIT_FILE" ]; then
    _cl=""; read -r _cl 2>/dev/null < "$SOC_LIMIT_FILE"
    [ "$_cl" != "100" ] && write_node "$SOC_LIMIT_FILE" 100
  fi
  # 兼容模式：清掉夜间充电（旁路）标记；精确模式也一并清，防止残留
  _c=""; read -r _c 2>/dev/null < "$CONTROL_FILE"
  [ "$_c" != "0" ] && write_node "$CONTROL_FILE" 0
}

# ---------- 首次生成默认配置（含旧版迁移）----------
# 配置放在 /data/adb/bypass_charger/ 下，更新模块时不会被清空
if [ ! -f "$CONF_FILE" ]; then
  mkdir -p "/data/adb/bypass_charger" 2>/dev/null
  # 迁移旧版：旧配置在模块目录内
  _OLD_CONF="$MODULE_DIR/config.sh"
  if [ -f "$_OLD_CONF" ]; then
    cp "$_OLD_CONF" "$CONF_FILE" 2>/dev/null
    chmod 666 "$CONF_FILE" 2>/dev/null
    lg "已迁移旧配置到 $CONF_FILE"
  fi
fi

if [ ! -f "$CONF_FILE" ]; then
  cat > "$CONF_FILE" <<-EOF
ENABLED=1  # 模块总开关：1=启用旁路 / 0=关闭（恢复充电并退出进程）
ENABLE_THRESHOLD=80  # 停止充电阈值(%)：电量升到此值开启旁路
DISABLE_THRESHOLD=75  # 恢复充电阈值(%)：电量降到此值恢复充电，须低于停止阈值至少 5
CHECK_INTERVAL=15  # 巡检间隔(秒)：插电时多久检查一次电量，5-600
SCHEDULE_ENABLED=0  # 定时旁路开关：1=仅在下面时段启用 / 0=全天启用
SCHEDULE_START=23:00  # 定时开始时间(HH:MM)
SCHEDULE_END=07:00  # 定时结束时间(HH:MM)，跨午夜时填小于开始时间的值
EOF
  chmod 666 "$CONF_FILE" 2>/dev/null
fi

lg "守护进程启动 PID=$$"

# ---------- 主循环 ----------
# 配置污染警告只刷一次（conf_sane 拦截时置 1）
CONF_WARNED=""
# 记录上一轮生效的阈值，用于判断配置是否被改动
LAST_EN=""
LAST_DI=""
# 记录上次提示过的"低于厂商下限"的阈值，避免每轮刷日志
LAST_WARN_EN=""
# 记录当前空闲状态（schedule/disabled/unplugged/空），避免长睡期间重复打日志
LAST_IDLE=""
# 兼容模式「写入后验证」状态：
# 插上电/刚开机时写的 smart_night=1 可能被厂商吞掉（实测 2026-11-21：04:04 写 1 无效，
# 04:08 再写就生效），所以写完要验证是否真的停充，没停就重试几次。
VERIFY_LEFT=0
VERIFY_AT=0

while :; do
  # 模块被 KernelSU 禁用则退出
  if [ -f "$MODULE_DIR/disable" ]; then
    lgw "检测到 disable 标记，退出"
    break
  fi

  # WebUI 关闭总开关或手动停止会写 .stop；看护/监听也认这个标记。
  # 守护必须退出，否则关闭模块后仍会在后台轮询耗电。
  if [ -f "$MODULE_DIR/.stop" ]; then
    lg "检测到手动停止标记，退出"
    break
  fi

  # pid 文件被误删时补写（WebUI / 插拔唤醒都靠它找守护进程）
  _pnow=""; read -r _pnow 2>/dev/null < "$PID_FILE"
  [ "$_pnow" = "$SELF" ] || echo "$SELF" > "$PID_FILE" 2>/dev/null

  # 每轮重新加载配置，实现 WebUI 热改。
  # source 前白名单校验：config.sh 权限 666，被写入 $(...) / PATH= 等内容时
  # source 即 root 命令执行；判污染则忽略本文件（下方数值兜底生效），只警告一次。
  if [ -f "$CONF_FILE" ]; then
    if conf_sane "$CONF_FILE"; then
      . "$CONF_FILE" 2>/dev/null
    elif [ "$CONF_WARNED" != "1" ]; then
      CONF_WARNED=1
      lgw "配置文件含非法键/值，已忽略并用默认值运行（打开 WebUI 状态页会自动重置为默认配置）"
    fi
  fi

  [ -z "$ENABLED" ] && ENABLED=1
  [ -z "$ENABLE_THRESHOLD" ] && ENABLE_THRESHOLD=80
  [ -z "$DISABLE_THRESHOLD" ] && DISABLE_THRESHOLD=75
  [ -z "$CHECK_INTERVAL" ] && CHECK_INTERVAL=15
  [ -z "$SCHEDULE_ENABLED" ] && SCHEDULE_ENABLED=0
  [ -z "$SCHEDULE_START" ] && SCHEDULE_START="23:00"
  [ -z "$SCHEDULE_END" ] && SCHEDULE_END="07:00"
  # 数值兜底：手动改配置可能写坏（非数字/越界），一律用默认/边界值纠正，
  # 避免 sleep 非数字导致 busy loop、数值比较报错、以及超长睡眠不再巡检。
  case "$ENABLED" in ''|*[!0-9]*) ENABLED=1 ;; esac
  case "$ENABLE_THRESHOLD" in ''|*[!0-9]*) ENABLE_THRESHOLD=80 ;; esac
  [ "$ENABLE_THRESHOLD" -lt 1 ] && ENABLE_THRESHOLD=1
  [ "$ENABLE_THRESHOLD" -gt 100 ] && ENABLE_THRESHOLD=100
  case "$DISABLE_THRESHOLD" in ''|*[!0-9]*) DISABLE_THRESHOLD=75 ;; esac
  [ "$DISABLE_THRESHOLD" -lt 1 ] && DISABLE_THRESHOLD=1
  [ "$DISABLE_THRESHOLD" -gt 100 ] && DISABLE_THRESHOLD=100
  case "$CHECK_INTERVAL" in ''|*[!0-9]*) CHECK_INTERVAL=15 ;; esac
  [ "$CHECK_INTERVAL" -lt 5 ] && CHECK_INTERVAL=5
  [ "$CHECK_INTERVAL" -gt 600 ] && CHECK_INTERVAL=600
  case "$SCHEDULE_ENABLED" in ''|*[!0-9]*) SCHEDULE_ENABLED=0 ;; esac
  case "$SCHEDULE_START" in [01][0-9]:[0-5][0-9]|2[0-3]:[0-5][0-9]) ;; *) SCHEDULE_START="23:00" ;; esac
  case "$SCHEDULE_END" in [01][0-9]:[0-5][0-9]|2[0-3]:[0-5][0-9]) ;; *) SCHEDULE_END="07:00" ;; esac

  # 空闲间隔不能比正常巡检更勤快（用户把 CHECK_INTERVAL 设 600 秒时尤其重要）
  idle=$IDLE_INTERVAL
  [ "$CHECK_INTERVAL" -gt "$idle" ] 2>/dev/null && idle=$CHECK_INTERVAL

  # ---------- 模块关闭 → 恢复充电并退出 ----------
  # 必须放在定时/未插电长睡分支之前，否则关闭模块又赶上定时窗口外时会睡 1 小时。
  # 退出码 4 = 模块被关闭（ENABLED=0），看护据此停止，不再拉起。
  # 关闭状态下不保留任何后台轮询，真正零耗电；重新打开由 WebUI 拉起。
  if [ "$ENABLED" != "1" ]; then
    restore_charge
    lg "模块已关闭（ENABLED=${ENABLED}），恢复充电并退出守护进程"
    exit 4
  fi

  # ---------- 定时窗口外 → 睡到下次定时开始（封顶 1 小时）----------
  # 窗口外不需要任何控制，直接长睡，到点再醒（省电）。改配置由 SIGUSR1 唤醒。
  if [ "$SCHEDULE_ENABLED" = "1" ] && ! in_schedule; then
    restore_charge
    if [ "$LAST_IDLE" != "schedule" ]; then
      lg "定时窗口外，已恢复充电并进入长睡，到定时开始自动唤醒"
      LAST_IDLE="schedule"
    fi
    _until=$(secs_until "$SCHEDULE_START")
    [ "$_until" -gt 3600 ] && _until=3600
    [ "$_until" -lt 5 ] && _until=5
    nap "$_until"
    continue
  fi

  cur=""; read -r cur 2>/dev/null < "$CONTROL_FILE"

  # 先清空再 read：sysfs 若末行没有换行符，read 会赋值成功但返回非 0，
  # 用 `read ... || x=""` 会把刚读到的值清空（曾导致电量被当成读不到而整轮跳过）。
  cap=""; read -r cap 2>/dev/null < "$CAP_FILE"
  case "$cap" in ''|*[!0-9]*) cap="" ;; esac
  if [ -z "$cap" ]; then
    nap "$idle"
    continue
  fi

  st=""; read -r st 2>/dev/null < "$STAT_FILE"

  # ---------- 未插电 → 清标记后睡长觉 ----------
  # 拔掉充电器后必须把状态清掉，否则下次插电会卡在滞回死区里一直不充电。
  powered=0
  _u=""; read -r _u 2>/dev/null < "$USB_ONLINE"
  [ "$_u" = "1" ] && powered=1
  _w=""; read -r _w 2>/dev/null < "$WL_ONLINE"
  [ "$_w" = "1" ] && powered=1

  if [ "$powered" = "0" ]; then
    restore_charge
    if [ "$LAST_IDLE" != "unplugged" ]; then
      lg "未接电源（电量 ${cap}%），已恢复充电并进入长睡"
      LAST_IDLE="unplugged"
    fi
    # 清空阈值记忆，让插电瞬间按当前电量重新裁决，而不是沿用旧的滞回状态
    LAST_EN=""
    LAST_DI=""
    nap "$idle"
    continue
  fi

  # 进入正常巡检，清掉空闲标记
  LAST_IDLE=""

  # 自适应巡检间隔：只在"还差 1~3% 就到停止阈值"时用快档（CHECK_INTERVAL/10，最小 3 秒），
  # 保证精确停充不冲过头；其余（远处充电中 / 已旁路）都用 CHECK_INTERVAL，避免白白唤醒。
  IV=$CHECK_INTERVAL
  _gap=$(( ENABLE_THRESHOLD - cap ))
  if [ "$_gap" -gt 0 ] 2>/dev/null && [ "$_gap" -le 3 ] 2>/dev/null; then
    IV=$(( CHECK_INTERVAL / 10 ))
    [ "$IV" -lt 3 ] && IV=3
  fi

  # ---------- 厂商下限 80%（仅限 smart_night 模式）----------
  # smart_night 不是"立刻停止充电"的开关，而是"开启厂商夜间充电模式"的开关。
  # 开启后厂商固定充到 80% 才停，所以低于 80% 的阈值在行为上不可能生效。
  # 有 soc_limit 的机型走精确模式，不受此限。
  if [ -z "$SOC_LIMIT_FILE" ] && [ "$ENABLE_THRESHOLD" -lt 80 ] 2>/dev/null; then
    if [ "$LAST_WARN_EN" != "$ENABLE_THRESHOLD" ]; then
      lgw "停止阈值 ${ENABLE_THRESHOLD}% 低于厂商下限 80%，已按 80% 执行"
      LAST_WARN_EN=$ENABLE_THRESHOLD
    fi
    ENABLE_THRESHOLD=80
  else
    LAST_WARN_EN=""
  fi

  # 阈值纠错：恢复点必须低于停止点，否则强制留 5% 滞回
  if [ "$DISABLE_THRESHOLD" -ge "$ENABLE_THRESHOLD" ] 2>/dev/null; then
    DISABLE_THRESHOLD=$((ENABLE_THRESHOLD - 5))
    [ "$DISABLE_THRESHOLD" -lt 1 ] && DISABLE_THRESHOLD=1
  fi

  # ================= 精确模式：直接控制 soc_limit =================
  # soc_limit 是厂商真正的充电上限，实测：
  #   写 100 且当前 90% → 立刻 2.4A 充电
  #   写 90  且当前 94% → 5 秒内停充
  #   写入后长时间无人改写
  # 因此只要压住这层，任意阈值（1-100）都能精确实现。
  if [ -n "$SOC_LIMIT_FILE" ]; then
    # 夜间充电标记必须保持 0：一旦为 1，厂商会按它自己的 80% 上限介入，
    # 反而把 soc_limit 抢回去。
    [ "$cur" != "0" ] && write_node "$CONTROL_FILE" 0

    cur_limit=""; read -r cur_limit 2>/dev/null < "$SOC_LIMIT_FILE"
    case "$cur_limit" in ''|*[!0-9]*) cur_limit=100 ;; esac

    if [ "$ENABLE_THRESHOLD" != "$LAST_EN" ] || [ "$DISABLE_THRESHOLD" != "$LAST_DI" ]; then
      # 阈值刚被改过（或守护进程刚启动/刚插电）→ 按当前电量重新裁决，不走滞回
      if [ "$cap" -ge "$ENABLE_THRESHOLD" ]; then
        wl=$((ENABLE_THRESHOLD - 1))
        [ "$wl" -lt 1 ] && wl=1
      else
        wl=100
      fi
      LAST_EN=$ENABLE_THRESHOLD
      LAST_DI=$DISABLE_THRESHOLD
    elif [ "$cap" -ge "$ENABLE_THRESHOLD" ]; then
      wl=$((ENABLE_THRESHOLD - 1))          # 到达阈值 → 压到阈值以下即停充
      [ "$wl" -lt 1 ] && wl=1
    elif [ "$cap" -le "$DISABLE_THRESHOLD" ]; then
      wl=100                                # 低于恢复阈值 → 放开充电
    else
      wl=$cur_limit                         # 滞回区：维持现状
    fi

    if [ "$wl" != "$cur_limit" ]; then
      if write_node "$SOC_LIMIT_FILE" "$wl"; then
        if [ "$wl" = "100" ]; then
          lg "电量 ${cap}%（停止阈值 ${ENABLE_THRESHOLD}%）-> 放开充电上限"
        else
          lg "电量 ${cap}%（停止阈值 ${ENABLE_THRESHOLD}%）-> 停充（上限 ${wl}%）"
        fi
      else
        lge "写入 soc_limit 失败: $SOC_LIMIT_FILE"
      fi
    fi

    nap "$IV"
    continue
  fi

  # ================= 兼容模式：无 soc_limit 的机型用 smart_night =================
  # 阈值被改过、或守护进程刚启动/刚插电时，按当前电量重新裁决一次（不走滞回）。
  # 否则把停止阈值调高到当前电量之上后，会一直卡在死区里不恢复充电。
  if [ "$ENABLE_THRESHOLD" != "$LAST_EN" ] || [ "$DISABLE_THRESHOLD" != "$LAST_DI" ]; then
    if [ "$cap" -ge "$ENABLE_THRESHOLD" ]; then
      desired=1
    else
      desired=0
    fi
    LAST_EN=$ENABLE_THRESHOLD
    LAST_DI=$DISABLE_THRESHOLD
  elif [ "$cap" -ge "$ENABLE_THRESHOLD" ]; then
    desired=1
  elif [ "$cap" -le "$DISABLE_THRESHOLD" ]; then
    desired=0
  else
    desired=$cur        # 滞回区：保持当前状态
  fi

  if [ "$cur" != "$desired" ]; then
    if write_node "$CONTROL_FILE" "$desired"; then
      if [ "$desired" = "1" ]; then
        lg "电量 ${cap}%（停止阈值 ${ENABLE_THRESHOLD}%）-> 开启旁路 [$st]"
        # 写入后 20 秒验证是否真的停充，没停就重试（厂商可能吞掉刚插电时的这次写入）
        VERIFY_LEFT=3
        VERIFY_AT=$(( $(date +%s) + 20 ))
      else
        lg "电量 ${cap}%（停止 ${ENABLE_THRESHOLD}% / 恢复 ${DISABLE_THRESHOLD}%）-> 恢复充电 [$st]"
        VERIFY_LEFT=0
      fi
    else
      lge "写入失败: $CONTROL_FILE"
    fi
  fi

  # ---------- 写入后验证：没停成就重写 ----------
  # 厂商对 smart_night 的响应有延迟（实测 2~10 秒），而且刚开机/刚插电时可能整条丢掉。
  # 写入后给 20 秒观察期，若仍在 >0.5A 充电就重写一次（最多 3 次，间隔 20 秒），
  # 之后不再折腾，只记一条警告。
  if [ "$desired" = "1" ] && [ "$cur" = "1" ] && [ "$VERIFY_LEFT" -gt 0 ]; then
    _now=$(date +%s)
    if [ "$_now" -ge "$VERIFY_AT" ]; then
      _cma=$(tr -cd '0-9' < "$CUR_FILE" 2>/dev/null)
      case "$_cma" in ''|*[!0-9]*) _cma=0 ;; esac
      if [ "$st" = "Charging" ] && [ "$_cma" -gt 500000 ] 2>/dev/null; then
        VERIFY_LEFT=$((VERIFY_LEFT - 1))
        VERIFY_AT=$((_now + 20))
        if [ "$VERIFY_LEFT" -gt 0 ]; then
          lgw "写入旁路后仍在充电（$((_cma / 1000))mA），重试写入（剩 ${VERIFY_LEFT} 次）"
        else
          lgw "多次写入旁路后仍在充电（$((_cma / 1000))mA），暂停重试（下次插拔/改配置再试）"
        fi
        write_node "$CONTROL_FILE" 1
      else
        VERIFY_LEFT=0        # 已经停充，验证通过
      fi
    fi
  elif [ "$desired" != "1" ] || [ "$cur" != "1" ]; then
    VERIFY_LEFT=0
  fi

  nap "$IV"
done
