#!/system/bin/sh
# ============================================================
# 充电控制节点安全复位脚本
# 仅复位安全节点（smart_night / night_charging -> 0, soc_limit -> 100），
# 刻意不碰 charge_control_limit / input_suspend（部分 MTK 机型充电中写会崩溃）。
# ============================================================

echo "======================================"
echo " 自动旁路供电 · 安全复位充电节点"
echo "======================================"

LOCK="/data/adb/bypass_charger/run/node.lock"
mkdir -p /data/adb/bypass_charger/run 2>/dev/null

reset_node() {
  _n="$1"; _v="$2"
  [ -e "$_n" ] || return 0
  printf '  %-55s <- %s' "$_n" "$_v"
  if command -v flock >/dev/null 2>&1; then
    if ( flock -n 9 && printf '%s\n' "$_v" > "$_n" 2>/dev/null ) 9>"$LOCK"; then
      echo "  [OK]"
    else
      echo "  [跳过/只读或锁忙]"
    fi
  else
    if printf '%s\n' "$_v" > "$_n" 2>/dev/null; then
      echo "  [OK]"
    else
      echo "  [写入失败/只读]"
    fi
  fi
}

echo "--- 1. 夜间充电开关复位为 0 ---"
for n in \
  /sys/devices/platform/smart_charge/smart_night \
  /sys/devices/platform/soc/soc:smart_charge/smart_night \
  /sys/class/power_supply/battery/night_charging \
  /sys/class/qcom-battery/night_charging
do
  reset_node "$n" 0
done

echo "--- 2. 精确充电上限复位为 100 ---"
for n in \
  /sys/devices/platform/smart_charge/soc_limit \
  /sys/devices/platform/soc/soc:smart_charge/soc_limit
do
  reset_node "$n" 100
done

echo "--- 3. 小米 smart_chg 解除上限（bit4 写 16，bit1 写 2）---"
for n in \
  /sys/devices/platform/smart_charge/smart_chg \
  /sys/devices/platform/soc/soc:smart_charge/smart_chg
do
  reset_node "$n" 16
done
for n in \
  /sys/class/power_supply/battery/smart_chg \
  /sys/class/qcom-battery/smart_chg
do
  reset_node "$n" 2
done

echo "--- 4. OPPO/一加/真我 oplus_chg_v2 节点复位 ---"
for n in \
  /sys/class/oplus_chg/battery/mmi_charging_enable \
  /sys/devices/virtual/oplus_chg/battery/mmi_charging_enable
do
  reset_node "$n" 1
done
for n in \
  /sys/class/oplus_chg/common/chg_up_limit \
  /sys/devices/virtual/oplus_chg/common/chg_up_limit
do
  reset_node "$n" "0,80,0,80,2"
done

echo
echo "复位完成。"
