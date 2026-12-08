#!/system/bin/sh
# 启动器 —— 自动旁路供电（版本号见 module.prop，不在此写死）
# 作者: 爱哭的小女孩龍（酷安）
# 开机后等待系统就绪，再拉起守护进程；单实例由守护进程的 mkdir 锁保证。
MODDIR=${0%/*}
# 路径安全：$0 异常时 MODDIR 可能为 "" 或 "/"，rm -f "$MODDIR/.stop" 会落到根目录。
case "$MODDIR" in
  ""|/) MODDIR=/data/adb/modules/bypass_charger ;;
  */bypass_charger) ;;
  *) [ -d "$MODDIR" ] || MODDIR=/data/adb/modules/bypass_charger ;;
esac

(
  # 等待开机完成
  i=0
  while [ "$(getprop sys.boot_completed)" != "1" ] && [ $i -lt 120 ]; do
    sleep 2
    i=$((i + 1))
  done
  sleep 10

  # 模块总开关为 0（用户关闭）时不启动任何进程，关闭状态不耗电。
  # 只读解析 config，避免 source 外部文件；异常/缺失按启用处理。
  _conf=/data/adb/bypass_charger/config.sh
  _en=1
  [ -f "$_conf" ] && _en=$(sed -n 's/^ENABLED=\([0-9][0-9]*\).*/\1/p' "$_conf" | tail -1)
  [ -z "$_en" ] && _en=1
  if [ "$_en" = "0" ]; then
    exit 0
  fi

  # 开机是新的生命周期，清掉上次遗留的「手动停止」标记，确保守护正常拉起
  rm -f "$MODDIR/.stop" 2>/dev/null

  # 交给看护：它负责拉起守护、并在守护意外退出后自动重启
  exec sh "$MODDIR/supervise.sh"
) &
