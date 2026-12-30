#!/system/bin/sh
# ============================================================
# uninstall.sh —— 卸载清理：停止服务、安全还原出厂节点与权限、清理数据
# ============================================================

case "$0" in
  */*) MODDIR=${0%/*} ;;
  *)   MODDIR=/data/adb/modules/bypass_charger ;;
esac
case "$MODDIR" in
  ""|/) MODDIR=/data/adb/modules/bypass_charger ;;
  *) [ -d "$MODDIR" ] || MODDIR=/data/adb/modules/bypass_charger ;;
esac
MODULE_DIR="$MODDIR"

if [ -f "$MODDIR/lib/common.sh" ]; then
  . "$MODDIR/lib/common.sh"
fi

# 1. 停止所有服务（新版 + 兼容旧版遗留）并卸载伴生壳（如有）
if type stop_all_services >/dev/null 2>&1; then
  stop_all_services
fi
if type uninstall_tile_apk >/dev/null 2>&1; then
  if tile_app_installed_strict; then
    uninstall_tile_apk
    echo "- 已卸载控制中心快捷开关应用并清理磁贴"
  else
    stop_tile_bridge
  fi
fi

# 2. 按 orig.env 安全还原出厂节点值与权限
ORIG_NODE=""
ORIG_SOC_FILE=""
ORIG_SOC_VAL=""

if [ -f "$ORIG_ENV_FILE" ]; then
  while IFS= read -r _line || [ -n "$_line" ]; do
    _line="${_line%$_CR}"
    case "$_line" in
      ORIG_NODE=*)       ORIG_NODE="${_line#ORIG_NODE=}" ;;
      ORIG_NIGHT_VAL=*)  ORIG_VAL="${_line#ORIG_NIGHT_VAL=}" ;;
      ORIG_NIGHT_MODE=*) ORIG_MODE="${_line#ORIG_NIGHT_MODE=}" ;;
      ORIG_SOC_FILE=*)   ORIG_SOC_FILE="${_line#ORIG_SOC_FILE=}" ;;
      ORIG_SOC_VAL=*)    ORIG_SOC_VAL="${_line#ORIG_SOC_VAL=}" ;;
    esac
  done < "$ORIG_ENV_FILE"

  if is_oplus_up_limit_node "$ORIG_NODE"; then
    case "$ORIG_VAL" in
      [0-9]*,[0-9]*,[0-9]*,[0-9]*,[0-9]*) ;;
      *) ORIG_VAL="0,80,0,80,2" ;;
    esac
  elif is_oplus_mmi_node "$ORIG_NODE"; then
    is_uint "$ORIG_VAL" || ORIG_VAL=1
  else
    is_uint "$ORIG_VAL" || ORIG_VAL=0
  fi
  case "$ORIG_MODE" in [0-7][0-7][0-7]|[0-7][0-7][0-7][0-7]) ;; *) ORIG_MODE=644 ;; esac

  if [ -n "$ORIG_NODE" ] && [ -e "$ORIG_NODE" ] && node_path_ok "$ORIG_NODE"; then
    chmod 0660 "$ORIG_NODE" 2>/dev/null
    write_node "$ORIG_NODE" "$ORIG_VAL"
    chmod "$ORIG_MODE" "$ORIG_NODE" 2>/dev/null
    echo "- 已还原充电节点 $ORIG_NODE = $ORIG_VAL（权限 $ORIG_MODE）"
  fi
else
  for _n in \
    "$SYS_ROOT/sys/class/power_supply/battery/night_charging" \
    "$SYS_ROOT/sys/class/qcom-battery/night_charging" \
    "$SYS_ROOT/sys/devices/platform/smart_charge/smart_night" \
    "$SYS_ROOT/sys/devices/platform/soc/soc:smart_charge/smart_night"
  do
    [ -e "$_n" ] && write_node "$_n" 0 && ORIG_NODE="$_n"
  done
  for _n in \
    "$SYS_ROOT/sys/class/oplus_chg/battery/mmi_charging_enable" \
    "$SYS_ROOT/sys/devices/virtual/oplus_chg/battery/mmi_charging_enable"
  do
    [ -e "$_n" ] && write_node "$_n" 1 && ORIG_NODE="$_n"
  done
  for _n in \
    "$SYS_ROOT/sys/class/oplus_chg/common/chg_up_limit" \
    "$SYS_ROOT/sys/devices/virtual/oplus_chg/common/chg_up_limit"
  do
    if [ -e "$_n" ] && read_fast "$_n"; then
      case "$RVAL" in 1,*) write_node "$_n" "0,80,0,80,2" ;; esac
    fi
  done
  echo "- 无原始记录，已按默认值复位充电控制节点"
fi

# 3. 精确模式兜底：无论有无 orig.env，都必须复位 soc_limit 与 Surge MCA smart_chg
is_uint "$ORIG_SOC_VAL" || ORIG_SOC_VAL=100
_soc_done=""
for _s in \
  "$ORIG_SOC_FILE" \
  "${ORIG_NODE:+${ORIG_NODE%/*}/soc_limit}" \
  "$SYS_ROOT/sys/devices/platform/smart_charge/soc_limit" \
  "$SYS_ROOT/sys/devices/platform/soc/soc:smart_charge/soc_limit"
do
  [ -n "$_s" ] && [ -e "$_s" ] && node_path_ok "$_s" || continue
  case "
$_soc_done
" in
    *"
$_s
"*) continue ;;
  esac
  write_node "$_s" "$ORIG_SOC_VAL"
  echo "- 已复位充电上限 $_s = $ORIG_SOC_VAL"
  _soc_done="$_soc_done
$_s"
done

_sc_done=""
for _sc in \
  "${ORIG_NODE:+${ORIG_NODE%/*}/smart_chg}" \
  "$SYS_ROOT/sys/devices/platform/smart_charge/smart_chg" \
  "$SYS_ROOT/sys/devices/platform/soc/soc:smart_charge/smart_chg" \
  "$SYS_ROOT/sys/class/power_supply/battery/smart_chg" \
  "$SYS_ROOT/sys/class/qcom-battery/smart_chg"
do
  [ -n "$_sc" ] && [ -e "$_sc" ] && node_path_ok "$_sc" || continue
  case "
$_sc_done
" in
    *"
$_sc
"*) continue ;;
  esac
  if smart_chg_endurance_on "$_sc"; then
    write_node "$_sc" 16
    echo "- 已解除 smart_chg bit4 上限 $_sc (0x10)"
  fi
  if smart_chg_nav_on "$_sc"; then
    write_node "$_sc" 2
    echo "- 已解除 smart_chg bit1 上限 $_sc (0x02)"
  fi
  _sc_done="$_sc_done
$_sc"
done

# 4. 删除数据与运行目录（白名单保护）
case "$DATA_DIR" in
  ""|/|/data|/data/adb|/system) ;;
  *) rm -rf "$DATA_DIR" 2>/dev/null; echo "- 已清理配置与运行数据：$DATA_DIR" ;;
esac
