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

  # 开机是新的生命周期，清掉上次遗留的「手动停止」标记，确保守护正常拉起
  rm -f "$MODDIR/.stop" 2>/dev/null

  # 交给看护：它负责拉起守护、并在守护意外退出后自动重启
  exec sh "$MODDIR/supervise.sh"
) &
