SKIPUNZIP=0

# 打印到安装日志（Magisk/KernelSU 都支持 ui_print）
_print() {
  if type ui_print >/dev/null 2>&1; then ui_print "$@"; else echo "$@"; fi
}

# 作者 / 原作者 / 项目主页由 module.prop 的 author、description 提供，
# 安装器（KSU/Magisk）会自动打印，这里不再重复输出。

# MODPATH 安全白名单：本模块一切「整目录删除 / 整目录复制」都只允许落在这两个
# 标准路径上。安装器（Magisk/KernelSU/APatch）正常会传
# /data/adb/modules_update/bypass_charger，但手动执行、环境异常或变量被污染时
# MODPATH 可能是空、/、/data 等——此时 rm -rf "$MODPATH" 就是整树误删（A0 事故）。
# 宁可装不上，也绝不误删。
_modpath_ok() {
  case "$1" in
    /data/adb/modules/bypass_charger|/data/adb/modules_update/bypass_charger) return 0 ;;
  esac
  return 1
}

# 入口闸门：MODPATH 不合法时只打印并退出。此处绝不能调用安装器的 abort——
# abort 内部同样会 rm -rf $MODPATH，路径非法时调它等于把误删交给安装器执行。
if ! _modpath_ok "$MODPATH"; then
  _print "✗ 安装环境异常：MODPATH=[$MODPATH] 不是本模块的标准路径"
  _print "✗ 为防止误删系统文件，已终止安装（未做任何删除/修改）"
  exit 1
fi

# 中止安装：优先用安装器自带的 abort（Magisk/KernelSU 的 abort 会清理 $MODPATH
# 并退出安装），万一环境没有 abort，就自己删掉模块目录再退出。
# 目的只有一个：检测不通过时绝不留下一个「装上了却用不了」的模块。
_abort_install() {
  _print "✗ $1"
  _print "✗ 已中止安装，不会保留本模块"
  # 双保险：删除前再次校验路径（入口已验过一次，防变量在流程中被改写）
  if _modpath_ok "$MODPATH"; then
    if type abort >/dev/null 2>&1; then
      abort "$1"
    fi
    rm -rf "$MODPATH" 2>/dev/null
  fi
  exit 1
}

set_perm_recursive() {
  chown -R $2:$3 $1 2>/dev/null
  chmod -R $4 $1 2>/dev/null
}

# 模块主体
set_perm_recursive $MODPATH 0 0 0755

# 可执行脚本
for f in auto_bypass.sh service.sh webui.sh supervise.sh watch.sh uninstall.sh; do
  [ -f "$MODPATH/$f" ] && chmod 0755 "$MODPATH/$f"
done

# WebUI 静态资源需要可读
[ -d "$MODPATH/webroot" ] && chmod -R 0755 "$MODPATH/webroot"

# ---------- 安装前检测：没有可用控制节点就直接中止安装 ----------
# 判定「可用」= 节点存在 + 能读出值 + 可写。
# ⚠️ 全程只读，绝不做写入测试：升级安装时旧守护进程可能仍在运行，
#    此时写节点正是 2026-11-10 厂商充电驱动死锁（守护卡 D 状态、插电不充）
#    的根因场景。可写性由 common.sh 的 node_writable() 判定（权限位 + access），不需要真的写。
DATA_DIR=/data/adb/bypass_charger
OLD_DIR=/data/adb/modules/bypass_charger
FORCE_FLAG="$DATA_DIR/allow_unsupported"

_print "──────────────────────────────"
_print "自动旁路供电 · 机型适配检测"

# 探测函数在 common.sh 里（与守护进程 auto_bypass.sh 共用同一份逻辑），
# 缺它说明包不完整，继续装也跑不起来。
[ -f "$MODPATH/common.sh" ] || _abort_install "安装包不完整（缺少 common.sh），请重新下载完整 zip"
. "$MODPATH/common.sh"

# 强制安装逃生门：探测列表万一漏掉某个新机型的节点路径，
# 用户可手动创建 /data/adb/bypass_charger/allow_unsupported 跳过本检测，
# 不至于被永远挡在门外（跳过后能否使用仍取决于节点是否真的存在）。
if [ -f "$FORCE_FLAG" ]; then
  _print "⚠ 检测到 allow_unsupported，跳过机型检测（强制安装）"
else
  NODE=""
  # 1) 旧版本验证过的节点缓存优先采纳：升级时直接沿用，避免被误判为不支持
  if [ -f "$OLD_DIR/node.path" ]; then
    _c=""; read -r _c 2>/dev/null < "$OLD_DIR/node.path"
    # 缓存可能被污染：只采纳白名单节点路径（污染时进入正式探测，不会误杀）
    [ -n "$_c" ] && [ -e "$_c" ] && node_path_ok "$_c" && NODE="$_c"
  fi
  # 2) 正式探测，最多 3 次（每次间隔 2 秒）。
  #    sysfs 节点在开机早期/驱动重载时会瞬时缺席，只探一次会误杀可用机型。
  _try=0
  while [ -z "$NODE" ] && [ "$_try" -lt 3 ]; do
    _try=$((_try + 1))
    NODE=$(find_control_node)
    [ -z "$NODE" ] && [ "$_try" -lt 3 ] && sleep 2
  done

  [ -z "$NODE" ] && {
    _print "✗ 未找到充电控制节点（smart_night / night_charging）"
    _print "  本模块只适用于带厂商夜间充电节点的小米/红米机型"
    _print "  反馈适配请在 root 终端执行下面命令，把输出发到模块主页："
    _print "    find /sys/devices /sys/class -maxdepth 8 -name smart_night -o -name night_charging"
    _print "  若确认机型支持、只是路径未收录：创建 $FORCE_FLAG 后重装可跳过检测"
    _abort_install "未检测到可用充电控制节点，本机型暂不支持"
  }

  # 3) 节点存在还不够，必须可读、可写才算「可用」
  _val=""; read -r _val 2>/dev/null < "$NODE"
  if [ -z "$_val" ]; then
    _abort_install "控制节点读不出值（$NODE），判定为不可用"
  fi
  if ! node_writable "$NODE"; then
    _print "✗ 节点存在但不可写：$NODE（权限 $(stat -c '%a' "$NODE" 2>/dev/null)）"
    _print "  若确认该节点其实可用，可创建 $FORCE_FLAG 跳过本检测"
    _abort_install "充电控制节点不可写，本机型无法使用旁路供电"
  fi

  _print "✓ 控制节点：$NODE（当前值 $_val，可写）"
fi

# ---------- 模式判定：有 soc_limit 走精确模式，否则兼容模式 ----------
# 只提示、不中止：soc_limit 不可写时仍能退回兼容模式（阈值最低 80%）。
if [ -n "$NODE" ]; then
  _d=$(dirname "$NODE")
  if [ -e "$_d/soc_limit" ]; then
    if node_writable "$_d/soc_limit"; then
      _print "✓ 检测到 soc_limit → 【精确模式】充电阈值 1-100% 全部可用"
    else
      _print "⚠ soc_limit 存在但不可写，实际将退回【兼容模式】（阈值最低 80%）"
    fi
  else
    _print "✓ 未检测到 soc_limit → 【兼容模式】充电阈值最低 80%（厂商夜间充电上限）"
  fi
elif [ -f "$FORCE_FLAG" ]; then
  _print "⚠ 已跳过检测，节点由守护进程启动时自行探测"
fi

# ---------- 保存节点原始值/权限，供卸载时还原 ----------
# 只在首次安装时记录一次（更新时已存在则跳过），确保记录的是系统出厂默认值，
# 而不是模块自己写进去的值。
ORIG_ENV="$DATA_DIR/orig.env"
if [ -n "$NODE" ] && node_path_ok "$NODE" && [ ! -f "$ORIG_ENV" ]; then
  mkdir -p "$DATA_DIR" 2>/dev/null
  _val=$(cat "$NODE" 2>/dev/null)
  _mode=$(stat -c '%a' "$NODE" 2>/dev/null)
  [ -z "$_val" ] && _val=0
  [ -z "$_mode" ] && _mode=644
  # 精确模式还要记录 soc_limit 原始值，卸载时一并还原
  _soc_dir=$(dirname "$NODE")
  if [ -e "$_soc_dir/soc_limit" ]; then
    _soc_file="$_soc_dir/soc_limit"
    _soc_val=$(cat "$_soc_file" 2>/dev/null)
    printf 'ORIG_NODE=%s\nORIG_NIGHT_VAL=%s\nORIG_NIGHT_MODE=%s\nORIG_SOC_FILE=%s\nORIG_SOC_VAL=%s\n' \
      "$NODE" "$_val" "$_mode" "$_soc_file" "$_soc_val" > "$ORIG_ENV" 2>/dev/null
  else
    printf 'ORIG_NODE=%s\nORIG_NIGHT_VAL=%s\nORIG_NIGHT_MODE=%s\n' \
      "$NODE" "$_val" "$_mode" > "$ORIG_ENV" 2>/dev/null
  fi
  _print "✓ 已记录节点原始值，卸载时自动还原"
fi

# ---------- 配置迁移到模块目录外（更新时不会被清空）----------
# 配置统一放在 /data/adb/bypass_charger/config.sh。管理器更新只替换模块目录，
# 不会碰这里，所以阈值、定时等设置都能完整保留。
CONF_DIR="/data/adb/bypass_charger"
OLD_CONF="/data/adb/modules/bypass_charger/config.sh"
if [ ! -f "$CONF_DIR/config.sh" ] && [ -f "$OLD_CONF" ]; then
  mkdir -p "$CONF_DIR" 2>/dev/null
  cp "$OLD_CONF" "$CONF_DIR/config.sh" 2>/dev/null
  chmod 666 "$CONF_DIR/config.sh" 2>/dev/null
  _print "✓ 已迁移并保留你之前的阈值/定时配置"
elif [ -f "$CONF_DIR/config.sh" ]; then
  _print "✓ 已保留现有配置（更新不影响）"
else
  _print "✓ 首次安装，将使用默认阈值（80% 停 / 75% 恢复）"
fi

# ==================== 升级后立即生效（不依赖重启替换）====================
# KSU 的 modules_update → modules 替换只在「完整重启」后发生；没重启（或替换异常）
# 时新代码不会生效，表现为「升级了但没变化，得卸载重装才行」。
# 这里在升级安装时直接：杀旧进程树 → 清运行标记/锁 → 铺新代码到 modules → 立即拉起。
# 首次安装（无旧目录）跳过，交给重启后的 service.sh 启动。
if [ -f "$OLD_DIR/module.prop" ]; then
  _print "──────────────────────────────"
  _print "检测到旧版本，执行「升级后立即生效」"

  # 1. 杀旧进程树（common.sh 已在前面加载：daemon_pid / kill_tree / sweep_logcat）
  # 必须先杀看护、再杀守护：若先杀守护，旧看护会在后续清理的几百毫秒内把它重新拉起，
  # 随后新守护又把这位「刚出生的旧守护」清掉，造成一次无意义的双启动（12-08 实测）。
  for L in "$OLD_DIR/.supervise.lock" /data/adb/bypass_charger/.watch.lock; do
    if [ -f "$L/pid" ]; then
      _p=""; read -r _p 2>/dev/null < "$L/pid"
      # 锁内 pid 可能残留并被系统复用：只杀 cmdline 匹配的进程树
      kill_tree_if "$_p" "*supervise.sh*" || kill_tree_if "$_p" "*watch.sh*"
    fi
  done
  _dp=$(daemon_pid)
  if [ -n "$_dp" ]; then
    kill "$_dp" 2>/dev/null
    _i=0
    while [ -d "/proc/$_dp" ] && [ "$_i" -lt 15 ]; do
      sleep 0.2; _i=$((_i + 1))
    done
    # 守护在 nap 中时 mksh 会延迟处理 TERM；3 秒后仍活着就整树强杀，
    # 确保下面 cp -a 覆盖脚本前旧进程真的退出了（覆盖运行中的脚本会把它搞死）。
    if [ -d "/proc/$_dp" ] && pid_is_daemon "$_dp"; then
      kill_tree "$_dp"
    fi
  fi
  sweep_logcat
  # 旧守护若是被 -9（nap 中 TERM 延迟），cleanup 不会执行，先兜底恢复充电节点；
  # 模块关闭（ENABLED=0）时尤其重要，否则升级完可能一直停留在旁路值。
  if [ -n "$NODE" ] && [ -e "$NODE" ] && node_path_ok "$NODE"; then
    write_node "$NODE" 0
    _soc_dir=$(dirname "$NODE")
    [ -e "$_soc_dir/soc_limit" ] && write_node "$_soc_dir/soc_limit" 100
  fi
  sleep 1

  # 2. 清运行标记与锁（.stop 会阻止看护拉起，必须清）
  rm -f "$OLD_DIR/.stop" "$OLD_DIR/daemon.pid"
  rm -rf "$OLD_DIR/.lock" "$OLD_DIR/.supervise.lock" /data/adb/bypass_charger/.watch.lock

  # 3. 把新代码铺到 modules 目录（先杀后铺，避免覆盖正在运行的脚本）
  cp -a "$MODPATH/." "$OLD_DIR/"

  # 4. 立即拉起看护进程（后台，脱离安装器；supervise 会再拉起守护与监听）。
  #    模块处于关闭状态（ENABLED=0）时不拉起，避免升级后又开始后台轮询耗电。
  _en=1
  _conf=/data/adb/bypass_charger/config.sh
  [ -f "$_conf" ] && _en=$(sed -n 's/^ENABLED=\([0-9][0-9]*\).*/\1/p' "$_conf" | tail -1)
  [ -z "$_en" ] && _en=1
  if [ "$_en" = "0" ]; then
    _print "✓ 模块当前为关闭状态，未启动进程（WebUI 打开开关后才会启动）"
  else
    nohup sh "$OLD_DIR/supervise.sh" >/dev/null 2>&1 &
    _print "✓ 已用新版本重启守护进程（无需重启手机）"
  fi
fi

_print "──────────────────────────────"
