#!/system/bin/sh
# ============================================================
# 自动旁路供电 —— 机型与运行状态只读诊断脚本（绝不写任何节点）
#
# 用法:
#   adb push tools/diag.sh /data/local/tmp/
#   adb shell "su -c 'sh /data/local/tmp/diag.sh'" > diag.txt
# ============================================================

MOD=/data/adb/modules/bypass_charger
DATA=/data/adb/bypass_charger

echo "=============================================================="
echo " 自动旁路供电 · 只读诊断报告"
echo " 生成时间: $(date '+%Y-%m-%d %H:%M:%S')"
echo " 执行身份: uid=$(id -u 2>/dev/null)"
echo "=============================================================="

echo
echo "########## 1. 设备与系统 ##########"
echo "model        = $(getprop ro.product.model)"
echo "device       = $(getprop ro.product.device)"
echo "board        = $(getprop ro.board.platform)"
echo "hardware     = $(getprop ro.hardware)"
echo "soc          = $(getprop ro.soc.manufacturer) / $(getprop ro.soc.model)"
echo "android      = $(getprop ro.build.version.release)"
echo "miui/hyperos = $(getprop ro.miui.ui.version.name) / $(getprop ro.mi.os.version.name)"
echo "kernel       = $(uname -r)"
echo "root         = KSU=$([ -d /data/adb/ksu ] && echo yes || echo no) Magisk=$([ -d /data/adb/magisk ] && echo yes || echo no) APatch=$([ -d /data/adb/ap ] && echo yes || echo no)"

echo
echo "########## 2. 模块与运行态 ##########"
if [ -d "$MOD" ]; then
  echo "模块已安装: $MOD"
  grep -E '^(version|versionCode)=' "$MOD/module.prop" 2>/dev/null
  echo "disable 标记: $([ -f "$MOD/disable" ] && echo 存在 || echo 无)"
  echo "--- 配置 ($DATA/config.conf) ---"
  cat "$DATA/config.conf" 2>/dev/null || echo "(无)"
  echo "--- 节点缓存 ($DATA/state/node.path) ---"
  cat "$DATA/state/node.path" 2>/dev/null || echo "(无)"
  echo "--- 运行目录 ($DATA/run) ---"
  ls -la "$DATA/run" 2>/dev/null || echo "(无)"
  echo "引擎状态: $(cat "$DATA/run/engine" 2>/dev/null || echo 未知)"
  echo "临时覆盖: $(cat "$DATA/run/override" 2>/dev/null || echo auto)"
  echo "高温暂停: $(cat "$DATA/run/thermal" 2>/dev/null || echo 0)"
  echo "--- 相关进程 ---"
  ps -A -o PID,PPID,STAT,ARGS 2>/dev/null | grep -E 'bypassd|supervise\.sh|battery_status:I|auto_bypass|watch\.sh' | grep -v grep || echo "(无运行中进程)"
  echo "--- webui.sh status ---"
  sh "$MOD/webui.sh" status 2>&1
  echo "--- bypass.log 末 60 行 ---"
  tail -n 60 "$DATA/bypass.log" 2>/dev/null || echo "(无日志)"
  echo "--- webui.log 末 20 行 ---"
  tail -n 20 "$DATA/webui.log" 2>/dev/null || echo "(无日志)"
else
  echo "模块未安装（$MOD 不存在）"
fi

echo
echo "########## 3. 事件流可用性（只读采样）##########"
echo "logd 状态: $(getprop init.svc.logd)"
logcat -b events -d -v tag -s battery_level:I battery_status:I 2>/dev/null | tail -n 10

echo
echo "########## 4. 电池与电源状态 ##########"
B=/sys/class/power_supply/battery
for f in capacity status current_now voltage_now temp charge_type charge_counter health; do
  [ -e "$B/$f" ] && printf '%-16s = %s\n' "$f" "$(cat "$B/$f" 2>&1)"
done
for p in usb/online usb/type wireless/online ac/online dc/online; do
  [ -e "/sys/class/power_supply/$p" ] && printf '%-16s = %s\n' "$p" "$(cat "/sys/class/power_supply/$p" 2>&1)"
done

echo
echo "########## 5. 充电控制节点 ##########"
for p in \
  /sys/devices/platform/smart_charge/smart_night \
  /sys/devices/platform/smart_charge/smart_chg \
  /sys/devices/platform/smart_charge/soc_limit \
  /sys/devices/platform/soc/soc:smart_charge/smart_night \
  /sys/devices/platform/soc/soc:smart_charge/smart_chg \
  /sys/devices/platform/soc/soc:smart_charge/soc_limit \
  /sys/class/xm_power/charger/charge_interface/charge_enable \
  /sys/class/power_supply/battery/night_charging \
  /sys/class/qcom-battery/night_charging \
  /sys/class/oplus_chg/battery/mmi_charging_enable \
  /sys/class/oplus_chg/common/chg_up_limit
do
  if [ -e "$p" ]; then
    printf '  %-58s = %-6s (%s)\n' "$p" "$(cat "$p" 2>&1)" "$(stat -c '%A' "$p" 2>/dev/null)"
  fi
done

echo
echo "########## 6. dumpsys battery ##########"
dumpsys battery 2>/dev/null

echo
echo "=============================================================="
echo " 诊断结束"
echo "=============================================================="
