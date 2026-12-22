SKIPUNZIP=0

_print() {
  if type ui_print >/dev/null 2>&1; then ui_print "$@"; else echo "$@"; fi
}

# MODPATH 严格白名单：防异常环境下误删任意目录（绝不传非法 MODPATH 给 abort）
_modpath_ok() {
  case "$1" in
    /data/adb/modules/bypass_charger|/data/adb/modules_update/bypass_charger) return 0 ;;
    *) return 1 ;;
  esac
}

if ! _modpath_ok "$MODPATH"; then
  _print "✗ 安装环境异常：MODPATH=[$MODPATH] 不在安全白名单内"
  _print "✗ 为防止误删系统文件，已中止安装（未做任何修改）"
  exit 1
fi

_abort_install() {
  _print "✗ $1"
  _print "✗ 已中止安装，不会保留本模块"
  if _modpath_ok "$MODPATH"; then
    if type abort >/dev/null 2>&1; then
      abort "$1"
    fi
    rm -rf "$MODPATH" 2>/dev/null
  fi
  exit 1
}

# ---------- 1. 权限设置 ----------
chown -R 0:0 "$MODPATH" 2>/dev/null
chmod -R 0755 "$MODPATH" 2>/dev/null
for _f in bypassd.sh supervise.sh service.sh webui.sh uninstall.sh customize.sh; do
  [ -f "$MODPATH/$_f" ] && chmod 0755 "$MODPATH/$_f"
done
[ -f "$MODPATH/lib/common.sh" ] && chmod 0644 "$MODPATH/lib/common.sh"
[ -f "$MODPATH/webroot/index.html" ] && chmod 0644 "$MODPATH/webroot/index.html"

# ---------- 2. 加载公共库 ----------
[ -f "$MODPATH/lib/common.sh" ] || _abort_install "安装包不完整（缺少 lib/common.sh），请重新下载"
OLD_DIR="/data/adb/modules/bypass_charger"
MODULE_DIR="$OLD_DIR"
. "$MODPATH/lib/common.sh"

_print "──────────────────────────────"
_print "自动旁路供电 · 机型适配检测（全程只读）"

# ---------- 3. 安装前只读机型硬检测 ----------
# 全程只读，绝不写任何充电节点（升级时旧守护可能仍在运行，避免并发写死锁）
NODE=""
if [ -f "$FORCE_FLAG" ]; then
  _print "⚠ 检测到 allow_unsupported，跳过机型检测（强制安装）"
else
  # 优先采纳已验证缓存（新路径 + 旧版 v10.x 路径）
  for _cf in "$NODE_CACHE" "$OLD_DIR/node.path"; do
    if [ -z "$NODE" ] && [ -f "$_cf" ]; then
      _c=$(read_line "$_cf")
      [ -n "$_c" ] && [ -e "$_c" ] && node_path_ok "$_c" && NODE="$_c"
    fi
  done

  # 正式探测，最多 3 次（防开机早期 sysfs 瞬时未就绪）
  _try=0
  while [ -z "$NODE" ] && [ "$_try" -lt 3 ]; do
    _try=$((_try + 1))
    NODE=$(find_control_node)
    [ -z "$NODE" ] && [ "$_try" -lt 3 ] && sleep 2
  done

  if [ -z "$NODE" ]; then
    _print "✗ 未找到充电控制节点（smart_night / night_charging）"
    _print "  本模块仅适用于带厂商夜间充电控制节点的小米/红米机型"
    _print "  自助排查命令："
    _print "    find /sys/devices /sys/class -maxdepth 8 -name smart_night -o -name night_charging"
    _print "  若确认机型支持，可创建 $FORCE_FLAG 后重装跳过检测"
    _abort_install "未检测到可用充电控制节点，本机型暂不支持"
  fi

  _val=$(read_line "$NODE")
  [ -n "$_val" ] || _abort_install "控制节点读不出值（$NODE），判定为不可用"

  if ! node_writable "$NODE"; then
    _print "✗ 节点存在但不可写：$NODE（权限 $(stat -c '%a' "$NODE" 2>/dev/null)）"
    _abort_install "充电控制节点不可写，本机型无法使用旁路供电"
  fi
  _print "✓ 控制节点：$NODE（当前值 $_val，可写）"
fi

# ---------- 4. 精确/兼容模式提示 ----------
if [ -n "$NODE" ]; then
  _soc=$(resolve_soc_limit_node "$NODE" 2>/dev/null)
  _sc=$(resolve_smart_chg_node "$NODE" 2>/dev/null)
  _sc_nav=""
  [ -z "$_soc" ] && [ -z "$_sc" ] && _sc_nav=$(resolve_smart_chg_nav_node "$NODE" 2>/dev/null)
  if [ -n "$_soc" ]; then
    _print "✓ 检测到可用 soc_limit → 【精确模式】1–100% 全部阈值 + 高温保护可用"
  elif [ -n "$_sc" ]; then
    _print "✓ 检测到 Surge MCA smart_chg → 【精确模式】1–100% 全部阈值 + 高温保护可用"
  elif [ -n "$_sc_nav" ]; then
    _print "✓ 检测到小米 smart_chg (bit1) → 【精确模式】1–100% 全部阈值 + 高温保护可用"
  elif [ -e "${NODE%/*}/soc_limit" ]; then
    _print "⚠ soc_limit 存在但不可写 → 将自动退回【兼容模式】（最低 80%）"
  else
    _print "✓ 未检测到精确上限节点 → 【兼容模式】（阈值最低 80%）"
  fi
  ensure_dirs
  printf '%s\n' "$NODE" > "$NODE_CACHE" 2>/dev/null
  chmod 644 "$NODE_CACHE" 2>/dev/null
  rm -f "$HW_CACHE" 2>/dev/null
fi

# ---------- 5. 首次安装记录出厂原始值，供卸载还原 ----------
if [ -n "$NODE" ] && node_path_ok "$NODE" && [ ! -f "$ORIG_ENV_FILE" ]; then
  ensure_dirs
  _val=$(read_line "$NODE")
  _mode=$(stat -c '%a' "$NODE" 2>/dev/null)
  [ -z "$_val" ] && _val=0
  [ -z "$_mode" ] && _mode=644
  _soc_f="${NODE%/*}/soc_limit"
  if [ -e "$_soc_f" ] && node_path_ok "$_soc_f"; then
    _soc_v=$(read_line "$_soc_f")
    printf 'ORIG_NODE=%s\nORIG_NIGHT_VAL=%s\nORIG_NIGHT_MODE=%s\nORIG_SOC_FILE=%s\nORIG_SOC_VAL=%s\n' \
      "$NODE" "$_val" "$_mode" "$_soc_f" "$_soc_v" > "$ORIG_ENV_FILE" 2>/dev/null
  else
    printf 'ORIG_NODE=%s\nORIG_NIGHT_VAL=%s\nORIG_NIGHT_MODE=%s\n' \
      "$NODE" "$_val" "$_mode" > "$ORIG_ENV_FILE" 2>/dev/null
  fi
  chmod 644 "$ORIG_ENV_FILE" 2>/dev/null
  _print "✓ 已记录出厂节点状态，卸载时自动还原"
fi

# ---------- 6. 配置初始化 / 从旧版 config.sh 无缝迁移 ----------
ensure_dirs
if [ -f "$CONF_FILE" ]; then
  _print "✓ 已保留现有配置（$CONF_FILE）"
elif [ -f "$LEGACY_CONF_FILE" ] || [ -f "$OLD_DIR/config.sh" ]; then
  ensure_config
  _print "✓ 已自动迁移旧版阈值与定时配置（并升级至零轮询事件驱动）"
else
  ensure_config
  _print "✓ 首次安装，默认配置（80% 停充 / 75% 恢复，事件驱动零轮询）"
fi
# 确认新版 config.conf 就绪后，清理旧版 v10.x 遗留的废弃 config.sh，避免误导
if [ -f "$CONF_FILE" ] && [ -s "$CONF_FILE" ]; then
  rm -f "$LEGACY_CONF_FILE" "$OLD_DIR/config.sh" 2>/dev/null
fi

# ---------- 7. 升级热生效（无需重启，兼容临时 root 设备）----------
if [ -f "$OLD_DIR/module.prop" ]; then
  _print "──────────────────────────────"
  _print "检测到已安装旧版本，执行「升级立即生效」"

  # 7.1 先停新版全部服务
  stop_all_services

  # 7.2 兼容清理旧版 v10.x 遗留进程（先看护 → 再监听 → 再旧守护 → 再孤儿 logcat）
  for _lf in "$OLD_DIR/.supervise.lock/pid" "$DATA_DIR/.watch.lock/pid"; do
    if [ -f "$_lf" ]; then
      _p=$(read_line "$_lf")
      kill_tree_if "$_p" "*supervise.sh*" || kill_tree_if "$_p" "*watch.sh*"
    fi
  done
  for _lf in "$OLD_DIR/daemon.pid" "$OLD_DIR/.lock/pid"; do
    if [ -f "$_lf" ]; then
      _p=$(read_line "$_lf")
      if pid_is_legacy_daemon "$_p"; then
        kill "$_p" 2>/dev/null
        _i=0
        while [ -d "$PROC_ROOT/$_p" ] && [ "$_i" -lt 15 ]; do
          sleep 0.2; _i=$((_i + 1))
        done
        [ -d "$PROC_ROOT/$_p" ] && pid_is_legacy_daemon "$_p" && kill_tree "$_p"
      fi
    fi
  done
  sweep_logcat

  # 兜底复位节点（防止旧进程强杀后残留旁路）
  [ -n "$NODE" ] && restore_nodes "$NODE"
  sleep 0.5

  # 7.3 清理旧版废弃文件、旧日志与锁目录
  rm -rf "$OLD_DIR/.lock" "$OLD_DIR/.supervise.lock" "$DATA_DIR/.watch.lock" 2>/dev/null
  rm -f "$OLD_DIR/auto_bypass.sh" "$OLD_DIR/watch.sh" "$OLD_DIR/common.sh" \
        "$OLD_DIR/daemon.pid" "$OLD_DIR/.stop" "$OLD_DIR/.node_lock" \
        "$OLD_DIR/node.path" "$OLD_DIR/bypass.log" "$OLD_DIR/webui.log" \
        "$DATA_DIR/.plugged" 2>/dev/null

  # 7.4 铺入新版本代码（旧进程已全停，避免覆盖运行中脚本）
  cp -a "$MODPATH/." "$OLD_DIR/"
  chmod 0755 "$OLD_DIR/bypassd.sh" "$OLD_DIR/supervise.sh" "$OLD_DIR/service.sh" \
             "$OLD_DIR/webui.sh" "$OLD_DIR/uninstall.sh" 2>/dev/null

  # 7.5 按配置决定是否立即拉起（关闭状态不启进程，保持零耗电）
  load_config "$CONF_FILE"
  if [ "$ENABLED" != "1" ]; then
    _print "✓ 模块当前处于关闭状态，未启动后台进程"
  else
    rm -f "$STOP_FLAG" 2>/dev/null
    clear_override
    start_all_services
    _print "✓ 已热启动新版本事件驱动守护（无需重启设备）"
  fi
fi

_print "──────────────────────────────"
