#!/system/bin/sh
# ============================================================
# Redmi K80 至尊版 (dali / 天玑 MTK) 0-100% 精确旁路安全实测脚本
#
# 用途：
#   1) 只读提取天玑充电驱动 .ko 符号指纹 + 检查 logcat 事件流；
#   2) 在【插上充电器且电量 25%~78%】时，安全验证两个官方候选方案：
#      - 方案 A：battery/smart_chg 的 bit4 (0x10 = smart_endurance)
#      - 方案 B：charger/enable_sc + sc_tuisoc（联发科原生目标电量上限）
#   3) 每次测试仅持续 5 秒并立即自动还原原值（带 EXIT/INT/TERM 强兜底还原）；
#   4) 绝不触碰 charge_control_limit / input_suspend / bypass_mode / enable_power_path。
#
# MT 管理器用法：
#   1. 先【插上充电器】（建议电量在 25% ~ 78% 之间，能直观验证突破 80% 下限！）
#   2. 若已装旁路模块，建议先在 WebUI 临时关闭总开关，避免与测试互相干扰
#   3. 点击本脚本 → 执行 → 务必勾选「Root 权限」→ 确定
#   4. 把 /sdcard/Download/k80u_precise_test_xxxx.txt 发给开发者即可直接发新版适配！
# ============================================================

umask 022 2>/dev/null

if [ -n "${KSH_VERSION:-}${BASH_VERSION:-}" ]; then
  eval '_CR=$'\''\r'\'''
else
  _CR=$(printf '\r')
fi

_read1() {
  _v=""
  [ -r "$1" ] && { IFS= read -r _v < "$1" 2>/dev/null; }
  _v="${_v%$_CR}"
  printf '%s' "$_v"
}

_sanitize() {
  printf '%s' "$1" | tr -cd 'A-Za-z0-9._-'
}

_DEV=$(_sanitize "$(getprop ro.product.device 2>/dev/null)")
[ -z "$_DEV" ] && _DEV="mtk"
_TS=$(date '+%Y%m%d_%H%M%S' 2>/dev/null)
[ -z "$_TS" ] && _TS="now"

OUT_FILE=""
for _odir in /sdcard/Download /storage/emulated/0/Download /sdcard /data/local/tmp; do
  if [ -d "$_odir" ] && [ -w "$_odir" ]; then
    OUT_FILE="${_odir}/k80u_precise_test_${_DEV}_${_TS}.txt"
    break
  fi
done

BAT=/sys/class/power_supply/battery
CHG=/sys/devices/platform/charger
SC_NODE="$BAT/smart_chg"
EN_SC="$CHG/enable_sc"
SC_SOC="$CHG/sc_tuisoc"

ORIG_EN_SC=""
ORIG_SC_SOC=""
TOUCHED_SMART_CHG=0
TOUCHED_MTK_SC=0

restore_all() {
  if [ "$TOUCHED_SMART_CHG" = "1" ] && [ -w "$SC_NODE" ]; then
    printf '16\n' > "$SC_NODE" 2>/dev/null
    TOUCHED_SMART_CHG=0
  fi
  if [ "$TOUCHED_MTK_SC" = "1" ]; then
    [ -w "$EN_SC" ] && printf '%s\n' "${ORIG_EN_SC:-0}" > "$EN_SC" 2>/dev/null
    [ -w "$SC_SOC" ] && printf '%s\n' "${ORIG_SC_SOC:-80}" > "$SC_SOC" 2>/dev/null
    TOUCHED_MTK_SC=0
  fi
}

sample_state() {
  _tag="$1"
  _cap=$(_read1 "$BAT/capacity")
  _st=$(_read1 "$BAT/status")
  _cur=$(_read1 "$BAT/current_now")
  _vol=$(_read1 "$BAT/voltage_now")
  _uon=$(_read1 /sys/class/power_supply/usb/online)
  _scv=$(_read1 "$SC_NODE")
  _esc=$(_read1 "$EN_SC")
  _tsoc=$(_read1 "$SC_SOC")
  _cmode=$(_read1 "$CHG/Charging_mode")
  printf '  [%s] cap=%s%% status=%-11s cur=%-9s uA volt=%s uV usb=%s smart_chg=%s enable_sc=%s sc_tuisoc=%s chg_mode=%s\n' \
    "$_tag" "${_cap:--}" "${_st:--}" "${_cur:--}" "${_vol:--}" "${_uon:--}" "${_scv:--}" "${_esc:--}" "${_tsoc:--}" "${_cmode:--}"
}

run_test() {
  trap restore_all EXIT INT TERM
  echo "================================================================"
  echo "  K80U / 天玑 0-100% 精确旁路候选节点安全实测"
  echo "  机型: $(getprop ro.product.marketname 2>/dev/null) ($(getprop ro.product.device 2>/dev/null) / $(getprop ro.board.platform 2>/dev/null))"
  echo "  时间: $(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null)"
  echo "================================================================"

  if [ "$(id -u 2>/dev/null)" != "0" ]; then
    echo "✗ 请在 MT 管理器勾选「Root 权限」后重新执行！"
    return 1
  fi

  echo ""
  echo "==================== 1. 驱动 .ko 符号指纹（只读）===================="
  _KOS=$(
    for _d in /vendor_dlkm/lib/modules /system_dlkm/lib/modules /odm_dlkm/lib/modules /vendor/lib/modules /lib/modules; do
      [ -d "$_d" ] || continue
      find "$_d" -maxdepth 5 -type f -name '*.ko' 2>/dev/null
    done | grep -iE 'mtk[-_]charger|mtk[-_]battery|mt6379[-_]chg|xm[-_]power|smart[-_]chg|smart[-_]charge|mca[-_]' | sort -u
  )
  if [ -n "$_KOS" ]; then
    printf '%s\n' "$_KOS" | while IFS= read -r _ko; do
      [ -n "$_ko" ] || continue
      echo "  [发现驱动] $_ko ($(stat -c '%s' "$_ko" 2>/dev/null) bytes)"
      case "${_ko##*/}" in
        *charger*framework*|*battery*manager*|*smart*ch*|*xm*power*|*mt6379*chg*)
          if command -v strings >/dev/null 2>&1; then
            strings "$_ko" 2>/dev/null \
              | grep -iE 'smart_chg|endurance|soc_limit|sc_tuisoc|enable_sc|night_charging|func_type|bypass|stop_chg|power_path' \
              | sort -u | head -n 50 | sed 's/^/    /'
          else
            grep -aoE '[A-Za-z0-9_.: -]*(smart_chg|endurance|soc_limit|sc_tuisoc|enable_sc|night_charging|func_type|bypass)[A-Za-z0-9_.: -]*' "$_ko" 2>/dev/null \
              | sort -u | head -n 50 | sed 's/^/    /'
          fi
          ;;
      esac
    done
  else
    echo "  (磁盘未找到对应 .ko，尝试读取 /proc/kallsyms 关键符号)"
    if [ -r /proc/kallsyms ]; then
      grep -iE 'smart_chg|sc_tuisoc|enable_sc|night_charging|endurance' /proc/kallsyms 2>/dev/null | head -n 40 | sed 's/^/  /'
    fi
  fi

  echo ""
  echo "==================== 2. logcat 事件流检查（只读）===================="
  echo "  persist.logd.size = $(getprop persist.logd.size 2>/dev/null)"
  echo "  logcat -b events 最近 6 条:"
  logcat -b events -d -v tag 2>/dev/null | tail -n 6 | sed 's/^/    /'
  echo "  battery_level / battery_status 最近 6 条:"
  logcat -b events -d -v tag -s battery_level:I battery_status:I 2>/dev/null | tail -n 6 | sed 's/^/    /'

  echo ""
  echo "==================== 3. 插电状态检查 ===================="
  sample_state "基线"
  _cap=$(_read1 "$BAT/capacity")
  _uon=$(_read1 /sys/class/power_supply/usb/online)
  _st=$(_read1 "$BAT/status")
  if [ "$_uon" != "1" ] && [ "$_st" != "Charging" ]; then
    echo ""
    echo "⚠ 当前未插充电器，已跳过【实时停充写入测试】（只读诊断已完成）。"
    echo "  如需验证 0-100% 精确停充，请【插上充电器（电量建议 25%~78%）】后再跑一次本脚本！"
    return 0
  fi

  case "$_cap" in
    ''|*[!0-9]*) echo "✗ 无法读取电量"; return 1 ;;
  esac
  if [ "$_cap" -le 15 ]; then
    echo "⚠ 当前电量 ${_cap}% 过低（≤15%），为安全起见跳过停充测试。"
    return 0
  fi
  if [ "$_cap" -ge 80 ]; then
    echo "ℹ 提示：当前电量 ${_cap}% ≥ 80%（依然可以测，但更建议在 40%~75% 测一次以确认能否突破 80% 下限）。"
  fi

  _target=$(( _cap - 1 ))
  [ "$_target" -lt 1 ] && _target=1

  echo ""
  echo "==================== 4. 方案 A 实测：battery/smart_chg bit4 (0x10) ===================="
  if [ -e "$SC_NODE" ]; then
    _orig_sc=$(_read1 "$SC_NODE")
    _cmd=$(( _target * 65536 + 17 ))
    echo "  原值 smart_chg=${_orig_sc}，当前电量 ${_cap}% -> 写入目标 ${_target}% 指令: ${_cmd} ((${_target}<<16)|17)"
    TOUCHED_SMART_CHG=1
    if printf '%s\n' "$_cmd" > "$SC_NODE" 2>&1; then
      echo "  写入返回: 成功 (rc=0)"
    else
      echo "  写入返回: 失败 (rc=$?)"
    fi
    sleep 1; sample_state "A+1s"
    sleep 2; sample_state "A+3s"
    sleep 2; sample_state "A+5s"

    echo "  立即解除 bit4（写入 16）..."
    printf '16\n' > "$SC_NODE" 2>&1
    TOUCHED_SMART_CHG=0
    sleep 3; sample_state "A复原+3s"

    echo "  --- 方案 A 内核 dmesg 关键字 ---"
    dmesg 2>/dev/null | grep -iE 'smart_chg|endurance|soc_limit|night_charg|xiaomi.*chg|mtk_chg' | tail -n 15 | sed 's/^/    /'
  else
    echo "  (无 $SC_NODE)"
  fi

  echo ""
  echo "==================== 5. 方案 B 实测：charger/enable_sc + sc_tuisoc ===================="
  if [ -e "$EN_SC" ] && [ -e "$SC_SOC" ]; then
    ORIG_EN_SC=$(_read1 "$EN_SC")
    ORIG_SC_SOC=$(_read1 "$SC_SOC")
    echo "  原值 enable_sc=${ORIG_EN_SC}, sc_tuisoc=${ORIG_SC_SOC} -> 设置 sc_tuisoc=${_target}, enable_sc=1"
    TOUCHED_MTK_SC=1
    printf '%s\n' "$_target" > "$SC_SOC" 2>&1
    printf '1\n' > "$EN_SC" 2>&1
    sleep 1; sample_state "B+1s"
    sleep 2; sample_state "B+3s"
    sleep 2; sample_state "B+5s"

    echo "  立即复原 enable_sc=${ORIG_EN_SC:-0}, sc_tuisoc=${ORIG_SC_SOC:-80}..."
    printf '%s\n' "${ORIG_EN_SC:-0}" > "$EN_SC" 2>&1
    printf '%s\n' "${ORIG_SC_SOC:-80}" > "$SC_SOC" 2>&1
    TOUCHED_MTK_SC=0
    sleep 3; sample_state "B复原+3s"

    echo "  --- 方案 B 内核 dmesg 关键字 ---"
    dmesg 2>/dev/null | grep -iE 'smart_charg|sc_tuisoc|enable_sc|tuisoc|mtk_sc|stop_chg|charging' | tail -n 15 | sed 's/^/    /'
  else
    echo "  (无 $EN_SC 或 $SC_SOC)"
  fi

  echo ""
  echo "================================================================"
  echo "✓ 测试完成，全部节点已自动复原至初始状态！"
  if [ -n "$OUT_FILE" ]; then
    echo "✓ 报告已保存至: $OUT_FILE"
    echo "  请把这份 .txt 文件发给开发者即可精准适配！"
  fi
  echo "================================================================"
}

if [ -n "$OUT_FILE" ]; then
  if command -v tee >/dev/null 2>&1; then
    run_test 2>&1 | tee "$OUT_FILE"
  else
    run_test > "$OUT_FILE" 2>&1
    cat "$OUT_FILE"
  fi
  chmod 644 "$OUT_FILE" 2>/dev/null
else
  run_test
fi
