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

  # 新开机是全新的生命周期：清除上次遗留的手动停止标记、旧开机计数与临时覆盖模式
  rm -f "$STOP_FLAG" "$BOOT_COUNT_FILE" 2>/dev/null
  clear_override

  # 若安装了控制中心伴生壳：开机首次解锁前（FBE BFU）用户 CE 加密存储尚未解密，
  # 单独起一个自退出等待器，在 CE 解锁（sys.user.0.ce_available=true）瞬间拉起零轮询哨兵，
  # 绝不阻塞旁路守护启动，无需进入 WebUI 即可直接使用控制中心快捷开关！
  if tile_app_installed_fast; then
    (
      escape_cgroup "$$"
      _w=0
      while :; do
        [ -f "$MODDIR/disable" ] && exit 0
        tile_app_installed_fast || exit 0
        _ce=$(getprop sys.user.0.ce_available 2>/dev/null)
        if [ "$_ce" = "true" ] || { [ -z "$_ce" ] && [ -d /data/media/0/Android ]; }; then
          if start_tile_bridge && tile_bridge_pid_fast; then
            exit 0
          fi
        fi
        if [ "$_w" -lt 60 ]; then
          sleep 2
        else
          sleep 10
        fi
        _w=$((_w + 1))
      done
    ) </dev/null >/dev/null 2>&1 3>&- 4>&- 6>&- 7>&- 8>&- 9>&- &
  fi

  if [ "$ENABLED" != "1" ]; then
    # 模块关闭时不启动旁路守护与 logcat，真正零耗电
    exit 0
  fi

  exec sh "$MODDIR/supervise.sh" </dev/null >/dev/null 2>&1
) &
