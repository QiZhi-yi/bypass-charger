#!/system/bin/sh
# ============================================================
# service.sh —— 开机自启入口（Magisk / KernelSU / APatch）
# ============================================================

MODDIR=${0%/*}
case "$MODDIR" in
  ""|/) MODDIR=/data/adb/modules/bypass_charger ;;
  *) [ -d "$MODDIR" ] || MODDIR=/data/adb/modules/bypass_charger ;;
esac
MODULE_DIR="$MODDIR"
. "$MODDIR/lib/common.sh"

(
  # 等待系统完成开机
  _i=0
  while [ "$(getprop sys.boot_completed 2>/dev/null)" != "1" ] && [ "$_i" -lt 120 ]; do
    sleep 2
    _i=$((_i + 1))
  done
  sleep 8

  [ -f "$MODDIR/disable" ] && exit 0

  ensure_config
  load_config "$CONF_FILE"
  if [ "$ENABLED" != "1" ]; then
    # 模块关闭时不启动任何进程，真正零耗电
    exit 0
  fi

  # 新开机是全新的生命周期：清除上次遗留的手动停止标记与临时覆盖模式
  rm -f "$STOP_FLAG" 2>/dev/null
  clear_override

  exec sh "$MODDIR/supervise.sh" </dev/null >/dev/null 2>&1
) &
