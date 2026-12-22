#!/system/bin/sh
# ============================================================
# 充电控制节点全面探测脚本（MT 管理器一键执行 · 纯只读 0 风险）
#
# 用途：
#   适配新机型（如 Redmi K80 至尊版 / 天玑 / 骁龙 / 玄戒 / 澎湃 MCA 等）
#   发掘可实现 0–100% 精确停充与硬件旁路的控制节点与内核驱动协议。
#
# 安全性：
#   - 全程 100% 只读，绝不向任何 /sys 充电节点写入数据；
#   - 自动跳过 reset / shipmode / reboot / crash 等敏感触发文件；
#   - 自动保存完整报告至 /sdcard/Download/，方便直接发给开发者分析。
#
# MT 管理器用法：
#   点击本脚本 → 选择「执行」→ 务必勾选「Root 权限」→ 确定
#   （建议在【插上充电器】的状态下执行一次，可同时采集真实充电仲裁信息）
# ============================================================

umask 022 2>/dev/null

# 零 fork 准备控制字符（避开 Android toybox tr 把 \r 当字面字符 r 的坑）
if [ -n "${KSH_VERSION:-}${BASH_VERSION:-}" ]; then
  eval '_CR=$'\''\r'\''; _TAB=$'\''\t'\'''
else
  _CR=$(printf '\r')
  _TAB=$(printf '\t')
fi

# ---------- 辅助函数（兼容 Android mksh / toybox / busybox）----------

_get_prop() {
  _v=$(getprop "$1" 2>/dev/null)
  _v="${_v%$_CR}"
  printf '%s' "$_v"
}

_sanitize() {
  printf '%s' "$1" | tr -cd 'A-Za-z0-9._-'
}

# 判断 basename 是否属于不可误触的危险/无意义 sysfs 文件
_is_skip_name() {
  case "$1" in
    uevent|modalias|driver_override|waiting_supplier|supplier:*|consumer:*|\
    *reset*|*shipmode*|*reboot*|*crash*|*panic*|*dump*|*trigger*|\
    *calib*|*erase*|*flash*|*burn*|*fw_update*|*upgrade*)
      return 0
      ;;
  esac
  return 1
}

# 零 fork 安全只读：最多读前 2 行、去回车、截断 120 字符，免疫阻塞与 tr 转义坑
_safe_read_val() {
  _f="$1"
  _perm="$2"
  R_VAL=""
  case "$_perm" in
    *r*) ;;
    *) R_VAL="<不可读>"; return 0 ;;
  esac
  [ -r "$_f" ] || { R_VAL="<无权限>"; return 0; }
  _l1=""; _l2=""
  {
    IFS= read -r _l1
    IFS= read -r _l2
  } < "$_f" 2>/dev/null
  _l1="${_l1%$_CR}"
  _l2="${_l2%$_CR}"
  if [ -n "$_l2" ]; then
    R_VAL="${_l1} | ${_l2}"
  else
    R_VAL="$_l1"
  fi
  [ -z "$R_VAL" ] && R_VAL="<空>"
  if [ "${#R_VAL}" -gt 120 ]; then
    R_VAL="$(printf '%.117s' "$R_VAL")..."
  fi
}

# 判断真实内核权限位是否可写（规避 Root CAP_DAC_OVERRIDE 假阳性）
_perm_tag() {
  case "$1" in
    *w*) R_TAG='[可写]' ;;
    *)   R_TAG='[只读]' ;;
  esac
}

# 路径去重（按 readlink -f 实际目录去重，避免重复输出同一目录）
_SEEN_DIRS=""
_mark_dir_seen() {
  _real=$(readlink -f "$1" 2>/dev/null)
  [ -z "$_real" ] && _real="$1"
  case ":$_SEEN_DIRS:" in
    *":$_real:"*) return 1 ;;
  esac
  _SEEN_DIRS="${_SEEN_DIRS}:${_real}"
  return 0
}

# 打印单个节点详情：状态、权限、路径、当前值
_print_node() {
  _p="$1"
  _base="${_p##*/}"
  _is_skip_name "$_base" && return 0
  [ -e "$_p" ] || return 0
  [ -d "$_p" ] && return 0
  _perm=$(stat -c '%A' "$_p" 2>/dev/null)
  [ -z "$_perm" ] && _perm="----------"
  _perm_tag "$_perm"
  _safe_read_val "$_p" "$_perm"
  printf '  %s %-10s %-66s = %s\n' "$R_TAG" "$_perm" "$_p" "$R_VAL"
}

# 遍历一个目录内全部直接属性文件（不跟随目录符号链接，杜绝循环）
# $1=目录路径 $2=模式(all|writable)
_dump_dir_attrs() {
  _dir="$1"
  _mode="${2:-all}"
  [ -d "$_dir" ] || return 0
  _real=$(readlink -f "$_dir" 2>/dev/null)
  [ -n "$_real" ] && [ "$_real" != "$_dir" ] && echo "  -> 实际路径: $_real"
  _any=0
  for _f in "$_dir"/*; do
    [ -e "$_f" ] || continue
    [ -d "$_f" ] && continue
    [ -L "$_f" ] && continue
    _base="${_f##*/}"
    _is_skip_name "$_base" && continue
    _perm=$(stat -c '%A' "$_f" 2>/dev/null)
    if [ "$_mode" = "writable" ]; then
      case "$_perm" in *w*) ;; *) continue ;; esac
    fi
    _any=1
    _perm_tag "$_perm"
    _safe_read_val "$_f" "$_perm"
    printf '  %s %-10s %-34s = %s\n' "$R_TAG" "$_perm" "$_base" "$R_VAL"
  done
  [ "$_any" = "0" ] && echo "  (无可显示的节点)"
}

# ---------- 自动决定报告输出路径 ----------
_DEV=$(_sanitize "$(_get_prop ro.product.device)")
[ -z "$_DEV" ] && _DEV=$(_sanitize "$(_get_prop ro.product.model)")
[ -z "$_DEV" ] && _DEV="unknown"
_TS=$(date '+%Y%m%d_%H%M%S' 2>/dev/null)
[ -z "$_TS" ] && _TS="now"

OUT_FILE=""
for _odir in /sdcard/Download /storage/emulated/0/Download /sdcard /data/local/tmp; do
  if [ -d "$_odir" ] && [ -w "$_odir" ]; then
    OUT_FILE="${_odir}/bypass_probe_${_DEV}_${_TS}.txt"
    break
  fi
done

run_probe() {
  echo "================================================================"
  echo "  自动旁路供电 · 新机型精确充电节点全面探测工具（纯只读 0 风险）"
  echo "  采集时间: $(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null)"
  echo "================================================================"

  MY_UID=$(id -u 2>/dev/null)
  if [ "$MY_UID" != "0" ]; then
    echo ""
    echo "⚠⚠⚠ 警告：当前不是 Root 权限（uid=${MY_UID:-?}）！"
    echo "⚠⚠⚠ 大量充电节点与内核模块将被隐藏或拒绝访问，结果不完整！"
    echo "⚠⚠⚠ 请在 MT 管理器点击脚本 → 执行 → 勾选「Root 权限」后重跑！"
    echo ""
  fi

  echo ""
  echo "==================== 1. 机型、芯片与系统信息 ===================="
  echo "marketname   = $(_get_prop ro.product.marketname)"
  echo "model        = $(_get_prop ro.product.model)"
  echo "device       = $(_get_prop ro.product.device)"
  echo "brand        = $(_get_prop ro.product.brand) / $(_get_prop ro.product.manufacturer)"
  echo "board        = $(_get_prop ro.board.platform)"
  echo "hardware     = $(_get_prop ro.hardware)"
  echo "soc          = $(_get_prop ro.soc.manufacturer) / $(_get_prop ro.soc.model)"
  echo "kernel       = $(uname -r 2>/dev/null)"
  echo "android      = $(_get_prop ro.build.version.release) (SDK $(_get_prop ro.build.version.sdk))"
  echo "os           = $(_get_prop ro.mi.os.version.name) / $(_get_prop ro.miui.ui.version.name)"
  echo "incremental  = $(_get_prop ro.build.version.incremental)"
  echo "uid / selinux= ${MY_UID:-?} / $(getenforce 2>/dev/null)"
  _rm="未知"
  [ -d /data/adb/ksu ] && _rm="KernelSU/SukiSU"
  [ -d /data/adb/ap ] && _rm="APatch"
  [ -d /data/adb/magisk ] && _rm="Magisk"
  echo "root_manager = $_rm"

  echo ""
  echo "==================== 2. 当前旁路模块状态（如已安装）===================="
  if [ -f /data/adb/modules/bypass_charger/webui.sh ]; then
    echo "[webui.sh status]"
    /system/bin/sh /data/adb/modules/bypass_charger/webui.sh status 2>&1
    echo "[state/hw.cache]"
    cat /data/adb/bypass_charger/state/hw.cache 2>/dev/null || echo "(无)"
    echo "[state/node.path]"
    cat /data/adb/bypass_charger/state/node.path 2>/dev/null || echo "(无)"
  else
    echo "(本机未安装 /data/adb/modules/bypass_charger)"
  fi

  echo ""
  echo "==================== 3. 电池与全部 power_supply 概览 ===================="
  echo "--- battery 核心遥测 ---"
  for _f in capacity status current_now voltage_now temp charge_type \
            constant_charge_current constant_charge_current_max \
            constant_charge_voltage charge_control_limit charge_control_limit_max \
            charge_control_end_threshold charge_control_start_threshold \
            input_suspend charging_enabled charge_enabled night_charging smart_chg soc_limit; do
    _print_node "/sys/class/power_supply/battery/$_f"
  done

  echo ""
  echo "--- 全部 power_supply 设备清单 ---"
  for _ps in /sys/class/power_supply/*; do
    [ -d "$_ps" ] || continue
    _name="${_ps##*/}"
    _t=""; _on=""; _st=""
    [ -r "$_ps/type" ] && { IFS= read -r _t < "$_ps/type" 2>/dev/null; _t="${_t%$_CR}"; }
    [ -r "$_ps/online" ] && { IFS= read -r _on < "$_ps/online" 2>/dev/null; _on="${_on%$_CR}"; }
    [ -r "$_ps/status" ] && { IFS= read -r _st < "$_ps/status" 2>/dev/null; _st="${_st%$_CR}"; }
    printf '  %-28s type=%-14s online=%-4s status=%s\n' "$_name" "${_t:--}" "${_on:--}" "${_st:--}"
  done

  echo ""
  echo "--- power_supply 中所有【可写】节点 ---"
  for _ps in /sys/class/power_supply/*; do
    [ -d "$_ps" ] || continue
    _name="${_ps##*/}"
    _has_w=0
    for _f in "$_ps"/*; do
      [ -e "$_f" ] || continue
      [ -d "$_f" ] && continue
      [ -L "$_f" ] && continue
      _base="${_f##*/}"
      _is_skip_name "$_base" && continue
      _perm=$(stat -c '%A' "$_f" 2>/dev/null)
      case "$_perm" in
        *w*)
          if [ "$_has_w" = "0" ]; then
            echo "  [power_supply/$_name]"
            _has_w=1
          fi
          _safe_read_val "$_f" "$_perm"
          printf '    [可写] %-10s %-34s = %s\n' "$_perm" "$_base" "$R_VAL"
          ;;
      esac
    done
  done

  echo ""
  echo "==================== 4. smart_charge 目录完整扫描 ===================="
  _sc_found=0
  for _d in \
    /sys/devices/platform/smart_charge \
    /sys/devices/platform/soc/soc:smart_charge \
    /sys/devices/platform/*smart_charge* \
    /sys/devices/platform/*/*smart_charge* \
    /sys/class/xm_power/charger/smart_charge \
    /sys/class/xm_power/*smart_charge* \
    /sys/class/xm_power/*/*smart_charge*
  do
    [ -d "$_d" ] || continue
    _mark_dir_seen "$_d" || continue
    _sc_found=1
    echo "[目录] $_d"
    _dump_dir_attrs "$_d" all
  done
  [ "$_sc_found" = "0" ] && echo "(未在常规路径发现 smart_charge 目录)"

  echo ""
  echo "==================== 5. 小米 Surge MCA (/sys/class/xm_power) 扫描 ===================="
  if [ -d /sys/class/xm_power ]; then
    for _d in \
      /sys/class/xm_power/charger/charge_interface \
      /sys/class/xm_power/charger/* \
      /sys/class/xm_power/* \
      /sys/class/xm_power/*/*
    do
      [ -d "$_d" ] || continue
      case "${_d##*/}" in
        power|subsystem|driver|of_node|device|firmware_node|charge_log|fg_master|fg_slave) continue ;;
      esac
      _mark_dir_seen "$_d" || continue
      _cnt=0
      for _f in "$_d"/*; do
        [ -f "$_f" ] && [ ! -L "$_f" ] || continue
        _base="${_f##*/}"
        _is_skip_name "$_base" && continue
        _cnt=1
        break
      done
      [ "$_cnt" = "0" ] && continue
      echo "[xm_power] $_d"
      case "$_d" in
        *charge_interface*|*smart*|*strategy*|*business*|*thermal*|*bypass*|*soc*|*limit*|*charger*)
          _dump_dir_attrs "$_d" all
          ;;
        *)
          _dump_dir_attrs "$_d" writable
          ;;
      esac
    done
  else
    echo "(无 /sys/class/xm_power 目录)"
  fi

  echo ""
  echo "==================== 6. 其它平台/厂商充电目录（qcom / mtk / oplus）===================="
  _other_any=0
  for _d in \
    /sys/class/qcom-battery \
    /sys/class/oplus_chg \
    /sys/class/oplus_chg/* \
    /sys/devices/platform/charger \
    /sys/devices/platform/mtk-charger \
    /sys/devices/platform/mtk_charger \
    /sys/devices/platform/*charger* \
    /sys/devices/platform/soc/*charger* \
    /sys/devices/platform/*mca_charge* \
    /sys/devices/platform/soc/*mca_charge* \
    /sys/devices/platform/*mca_smart* \
    /sys/devices/platform/soc/*mca_smart* \
    /sys/devices/platform/*xiaomi*chg* \
    /sys/devices/platform/soc/*xiaomi*chg* \
    /sys/devices/platform/*mtk*batt* \
    /sys/devices/platform/*mtk*chg*
  do
    [ -d "$_d" ] || continue
    case "${_d##*/}" in
      power|subsystem|driver|of_node|device|firmware_node) continue ;;
    esac
    _mark_dir_seen "$_d" || continue
    _other_any=1
    echo "[平台目录] $_d"
    _dump_dir_attrs "$_d" all
  done
  [ "$_other_any" = "0" ] && echo "(未发现未扫描的其它平台充电目录)"

  echo ""
  echo "==================== 7. 全局关键词深度搜索（0-100% 精确控制候选）===================="
  _KW='soc_limit|smart_chg|smart_night|night_charging|smart_batt|smart_fv|smart_ichg|smart_sic|charge_enable|charging_enable|chg_enable|input_suspend|suspend_status|stop_chg|bypass|charge_control_end|charge_control_start|endurance|mmi_charging_enable|battery_charging_enabled|batt_slate_mode|store_mode|cmd_discharging|en_chg|charge_disable|chg_disable|chg_ctl|wired_ctrl_limit|thermal_remove|ichg_limit|iin_limit|power_limit|stop_handle_charge|sc_tuisoc|enable_sc'
  _ALL_HITS=$(
    for _root in /sys/devices/platform /sys/devices/virtual/xm_power /sys/class/power_supply /sys/class/qcom-battery /sys/class/oplus_chg; do
      [ -d "$_root" ] || continue
      find "$_root" -maxdepth 6 -type f 2>/dev/null
    done | grep -iE "$_KW" | sort -u
  )
  if [ -n "$_ALL_HITS" ]; then
    printf '%s\n' "$_ALL_HITS" | while IFS= read -r _p; do
      [ -n "$_p" ] || continue
      _print_node "$_p"
    done
  else
    echo "(未搜索到匹配候选节点)"
  fi

  echo ""
  echo "==================== 8. 内核充电驱动 (.ko) 与控制协议指纹（只读）===================="
  echo "--- 已加载充电相关内核模块 (/proc/modules) ---"
  if [ -r /proc/modules ]; then
    awk '{print $1, $2}' /proc/modules 2>/dev/null | grep -iE 'chg|charg|batt|mca|xm_|smart|mtk_.*chr|mt63|pmic|fg|pd_|bms|psy|tcpc|buck|cp_' | sort
  else
    echo "(无法读取 /proc/modules)"
  fi

  echo ""
  echo "--- 磁盘充电驱动 .ko 位置 ---"
  _KO_LIST=$(
    for _kdir in /vendor_dlkm/lib/modules /system_dlkm/lib/modules /odm_dlkm/lib/modules /vendor/lib/modules /lib/modules; do
      [ -d "$_kdir" ] || continue
      find "$_kdir" -maxdepth 5 -type f -name '*.ko' 2>/dev/null
    done | grep -iE 'smart[-_]charge|smart[-_]chg|charge[-_]interface|mca[-_].*chg|mca[-_].*charge|mtk[-_]charger|mtk[-_]battery|xm[-_].*chg|xm[-_]power|xiaomi.*chg|qti[-_]battery[-_]charger|oplus[-_]chg|mt63.*chg' | sort -u
  )
  if [ -n "$_KO_LIST" ]; then
    printf '%s\n' "$_KO_LIST" | while IFS= read -r _ko; do
      _sz=$(stat -c '%s' "$_ko" 2>/dev/null)
      printf '  %-72s (%s bytes)\n' "$_ko" "${_sz:-?}"
    done
  else
    echo "(未在 dlkm/vendor 中找到独立充电 .ko，驱动可能已编入内核 Image)"
  fi

  echo ""
  echo "--- 关键驱动符号指纹（识别 smart_chg / soc_limit / endurance 支持情况）---"
  if [ -n "$_KO_LIST" ]; then
    printf '%s\n' "$_KO_LIST" | while IFS= read -r _ko; do
      case "${_ko##*/}" in
        *smart_charge*|*smart_chg*|*charge_interface*|*mtk_charger*|*mtk_battery*|*qti_battery_charger*|*xiaomi*chg*|*business_charger*)
          echo "  [符号] $_ko"
          if command -v strings >/dev/null 2>&1; then
            strings "$_ko" 2>/dev/null \
              | grep -iE 'smart_chg|smart_endurance|soc_limit|smart_night|night_chg|night_charging|charge_enable|input_suspend|bypass|stop_chg|endurance|chg_enable|charging_enable' \
              | sort -u | head -n 45 | sed 's/^/    /'
          else
            grep -aoE '[A-Za-z0-9_.-]*(smart_chg|smart_endurance|soc_limit|smart_night|night_charging|charge_enable|input_suspend|bypass|stop_chg|endurance)[A-Za-z0-9_.-]*' "$_ko" 2>/dev/null \
              | sort -u | head -n 45 | sed 's/^/    /'
          fi
          ;;
      esac
    done
  fi

  echo ""
  echo "==================== 9. 事件流与内核投票器（Votable）===================="
  echo "--- logcat -b events 电池事件流（最近 8 条）---"
  logcat -b events -d -v tag -s battery_level:I battery_status:I 2>/dev/null | tail -n 8
  echo "--- /sys/kernel/debug/votable（如有）---"
  if [ -d /sys/kernel/debug/votable ]; then
    ls /sys/kernel/debug/votable 2>/dev/null | tr '\n' ' '; echo ""
  else
    echo "(无或未挂载 debugfs)"
  fi

  echo ""
  echo "==================== 10. 自动适配诊断摘要 ===================="
  _found_soc=""
  _found_sc=""
  _found_mca=""
  _found_night=""
  _found_other=""

  for _p in $_ALL_HITS; do
    _b="${_p##*/}"
    _pm=$(stat -c '%A' "$_p" 2>/dev/null)
    case "$_pm" in *w*) _w="可写" ;; *) _w="只读" ;; esac
    case "$_b" in
      soc_limit)        _found_soc="${_found_soc}${_p} (${_w}, ${_pm}); " ;;
      smart_chg)        _found_sc="${_found_sc}${_p} (${_w}, ${_pm}); " ;;
      smart_night|night_charging) _found_night="${_found_night}${_p} (${_w}, ${_pm}); " ;;
      charge_enable)    _found_mca="${_found_mca}${_p} (${_w}, ${_pm}); " ;;
      input_suspend|charging_enabled|chg_enable|charge_control_end_threshold|battery_charging_enabled|mmi_charging_enable|stop_chg|bypass*|stop_handle_charge)
        [ "$_w" = "可写" ] && _found_other="${_found_other}${_p} (${_pm}); "
        ;;
    esac
  done

  echo "  1) soc_limit         : ${_found_soc:-无}"
  echo "  2) smart_chg         : ${_found_sc:-无}"
  echo "  3) charge_enable/MCA : ${_found_mca:-无}"
  echo "  4) smart_night/night : ${_found_night:-无}"
  echo "  5) 其它可写控制候选  : ${_found_other:-无}"
  echo ""
  if [ -n "$OUT_FILE" ]; then
    echo "✓ 完整报告已保存至: $OUT_FILE"
    echo "  请直接把这份 .txt 文件发给开发者，即可分析并适配 0–100% 精确旁路！"
  else
    echo "⚠ 未找到可写保存目录，请直接复制上方完整输出发给开发者。"
  fi
  echo "================================================================"
}

if [ -n "$OUT_FILE" ]; then
  if command -v tee >/dev/null 2>&1; then
    run_probe 2>&1 | tee "$OUT_FILE"
  else
    run_probe > "$OUT_FILE" 2>&1
    cat "$OUT_FILE"
  fi
  chmod 644 "$OUT_FILE" 2>/dev/null
else
  run_probe
fi
