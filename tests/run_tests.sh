#!/usr/bin/env bash
# ============================================================
# tests/run_tests.sh —— 自动化回归测试套件（完全沙箱隔离）
# ============================================================

set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PASS=0
FAIL=0
SKIP=0

ok()   { PASS=$((PASS + 1)); printf '  [PASS] %s\n' "$1"; }
fail() { FAIL=$((FAIL + 1)); printf '  [FAIL] %s\n' "$1"; }
skip() { SKIP=$((SKIP + 1)); printf '  [SKIP] %s\n' "$1"; }

assert_eq() {
  if [ "$1" = "$2" ]; then ok "$3"; else fail "$3 (got=[$1] want=[$2])"; fi
}
assert_contains() {
  case "$1" in
    *"$2"*) ok "$3" ;;
    *) fail "$3 (got=[$1] want-substr=[$2])" ;;
  esac
}

TMP_BASE=$(mktemp -d 2>/dev/null || mktemp -d -t bctest)
trap 'rm -rf "$TMP_BASE" 2>/dev/null' EXIT

echo "============================================================"
echo " 自动旁路供电 v11 · 自动化回归测试"
echo " 工作目录: $ROOT"
echo "============================================================"

# ------------------------------------------------------------
echo
echo "=== 1. LF 换行符与脚本 / JS 语法检查 ==="
# ------------------------------------------------------------
CR_BAD=0
while IFS= read -r f; do
  if LC_ALL=C grep -q $'\r' "$f" 2>/dev/null; then
    fail "包含 CR 换行符: $f"
    CR_BAD=1
  fi
done < <(find "$ROOT" -maxdepth 4 -type f \( -name '*.sh' -o -name '*.prop' -o -name '*.py' -o -name '*.html' -o -name '*.json' -o -name '*.yml' -o -name '*.md' -o -name 'update-binary' -o -name 'updater-script' \) ! -path '*/.git/*')
[ "$CR_BAD" = "0" ] && ok "全部文本与脚本均为纯 LF 换行符"

for f in lib/common.sh bypassd.sh supervise.sh service.sh webui.sh tile_bridge.sh customize.sh uninstall.sh tools/diag.sh tools/probe_charge_nodes.sh tools/reset.sh tools/test_mtk_precise.sh; do
  if sh -n "$ROOT/$f" 2>/dev/null && bash -n "$ROOT/$f" 2>/dev/null; then
    ok "语法通过: $f"
  else
    fail "语法报错: $f"
  fi
done

if command -v node >/dev/null 2>&1; then
  awk '/<script>/{flag=1;next}/<\/script>/{flag=0}flag' "$ROOT/webroot/index.html" > "$TMP_BASE/webui.js"
  if node --check "$TMP_BASE/webui.js" 2>/dev/null; then
    ok "WebUI 前端 JS 语法通过 (node --check)"
  else
    fail "WebUI 前端 JS 语法错误"
  fi
else
  skip "未检测到 node，跳过 JS 语法检查"
fi

# ------------------------------------------------------------
echo
echo "=== 2. 节点白名单、可写性、进程安全闸门 ==="
# ------------------------------------------------------------
SYS_SANDBOX="$TMP_BASE/sysroot"
DATA_SANDBOX="$TMP_BASE/data"
mkdir -p "$SYS_SANDBOX/sys/devices/platform/soc/soc:smart_charge" \
         "$SYS_SANDBOX/sys/class/power_supply/battery" \
         "$SYS_SANDBOX/sys/class/power_supply/usb" \
         "$DATA_SANDBOX"

printf '0\n' > "$SYS_SANDBOX/sys/devices/platform/soc/soc:smart_charge/smart_night"
printf '100\n' > "$SYS_SANDBOX/sys/devices/platform/soc/soc:smart_charge/soc_limit"
printf '80\n' > "$SYS_SANDBOX/sys/class/power_supply/battery/capacity"
printf 'Charging\n' > "$SYS_SANDBOX/sys/class/power_supply/battery/status"
printf '%s\n' '-2400000' > "$SYS_SANDBOX/sys/class/power_supply/battery/current_now"
printf '4150000\n' > "$SYS_SANDBOX/sys/class/power_supply/battery/voltage_now"
printf '335\n' > "$SYS_SANDBOX/sys/class/power_supply/battery/temp"
printf '1\n' > "$SYS_SANDBOX/sys/class/power_supply/usb/online"
printf 'USB_PD\n' > "$SYS_SANDBOX/sys/class/power_supply/usb/type"

# 构造只读文件测试 node_writable
RO_FILE="$SYS_SANDBOX/sys/devices/platform/soc/soc:smart_charge/ro_test"
printf '0\n' > "$RO_FILE"
chmod 444 "$RO_FILE"

export MODULE_DIR="$ROOT"
export BYPASS_DATA_DIR="$DATA_SANDBOX"
export BYPASS_SYS_ROOT="$SYS_SANDBOX"
# shellcheck source=../lib/common.sh
. "$ROOT/lib/common.sh"

# 节点白名单
node_path_ok "$SYS_SANDBOX/sys/devices/platform/soc/soc:smart_charge/smart_night" && ok "白名单允许 smart_night" || fail "白名单误拒 smart_night"
node_path_ok "$SYS_SANDBOX/sys/devices/platform/soc/soc:smart_charge/soc_limit"   && ok "白名单允许 soc_limit"   || fail "白名单误拒 soc_limit"
for badp in "" "/" "/data/adb/bypass_charger/config.conf" \
            "$SYS_SANDBOX/sys/../etc/smart_night" \
            "$SYS_SANDBOX/sys/class/power_supply/battery/charge_control_limit" \
            "$SYS_SANDBOX/sys/class/power_supply/battery/night_charging_mode"; do
  if node_path_ok "$badp"; then fail "白名单误放行: [$badp]"; else ok "白名单拒绝: [$badp]"; fi
done

# 写入防护（金丝雀）
CANARY="$TMP_BASE/canary"
printf 'SAFE\n' > "$CANARY"
if write_node "$CANARY" 1; then fail "非白名单 write_node 返回成功"; else ok "非白名单 write_node 被拒绝"; fi
assert_eq "$(cat "$CANARY")" "SAFE" "非白名单目标文件零写入"

# node_writable 权限位检查
node_writable "$SYS_SANDBOX/sys/devices/platform/soc/soc:smart_charge/smart_night" && ok "可写节点判定为可写" || fail "可写节点误判不可写"
if node_writable "$RO_FILE"; then fail "0444 只读节点被误判可写"; else ok "0444 只读节点被正确拒绝"; fi
chmod 644 "$RO_FILE"

# 节点探测
FOUND=$(resolve_control_node)
assert_eq "$FOUND" "$SYS_SANDBOX/sys/devices/platform/soc/soc:smart_charge/smart_night" "自动探测到 smart_night"
SOC_FOUND=$(resolve_soc_limit_node "$FOUND")
assert_eq "$SOC_FOUND" "$SYS_SANDBOX/sys/devices/platform/soc/soc:smart_charge/soc_limit" "自动探测到可写 soc_limit"

# kill_tree 安全闸门
_kt_called=0
kill() { _kt_called=1; }
pgrep() { _kt_called=1; }
for badpid in "" "abc" "0" "1" "2" "$$"; do
  if kill_tree "$badpid"; then fail "kill_tree 放行危险 PID=$badpid"; fi
done
unset -f kill pgrep
assert_eq "$_kt_called" "0" "kill_tree 拒绝空/非数字/0/1/2/自身且零调用"

# pid_is_daemon / pid_is_sleep cmdline 精准匹配（防 PID 复用误杀）
FAKE_PROC="$TMP_BASE/proc"
mkdir -p "$FAKE_PROC/20001" "$FAKE_PROC/20002" "$FAKE_PROC/20003" "$FAKE_PROC/20004" "$FAKE_PROC/20005" "$FAKE_PROC/20006"
printf 'sh\0%s/bypassd.sh\0' "$ROOT" > "$FAKE_PROC/20001/cmdline"
printf 'sh\0-c\0grep %s/bypassd.sh /tmp/x\0' "$ROOT" > "$FAKE_PROC/20002/cmdline"
printf '/system/bin/app_process64\0zygote\0' > "$FAKE_PROC/20003/cmdline"
printf 'audioserver\n' > "$FAKE_PROC/20004/comm"
printf 'hrtimer_nanosleep\n' > "$FAKE_PROC/20004/wchan"
printf '/system/bin/audioserver\0' > "$FAKE_PROC/20004/cmdline"
printf 'sh\n' > "$FAKE_PROC/20005/comm"
printf 'hrtimer_nanosleep\n' > "$FAKE_PROC/20005/wchan"
printf 'sh\0%s/bypassd.sh\0' "$ROOT" > "$FAKE_PROC/20005/cmdline"
printf 'sleep\n' > "$FAKE_PROC/20006/comm"
printf 'sleep\0180\0' > "$FAKE_PROC/20006/cmdline"
PROC_ROOT="$FAKE_PROC"
pid_is_daemon 20001 && ok "pid_is_daemon 匹配真实守护" || fail "pid_is_daemon 未匹配真实守护"
pid_is_daemon 20002 && fail "pid_is_daemon 误匹配含路径参数的无关 shell" || ok "pid_is_daemon 拒绝无关 shell"
pid_is_daemon 20003 && fail "pid_is_daemon 误匹配复用 PID 进程" || ok "pid_is_daemon 拒绝复用 PID 进程"
pid_is_sleep 20004 && fail "pid_is_sleep 误匹配复用 PID 的无关 nanosleep 系统进程" || ok "pid_is_sleep 拒绝无关 nanosleep 系统进程"
pid_is_sleep 20005 && ok "pid_is_sleep 正确识别 mksh 内建 sleep 守护子进程" || fail "pid_is_sleep 未识别 mksh 内建 sleep"
pid_is_sleep 20006 && ok "pid_is_sleep 正确识别独立 sleep 进程" || fail "pid_is_sleep 未识别独立 sleep"
PROC_ROOT="/proc"

# ------------------------------------------------------------
echo
echo "=== 3. 配置零 source 注入免疫与旧版迁移 ==="
# ------------------------------------------------------------
PWN="$TMP_BASE/pwned"
EVIL_CONF="$TMP_BASE/evil.conf"
cat > "$EVIL_CONF" <<EOF
ENABLED=\$(touch $PWN)
ENABLE_THRESHOLD=70; touch $PWN
DISABLE_THRESHOLD=\`touch $PWN\`
PATH=/evil/bin
SCHEDULE_START=23:00  # 注释
SCHEDULE_END=07:00
EOF
load_config "$EVIL_CONF" precise
if [ -e "$PWN" ]; then fail "配置解析执行了注入载荷！"; else ok "零 source 解析彻底免疫命令注入"; fi
assert_eq "$ENABLED" "1" "非法 ENABLED 安全回退默认值 1"
assert_eq "$ENABLE_THRESHOLD" "80" "含分号载荷安全回退默认值 80"
assert_eq "$SCHEDULE_START" "23:00" "同文件内合法行仍正常解析"

# CRLF + 尾随空格容错
CRLF_CONF="$TMP_BASE/crlf.conf"
printf 'ENABLED=1 \r\nENABLE_THRESHOLD=68  # 停止\r\nDISABLE_THRESHOLD=62\r\n' > "$CRLF_CONF"
load_config "$CRLF_CONF" precise
assert_eq "$ENABLE_THRESHOLD" "68" "兼容 CRLF 配置（68）"
assert_eq "$DISABLE_THRESHOLD" "62" "兼容 CRLF 配置（62）"

# 兼容模式 80% 硬件下限兜底
load_config "$CRLF_CONF" compat
assert_eq "$EFF_ENABLE_THRESHOLD" "80" "兼容模式低于 80% 自动兜底至 80%"
assert_eq "$EFF_DISABLE_THRESHOLD" "62" "兼容模式恢复阈值保持合法值 62%"

# 从旧版 v10.x config.sh 无缝迁移
rm -f "$CONF_FILE"
cat > "$LEGACY_CONF_FILE" <<'EOF'
ENABLED=1  # 总开关
ENABLE_THRESHOLD=68  # 停止
DISABLE_THRESHOLD=62  # 恢复
CHECK_INTERVAL=70  # 旧版巡检间隔（新版忽略）
SCHEDULE_ENABLED=1  # 定时
SCHEDULE_START=23:00  # 开始
SCHEDULE_END=07:00  # 结束
EOF
ensure_config
load_config "$CONF_FILE" precise
assert_eq "$ENABLE_THRESHOLD" "68" "旧版迁移保留停止阈值 68"
assert_eq "$DISABLE_THRESHOLD" "62" "旧版迁移保留恢复阈值 62"
assert_eq "$SCHEDULE_ENABLED" "1" "旧版迁移保留定时开关"
assert_eq "$SCHEDULE_START" "23:00" "旧版迁移保留定时开始 23:00"
if grep -q 'CHECK_INTERVAL' "$CONF_FILE"; then fail "新配置残留已废弃的 CHECK_INTERVAL"; else ok "新配置已干净移除 CHECK_INTERVAL"; fi

# ------------------------------------------------------------
echo
echo "=== 4. 定时半开区间 [START, END) 与倒计时精确性 ==="
# ------------------------------------------------------------
in_schedule "08:00" "20:00" "07:59" && fail "08:00~20:00 误判 07:59 在内" || ok "07:59 在 08:00~20:00 外"
in_schedule "08:00" "20:00" "08:00" && ok "08:00 精确进入 08:00~20:00" || fail "08:00 应在内"
in_schedule "08:00" "20:00" "19:59" && ok "19:59 在 08:00~20:00 内" || fail "19:59 应在内"
in_schedule "08:00" "20:00" "20:00" && fail "20:00 应精确退出（修复旧版多拖 1 分钟 bug）" || ok "20:00 精确退出 [08:00, 20:00)"

in_schedule "23:00" "07:00" "22:59" && fail "22:59 不应在 23:00~07:00 内" || ok "22:59 在跨午夜窗口外"
in_schedule "23:00" "07:00" "23:00" && ok "23:00 精确进入跨午夜窗口" || fail "23:00 应在内"
in_schedule "23:00" "07:00" "00:30" && ok "00:30 在跨午夜窗口内" || fail "00:30 应在内"
in_schedule "23:00" "07:00" "06:59" && ok "06:59 在跨午夜窗口内" || fail "06:59 应在内"
in_schedule "23:00" "07:00" "07:00" && fail "07:00 应精确退出跨午夜窗口" || ok "07:00 精确退出 [23:00, 07:00)"
in_schedule "08:00" "08:00" "08:00" && fail "开始=结束应判无效" || ok "开始=结束拒绝激活"

assert_eq "$(secs_until_hhmm "07:00" "06:59:55")" "5" "06:59:55 距 07:00 为 5 秒"
assert_eq "$(secs_until_hhmm "07:00" "23:00:00")" "28800" "23:00:00 距次日 07:00 为 28800 秒"
assert_eq "$(secs_until_hhmm "07:00" "07:00:00")" "86400" "07:00:00 距下一次 07:00 为 86400 秒（不零秒死循环）"

# ------------------------------------------------------------
echo
echo "=== 5. WebUI 后端单行协议与原子校验 ==="
# ------------------------------------------------------------
CUR_VER=$(grep '^version=' "$ROOT/module.prop" | head -n 1 | cut -d= -f2 | tr -d '\r\n')
CUR_VER_NUM="${CUR_VER#v}"
ST_OUT=$(sh "$ROOT/webui.sh" status)
ST_LINES=$(printf '%s\n' "$ST_OUT" | wc -l | tr -d ' ')
assert_eq "$ST_LINES" "1" "webui.sh status 严格输出单行"
case "$ST_OUT" in
  *"SUPPORTED=1"*"POWERED=1"*"PLUG_TYPE=ac"*"MODE=precise"*"CTRL_TYPE=soc_limit"*"VERSION=$CUR_VER_NUM"*) ok "status 字段完整且准确" ;;
  *) fail "status 关键字段异常: $ST_OUT" ;;
esac

# 单次往返 set_status 与 override_status 协议验证
SS_OUT=$(sh "$ROOT/webui.sh" set_status ENABLE_THRESHOLD=82 DISABLE_THRESHOLD=77)
SS_LINES=$(printf '%s\n' "$SS_OUT" | wc -l | tr -d ' ')
assert_eq "$SS_LINES" "1" "webui.sh set_status 严格输出单行"
case "$SS_OUT" in
  OK=ENABLE_THRESHOLD=82,DISABLE_THRESHOLD=77\;*"ENABLE_THRESHOLD=82;DISABLE_THRESHOLD=77"*) ok "set_status 单次往返同时返回 OK 与最新状态" ;;
  *) fail "set_status 输出异常: $SS_OUT" ;;
esac

# Surge MCA smart_chg 精确模式（玄戒 O1 平板等无 soc_limit 机型）验证
MCA_DIR="$SYS_SANDBOX/sys/class/xm_power/charger/charge_interface"
SC_NODE="$SYS_SANDBOX/sys/devices/platform/soc/soc:smart_charge/smart_chg"
mkdir -p "$MCA_DIR"
printf 'buck eff_client:soc_limit 0\n' > "$MCA_DIR/charge_enable"
printf '0\n' > "$SC_NODE"
node_path_ok "$SC_NODE" && ok "白名单允许 smart_chg" || fail "白名单误拒 smart_chg"
assert_eq "$(resolve_smart_chg_node "$FOUND")" "$SC_NODE" "Surge MCA 自动识别 smart_chg 精确节点"
printf '16\n' > "$SC_NODE"
smart_chg_endurance_on "$SC_NODE" && ok "smart_chg=16 (0x10) 判定 bit4 生效" || fail "bit4 判定失败"
printf '80\n' > "$SC_NODE"
smart_chg_endurance_on "$SC_NODE" && ok "smart_chg=80 (0x50 含其他位) 仍判定 bit4 生效" || fail "0x50 判定失败"
printf '64\n' > "$SC_NODE"
smart_chg_endurance_on "$SC_NODE" && fail "smart_chg=64 (仅 0x40) 不应误判 bit4" || ok "smart_chg=64 (仅 0x40) 正确忽略"
printf '16\n' > "$SC_NODE"
read_battery
assert_eq "$(compute_bypass_active smart_chg "$FOUND" "$SC_NODE")" "1" "smart_chg 精确模式依据 charge_enable 判定 BYPASS=1"
printf '64\n' > "$SC_NODE"
assert_eq "$(compute_bypass_active smart_chg "$FOUND" "$SC_NODE")" "0" "smart_chg bit4 关闭时判定 BYPASS=0"
rm -f "$SC_NODE" "$MCA_DIR/charge_enable"

# 小米天玑 / 非 MCA smart_chg bit1 (0x02 = navigation，K80U 等机型 1-100% 精确模式) 验证
MTK_BAT="$SYS_SANDBOX/sys/class/power_supply/battery"
MTK_SC="$MTK_BAT/smart_chg"
MTK_NIGHT="$MTK_BAT/night_charging"
printf '0\n' > "$MTK_NIGHT"
printf '197696\n' > "$MTK_SC"
assert_eq "$(resolve_smart_chg_nav_node "$MTK_NIGHT")" "$MTK_SC" "天玑 MTK 自动识别 battery/smart_chg bit1 精确节点"
smart_chg_nav_on "$MTK_SC" && fail "smart_chg=197696 (0x30440) 不应误判 bit1" || ok "smart_chg=197696 (0x30440) 正确判定 bit1 关闭"
printf '197712\n' > "$MTK_SC"
smart_chg_nav_on "$MTK_SC" && fail "smart_chg=197712 (0x30450 仅bit4) 不应误判 bit1" || ok "smart_chg=197712 (仅bit4) 正确忽略 bit1"
printf '197698\n' > "$MTK_SC"
smart_chg_nav_on "$MTK_SC" && ok "smart_chg=197698 (0x30442) 正确判定 bit1 生效" || fail "bit1 判定失败"
printf '559000\n' > "$MTK_BAT/current_now"
read_battery
assert_eq "$(compute_bypass_active smart_chg_nav "$MTK_NIGHT" "$MTK_SC")" "1" "smart_chg_nav bit1 生效且非主动充电时判定 BYPASS=1"
printf '%s\n' '-4800000' > "$MTK_BAT/current_now"
read_battery
assert_eq "$(compute_bypass_active smart_chg_nav "$MTK_NIGHT" "$MTK_SC")" "0" "smart_chg_nav 仍在快充(-4.8A)时正确判定 BYPASS=0"
restore_nodes "$MTK_NIGHT" "" "$MTK_SC"
assert_eq "$(read_line "$MTK_SC")" "2" "restore_nodes 写 2 精准解除 smart_chg bit1"
rm -f "$MTK_SC" "$MTK_NIGHT"
printf '%s\n' '-2400000' > "$MTK_BAT/current_now"

# OPPO / 一加 / 真我 (oplus_chg_v2) 精准旁路模式（mmi_charging_enable + chg_up_limit + mA 单位归一化）验证
OP_SYS="$TMP_BASE/oplus_sys"
OP_DATA="$TMP_BASE/oplus_data"
mkdir -p "$OP_SYS/sys/class/oplus_chg/battery" \
         "$OP_SYS/sys/class/oplus_chg/common" \
         "$OP_SYS/sys/class/power_supply/battery" \
         "$OP_SYS/sys/class/power_supply/usb" \
         "$OP_DATA"
printf '1\n' > "$OP_SYS/sys/class/oplus_chg/battery/mmi_charging_enable"
printf '0,80,0,80,2\n' > "$OP_SYS/sys/class/oplus_chg/common/chg_up_limit"
printf '76\n' > "$OP_SYS/sys/class/power_supply/battery/capacity"
printf 'Charging\n' > "$OP_SYS/sys/class/power_supply/battery/status"
printf '%s\n' '-608' > "$OP_SYS/sys/class/power_supply/battery/current_now"
printf '4299000\n' > "$OP_SYS/sys/class/power_supply/battery/voltage_now"
printf '220\n' > "$OP_SYS/sys/class/power_supply/battery/temp"
printf 'Fast\n' > "$OP_SYS/sys/class/power_supply/battery/charge_type"
printf '1\n' > "$OP_SYS/sys/class/power_supply/usb/online"
printf 'USB_PD\n' > "$OP_SYS/sys/class/power_supply/usb/type"

(
  export BYPASS_SYS_ROOT="$OP_SYS"
  export BYPASS_DATA_DIR="$OP_DATA"
  . "$ROOT/lib/common.sh"
  node_path_ok "$OP_SYS/sys/class/oplus_chg/battery/mmi_charging_enable" || exit 11
  node_path_ok "$OP_SYS/sys/class/oplus_chg/common/chg_up_limit" || exit 12
  node_path_ok "$OP_SYS/sys/class/oplus_chg/battery/chg_path" && exit 13
  node_path_ok "$OP_SYS/sys/class/oplus_chg/common/plc" && exit 14
  detect_hw_fast
  [ "$HW_SUP" = "1" ] && [ "$HW_MODE" = "precise" ] && [ "$HW_CTRL_TYPE" = "oplus_mmi" ] || exit 15
  read_battery
  [ "$BAT_CUR_UA" = "-608000" ] || exit 16
  is_actively_charging || exit 17
  [ "$(compute_bypass_active oplus_mmi "$HW_NODE" "")" = "0" ] || exit 18
  # 模拟进入 mmi_charging_enable=0 真旁路 (0 mA, Not charging)
  printf '0\n' > "$HW_NODE"
  printf 'Not charging\n' > "$OP_SYS/sys/class/power_supply/battery/status"
  printf '0\n' > "$OP_SYS/sys/class/power_supply/battery/current_now"
  read_battery
  [ "$BAT_CUR_UA" = "0" ] || exit 19
  [ "$(compute_bypass_active oplus_mmi "$HW_NODE" "")" = "1" ] || exit 20
  restore_nodes "$HW_NODE"
  [ "$(read_line "$HW_NODE")" = "1" ] || exit 21
  # 模拟若已是 uA 单位(-2400000)不得二次放大
  printf '%s\n' '-2400000' > "$OP_SYS/sys/class/power_supply/battery/current_now"
  read_battery
  [ "$BAT_CUR_UA" = "-2400000" ] || exit 22
  # 兜底：无 mmi_charging_enable 时自动识别 chg_up_limit
  rm -f "$OP_SYS/sys/class/oplus_chg/battery/mmi_charging_enable" "$OP_DATA/state/node.path"
  detect_hw_fast
  [ "$HW_MODE" = "precise" ] && [ "$HW_CTRL_TYPE" = "oplus_up_limit" ] || exit 23
  printf '1,40,0,35,2\n' > "$HW_NODE"
  printf '0\n' > "$OP_SYS/sys/class/power_supply/battery/current_now"
  read_battery
  [ "$(compute_bypass_active oplus_up_limit "$HW_NODE" "")" = "1" ] || exit 24
  restore_nodes "$HW_NODE"
  [ "$(read_line "$HW_NODE")" = "0,80,0,80,2" ] || exit 25
)
OP_RC=$?
assert_eq "$OP_RC" "0" "OPLUS oplus_mmi / oplus_up_limit 探测、mA→uA 归一化、旁路判定与还原全部通过"

# OPLUS webui.sh status 端到端校验（含 2S 双电芯 aging_ffc_data 识别、防重乘、mV 归一化与协议识别）
printf '1\n' > "$OP_SYS/sys/class/oplus_chg/battery/mmi_charging_enable"
printf '0,2,0,0,463,4530,4470,4500,4455\n' > "$OP_SYS/sys/class/oplus_chg/battery/aging_ffc_data"
printf '2\n' > "$OP_SYS/sys/class/oplus_chg/common/protocol_type"
printf '%s\n' '-608' > "$OP_SYS/sys/class/power_supply/battery/current_now"
printf '4299000\n' > "$OP_SYS/sys/class/power_supply/battery/voltage_now"
printf 'Charging\n' > "$OP_SYS/sys/class/power_supply/battery/status"
printf 'VOOC\n' > "$OP_SYS/sys/class/power_supply/usb/type"
rm -f "$OP_DATA/state/node.path" "$OP_DATA/state/hw.cache"
OP_ST=$(BYPASS_SYS_ROOT="$OP_SYS" BYPASS_DATA_DIR="$OP_DATA" sh "$ROOT/webui.sh" status)
case "$OP_ST" in
  *"SUPPORTED=1"*"CURRENT=-608000;CUR_SIGN=1;VOLTAGE=4299000;CELLS=2;"*"PLUG_TYPE=ac;CHARGE_PROTO=SUPERVOOC;"*"MODE=precise;"*"CTRL_TYPE=oplus_mmi;"*"BYPASS=0;"*) ok "OPLUS 2S status 正确输出 oplus_mmi、CELLS=2 与 CHARGE_PROTO=SUPERVOOC" ;;
  *) fail "OPLUS 2S status 异常: $OP_ST" ;;
esac

# OPLUS protocol_type=3(PD) + ppschg_ing=2 升级识别为 PD_PPS；protocol_type=6 识别为 UFCS
printf '3\n' > "$OP_SYS/sys/class/oplus_chg/common/protocol_type"
printf '2\n' > "$OP_SYS/sys/class/oplus_chg/battery/ppschg_ing"
OP_ST_PPS=$(BYPASS_SYS_ROOT="$OP_SYS" BYPASS_DATA_DIR="$OP_DATA" sh "$ROOT/webui.sh" status)
case "$OP_ST_PPS" in
  *"CHARGE_PROTO=PD_PPS;"*) ok "OPLUS ppschg_ing=2 正确识别为 CHARGE_PROTO=PD_PPS" ;;
  *) fail "OPLUS PPS 识别异常: $OP_ST_PPS" ;;
esac
printf '6\n' > "$OP_SYS/sys/class/oplus_chg/common/protocol_type"
printf '0\n' > "$OP_SYS/sys/class/oplus_chg/battery/ppschg_ing"
OP_ST_UFCS=$(BYPASS_SYS_ROOT="$OP_SYS" BYPASS_DATA_DIR="$OP_DATA" sh "$ROOT/webui.sh" status)
case "$OP_ST_UFCS" in
  *"CHARGE_PROTO=UFCS;"*) ok "OPLUS protocol_type=6 正确识别为 CHARGE_PROTO=UFCS" ;;
  *) fail "OPLUS UFCS 识别异常: $OP_ST_UFCS" ;;
esac

# 小米 Surge MCA real_type 充电协议识别
mkdir -p "$SYS_SANDBOX/sys/class/xm_power/charger/charger_common"
printf 'PD_PPS\n' > "$SYS_SANDBOX/sys/class/xm_power/charger/charger_common/real_type"
XM_ST_PROTO=$(sh "$ROOT/webui.sh" status)
case "$XM_ST_PROTO" in
  *"CHARGE_PROTO=PD_PPS;"*) ok "小米 xm_power real_type 正确识别为 CHARGE_PROTO=PD_PPS" ;;
  *) fail "小米协议识别异常: $XM_ST_PROTO" ;;
esac
rm -f "$SYS_SANDBOX/sys/class/xm_power/charger/charger_common/real_type"

# 若双电芯驱动已直接上报总压(>=5.5V)，CELLS 必须回退为 1（严禁重复乘 2）
printf '8598000\n' > "$OP_SYS/sys/class/power_supply/battery/voltage_now"
OP_ST_2S_PACK=$(BYPASS_SYS_ROOT="$OP_SYS" BYPASS_DATA_DIR="$OP_DATA" sh "$ROOT/webui.sh" status)
case "$OP_ST_2S_PACK" in
  *"VOLTAGE=8598000;CELLS=1;"*) ok "已报总压(8.60V)时 CELLS=1 防重复乘 2 生效" ;;
  *) fail "已报总压防重乘异常: $OP_ST_2S_PACK" ;;
esac

# 若内核将 voltage_now 以 mV 上报(<20000)，自动归一化为 uV
printf '4250\n' > "$OP_SYS/sys/class/power_supply/battery/voltage_now"
OP_ST_MV=$(BYPASS_SYS_ROOT="$OP_SYS" BYPASS_DATA_DIR="$OP_DATA" sh "$ROOT/webui.sh" status)
case "$OP_ST_MV" in
  *"VOLTAGE=4250000;CELLS=2;"*) ok "voltage_now(mV) 自动归一化为 uV 且保留 CELLS=2" ;;
  *) fail "voltage_now(mV) 归一化异常: $OP_ST_MV" ;;
esac
printf '4299000\n' > "$OP_SYS/sys/class/power_supply/battery/voltage_now"
printf 'USB_PD\n' > "$OP_SYS/sys/class/power_supply/usb/type"

# WebUI 顶部标题、作者与独立版本号行及独立充电协议/电压卡片结构验证
grep -q '<div class="h-title">自动旁路供电</div>' "$ROOT/webroot/index.html" && \
  grep -q '<div class="h-sub">作者：爱哭的小女孩龍</div>' "$ROOT/webroot/index.html" && \
  grep -q '<div class="h-ver">v<span id="verTx">--</span></div>' "$ROOT/webroot/index.html" && \
  ok "WebUI 顶栏为模块名 + 作者行 + 独立版本号行（无前缀测试版）" || fail "WebUI 顶栏三行结构不匹配"
grep -q 'class="m hero-bot-l"><div class="m-k">充电协议</div><div class="m-v" id="mP">' "$ROOT/webroot/index.html" && \
  grep -q 'id="mVK">电池电压</div><div class="m-v" id="mV">' "$ROOT/webroot/index.html" && \
  ok "WebUI 充电协议已独立于电池环下方并与温度/电压同排平齐" || fail "WebUI 独立充电协议/电压结构异常"
grep -q 'id="btnModePrecise"' "$ROOT/webroot/index.html" && \
  grep -q 'id="btnModeCompat"' "$ROOT/webroot/index.html" && \
  grep -q 'id="slSafe"' "$ROOT/webroot/index.html" && \
  grep -q 'id="btnTileInstall"' "$ROOT/webroot/index.html" && \
  grep -q 'id="btnTileUninstall"' "$ROOT/webroot/index.html" && \
  grep -q 'data-tile-add="sched"' "$ROOT/webroot/index.html" && \
  grep -q 'data-tile-add="temp"' "$ROOT/webroot/index.html" && \
  ok "WebUI 包含双模切换、低电安全线自定义与 5 磁贴伴生壳常驻管理区" || fail "WebUI 缺少新功能 DOM 结构"

# 兼容模式弱电源放电（+600mA / 5W，charge_type=N/A）不得被误判为「正在充电」
printf '1\n' > "$SYS_SANDBOX/sys/devices/platform/soc/soc:smart_charge/smart_night"
printf '600000\n' > "$SYS_SANDBOX/sys/class/power_supply/battery/current_now"
printf 'N/A\n' > "$SYS_SANDBOX/sys/class/power_supply/battery/charge_type"
read_battery
assert_eq "$(compute_bypass_active compat "$FOUND" "")" "1" "兼容模式正电流放电(+600mA/N/A)保持旁路判定 BYPASS=1"
printf '%s\n' '-1800000' > "$SYS_SANDBOX/sys/class/power_supply/battery/current_now"
printf 'Fast\n' > "$SYS_SANDBOX/sys/class/power_supply/battery/charge_type"
read_battery
assert_eq "$(compute_bypass_active compat "$FOUND" "")" "0" "兼容模式真实负电流充电(-1800mA/Fast)正确判定 BYPASS=0"
printf '0\n' > "$SYS_SANDBOX/sys/devices/platform/soc/soc:smart_charge/smart_night"
printf '%s\n' '-2400000' > "$SYS_SANDBOX/sys/class/power_supply/battery/current_now"

# 原子批量设置阈值（成功与非法拦截）
R_OK=$(sh "$ROOT/webui.sh" set ENABLE_THRESHOLD=85 DISABLE_THRESHOLD=80)
assert_eq "$R_OK" "OK=ENABLE_THRESHOLD=85,DISABLE_THRESHOLD=80" "原子批量保存 85/80 成功"
R_BAD1=$(sh "$ROOT/webui.sh" set ENABLE_THRESHOLD=70 DISABLE_THRESHOLD=75)
assert_eq "$R_BAD1" "ERR=threshold_order" "恢复>=停止被原子拦截"
R_BAD2=$(sh "$ROOT/webui.sh" set ENABLE_THRESHOLD=80 DISABLE_THRESHOLD=78)
assert_eq "$R_BAD2" "ERR=threshold_gap" "差值<5% 被原子拦截"
R_BAD3=$(sh "$ROOT/webui.sh" set SCHEDULE_START=09:00 SCHEDULE_END=09:00)
assert_eq "$R_BAD3" "ERR=schedule_same" "定时起止相同被拦截"
R_BAD4=$(sh "$ROOT/webui.sh" set TEMP_HIGH=42 TEMP_LOW=41)
assert_eq "$R_BAD4" "ERR=temp_gap" "温度滞回<2°C 被拦截"
R_BAD5=$(sh "$ROOT/webui.sh" set UNKNOWN_KEY=1)
assert_eq "$R_BAD5" "ERR=unknown_key" "未知键被拦截"
load_config "$CONF_FILE" precise
assert_eq "$ENABLE_THRESHOLD/$DISABLE_THRESHOLD" "85/80" "多次非法调用后原配置 85/80 毫发无损"

# 快捷覆盖校验
R_OV1=$(sh "$ROOT/webui.sh" override bypass)
assert_eq "$R_OV1" "OK=override=bypass:80" "插电 80% 开启立即旁路成功"
R_OV2=$(sh "$ROOT/webui.sh" override full)
assert_eq "$R_OV2" "OK=override=full" "插电开启临时充满成功"
R_OV3=$(sh "$ROOT/webui.sh" override auto)
assert_eq "$R_OV3" "OK=override=auto" "恢复自动规则成功"

# 拔电时拒绝临时覆盖
printf '0\n' > "$SYS_SANDBOX/sys/class/power_supply/usb/online"
R_OV4=$(sh "$ROOT/webui.sh" override full)
assert_eq "$R_OV4" "ERR=not_plugged" "未插电拒绝临时充满"
printf '1\n' > "$SYS_SANDBOX/sys/class/power_supply/usb/online"

# ------------------------------------------------------------
echo
echo "=== 5.5 双模切换、低电安全线、立即旁路双向联动与 5 磁贴哨兵测试 ==="
# ------------------------------------------------------------
# 默认低电安全线 = 30%，支持 10-75% 自定义并拦截越界
ST_DEF=$(sh "$ROOT/webui.sh" status)
case "$ST_DEF" in
  *"DUAL_MODE=1;CAP_PRECISE=1;CAP_COMPAT=1;"*"LOW_BATT_SAFETY=30;"*"MODE=precise;"*) ok "双模小米设备准确上报 DUAL_MODE=1 与默认 LOW_BATT_SAFETY=30" ;;
  *) fail "默认双模/安全线状态异常: $ST_DEF" ;;
esac
assert_eq "$(sh "$ROOT/webui.sh" set LOW_BATT_SAFETY=9)" "ERR=safety_range" "低电安全线 9% 被拦截"
assert_eq "$(sh "$ROOT/webui.sh" set LOW_BATT_SAFETY=76)" "ERR=safety_range" "低电安全线 76% 被拦截"
assert_eq "$(sh "$ROOT/webui.sh" set LOW_BATT_SAFETY=35)" "OK=LOW_BATT_SAFETY=35" "低电安全线支持自定义为 35%"
printf '35\n' > "$SYS_SANDBOX/sys/class/power_supply/battery/capacity"
assert_eq "$(sh "$ROOT/webui.sh" override bypass)" "ERR=low_battery" "35% 电量触及 35% 安全线拒绝立即旁路"
printf '36\n' > "$SYS_SANDBOX/sys/class/power_supply/battery/capacity"
assert_eq "$(sh "$ROOT/webui.sh" override bypass)" "OK=override=bypass:36" "36% 高于 35% 安全线允许立即旁路"
sh "$ROOT/webui.sh" override auto >/dev/null
sh "$ROOT/webui.sh" set LOW_BATT_SAFETY=30 >/dev/null

# 双模切换（精确 ↔ 兼容）及 OPLUS 单模拒绝兼容切换
sh "$ROOT/webui.sh" set ENABLE_THRESHOLD=60 DISABLE_THRESHOLD=55 >/dev/null
SW_COMP=$(sh "$ROOT/webui.sh" set_status MODE_PREF=compat)
case "$SW_COMP" in
  "OK=MODE_PREF=compat;"*"MODE_PREF=compat;"*"ENABLE_THRESHOLD=80;"*"MODE=compat;CTRL_TYPE=smart_night;"*) ok "双模切兼容模式立即生效且阈值兜底至 80%" ;;
  *) fail "双模切兼容模式输出异常: $SW_COMP" ;;
esac
assert_eq "$(sh "$ROOT/webui.sh" set ENABLE_THRESHOLD=70 DISABLE_THRESHOLD=65)" "ERR=compat_floor_80" "手动兼容模式拒绝 <80% 停止阈值"
SW_PREC=$(sh "$ROOT/webui.sh" set_status MODE_PREF=precise)
case "$SW_PREC" in
  "OK=MODE_PREF=precise;"*"MODE_PREF=precise;"*"ENABLE_THRESHOLD=60;"*"MODE=precise;CTRL_TYPE=soc_limit;"*) ok "切回精确模式恢复原 60% 阈值并重绑 soc_limit" ;;
  *) fail "切回精确模式输出异常: $SW_PREC" ;;
esac
OP_BAD_COMP=$(BYPASS_SYS_ROOT="$OP_SYS" BYPASS_DATA_DIR="$OP_DATA" sh "$ROOT/webui.sh" set MODE_PREF=compat)
assert_eq "$OP_BAD_COMP" "ERR=no_compat_mode" "OPLUS 单模精确机型拒绝切换兼容模式"
sh "$ROOT/webui.sh" set MODE_PREF=auto ENABLE_THRESHOLD=85 DISABLE_THRESHOLD=80 >/dev/null

# 立即旁路与总开关双向联动（仅立即旁路可联动，临时充满不可联动）
sh "$ROOT/webui.sh" set ENABLED=0 >/dev/null
printf '60\n' > "$SYS_SANDBOX/sys/class/power_supply/battery/capacity"
assert_eq "$(sh "$ROOT/webui.sh" override full)" "ERR=disabled" "总开关关闭时临时充满严格拒绝（不联动）"
printf '0\n' > "$SYS_SANDBOX/sys/class/power_supply/usb/online"
assert_eq "$(sh "$ROOT/webui.sh" override bypass)" "ERR=not_plugged" "总开关关闭且未插电时立即旁路拒绝且不开启总开关"
load_config "$CONF_FILE"
assert_eq "$ENABLED" "0" "未插电点立即旁路后总开关仍为关闭"
printf '1\n' > "$SYS_SANDBOX/sys/class/power_supply/usb/online"
printf '25\n' > "$SYS_SANDBOX/sys/class/power_supply/battery/capacity"
assert_eq "$(sh "$ROOT/webui.sh" override bypass)" "ERR=low_battery" "总开关关闭且 ≤30% 安全线时拒绝联动开启"
load_config "$CONF_FILE"
assert_eq "$ENABLED" "0" "低电拦截后总开关仍保持关闭"
printf '60\n' > "$SYS_SANDBOX/sys/class/power_supply/battery/capacity"
LK_ON=$(sh "$ROOT/webui.sh" override_status bypass)
case "$LK_ON" in
  "OK=override=bypass:60,linked_enable=1;"*"ENABLED=1;"*"OVERRIDE=bypass;OVERRIDE_CAP=60;OVERRIDE_AUTO_EN=1;"*) ok "总开关关闭时点立即旁路成功联动开启总开关并标 OVERRIDE_AUTO_EN=1" ;;
  *) fail "立即旁路联动开启失败: $LK_ON" ;;
esac
LK_OFF=$(sh "$ROOT/webui.sh" override_status auto)
case "$LK_OFF" in
  "OK=override=auto,linked_disable=1;"*"ENABLED=0;"*"OVERRIDE=auto;OVERRIDE_CAP=0;OVERRIDE_AUTO_EN=0;"*) ok "再次取消立即旁路连带关闭总开关" ;;
  *) fail "立即旁路联动关闭失败: $LK_OFF" ;;
esac
# 联动期间主动切到临时充满 → 剥离联动归属，后续退出临时充满保持总开关开启
sh "$ROOT/webui.sh" override bypass >/dev/null
sh "$ROOT/webui.sh" override full >/dev/null
LK_DEMOTE=$(sh "$ROOT/webui.sh" override_status auto)
case "$LK_DEMOTE" in
  "OK=override=auto;"*"ENABLED=1;"*"OVERRIDE=auto;OVERRIDE_CAP=0;OVERRIDE_AUTO_EN=0;"*) ok "联动期间切换临时充满剥离联动归属，退出后总开关保持开启" ;;
  *) fail "剥离联动归属测试失败: $LK_DEMOTE" ;;
esac

# 5 磁贴伴生壳桥接脚本 tile_bridge.sh 端到端测试（沙盒 state.kv 同步 + 动作白名单 + 联动）
MOCK_TILE_DIR="$TMP_BASE/mock_tile_app"
mkdir -p "$MOCK_TILE_DIR/files/cmd"
export BYPASS_TILE_APP_DIR="$MOCK_TILE_DIR"
export BYPASS_MOCK_TILE_INSTALLED=1
export BYPASS_MOCK_BOOT_COUNT=42
sh "$ROOT/webui.sh" set ENABLED=0 SCHEDULE_ENABLED=0 TEMP_PROTECT=0 >/dev/null

run_tile_act() {
  printf 'seq=%s\nact=%s\n' "$1" "$2" > "$MOCK_TILE_DIR/files/cmd/req"
  sh "$ROOT/tile_bridge.sh" m "$MOCK_TILE_DIR/files/cmd" req
}
read_tile_kv() {
  awk -F= -v k="$1" '$1==k{print $2; exit}' "$MOCK_TILE_DIR/files/state.kv" 2>/dev/null
}

run_tile_act 101 full_toggle
assert_eq "$(read_tile_kv ACK_SEQ)/$(read_tile_kv ACK_ERR)/$(read_tile_kv ENABLED)" "101/disabled/0" "磁贴：总开关关闭时临时充满被拒"
run_tile_act 102 sched_toggle
assert_eq "$(read_tile_kv ACK_SEQ)/$(read_tile_kv ACK_ERR)/$(read_tile_kv ENABLED)" "102/disabled/0" "磁贴：总开关关闭时定时旁路被拒"
run_tile_act 103 temp_toggle
assert_eq "$(read_tile_kv ACK_SEQ)/$(read_tile_kv ACK_ERR)/$(read_tile_kv ENABLED)" "103/disabled/0" "磁贴：总开关关闭时高温旁路被拒"
run_tile_act 104 bypass_toggle
assert_eq "$(read_tile_kv BOOT_COUNT)/$(read_tile_kv ACK_SEQ)/$(read_tile_kv ENABLED)/$(read_tile_kv OVERRIDE)/$(read_tile_kv OVERRIDE_AUTO_EN)" "42/104/1/bypass/1" "磁贴：总开关关闭时点立即旁路联动开启"
run_tile_act 105 bypass_toggle
assert_eq "$(read_tile_kv ACK_SEQ)/$(read_tile_kv ENABLED)/$(read_tile_kv OVERRIDE)/$(read_tile_kv OVERRIDE_AUTO_EN)" "105/0/auto/0" "磁贴：再点立即旁路连带关闭总开关"
run_tile_act 106 master_toggle
assert_eq "$(read_tile_kv ACK_SEQ)/$(read_tile_kv ENABLED)" "106/1" "磁贴：旁路总开关从关切开"
# 回归防死锁验证：从 tile_bridge.sh 内拉起 supervise/bypassd 后，fd 7 (tile.lock) 绝不得被守护进程继承占用！
if command -v flock >/dev/null 2>&1; then
  if ( flock -n 7 ) 7>"$TILE_LOCK" 2>/dev/null; then
    ok "防死锁回归：磁贴拉起守护后 tile.lock (fd 7) 立即释放，无句柄泄漏"
  else
    fail "防死锁回归失败：守护进程错误继承了 tile.lock (fd 7)！"
  fi
fi
# 连续反复切换总开关与联动立即旁路（复现连点压测）
run_tile_act 1061 master_toggle
assert_eq "$(read_tile_kv ACK_SEQ)/$(read_tile_kv ENABLED)" "1061/0" "连点回归：总开关再次切关不卡死"
run_tile_act 1062 bypass_toggle
assert_eq "$(read_tile_kv ACK_SEQ)/$(read_tile_kv ENABLED)/$(read_tile_kv OVERRIDE_AUTO_EN)" "1062/1/1" "连点回归：立即旁路再次联动开启不卡死"
run_tile_act 1063 bypass_toggle
assert_eq "$(read_tile_kv ACK_SEQ)/$(read_tile_kv ENABLED)/$(read_tile_kv OVERRIDE_AUTO_EN)" "1063/0/0" "连点回归：立即旁路再次联动关闭不卡死"
run_tile_act 1064 master_toggle
assert_eq "$(read_tile_kv ACK_SEQ)/$(read_tile_kv ENABLED)" "1064/1" "连点回归：总开关连续三轮启停均不卡死"
run_tile_act 107 sched_toggle
assert_eq "$(read_tile_kv ACK_SEQ)/$(read_tile_kv SCHEDULE_ENABLED)" "107/1" "磁贴：定时旁路切开"
run_tile_act 108 temp_toggle
assert_eq "$(read_tile_kv ACK_SEQ)/$(read_tile_kv TEMP_PROTECT)" "108/1" "磁贴：高温旁路切开"
run_tile_act 109 full_toggle
assert_eq "$(read_tile_kv ACK_SEQ)/$(read_tile_kv OVERRIDE)" "109/full" "磁贴：临时充满切开"
run_tile_act 110 "bad;rm -rf /"
assert_eq "$(read_tile_kv ACK_SEQ)/$(read_tile_kv ACK_ERR)" "110/bad_action" "磁贴：非法动作命令被白名单拦截"
sh "$ROOT/webui.sh" override auto >/dev/null
sh "$ROOT/webui.sh" stop >/dev/null 2>&1
rm -f "$STOP_FLAG"
load_config "$CONF_FILE"
ENABLED=1; SCHEDULE_ENABLED=0; TEMP_PROTECT=0; save_config "$CONF_FILE"
unset BYPASS_TILE_APP_DIR BYPASS_MOCK_TILE_INSTALLED BYPASS_MOCK_BOOT_COUNT
printf '80\n' > "$SYS_SANDBOX/sys/class/power_supply/battery/capacity"

# 日志单行协议
LOG_OUT=$(sh "$ROOT/webui.sh" log)
LOG_LINES=$(printf '%s\n' "$LOG_OUT" | wc -l | tr -d ' ')
assert_eq "$LOG_LINES" "1" "webui.sh log 严格输出单行"

# 指定应用自动旁路：包名白名单、事件提取与原子名单保存
valid_pkg_name "com.miHoYo.Yuanshen" && ok "valid_pkg_name 允许合法包名" || fail "valid_pkg_name 误拒合法包名"
for badpkg in "" "noperiod" ".lead.dot" "trail.dot." "a..b" "com.bad;reboot" "com.bad/act" "com.bad space"; do
  if valid_pkg_name "$badpkg"; then fail "valid_pkg_name 误放行非法包名: [$badpkg]"; else ok "valid_pkg_name 拒绝非法包名: [$badpkg]"; fi
done
extract_pkg_from_event "I/wm_set_resumed_activity: [0,com.coolapk.market/.view.main.MainActivity,realStartActivityLocked]"
assert_eq "$EVT_PKG" "com.coolapk.market" "正确解析 Android 17 wm_set_resumed_activity 包名"
extract_pkg_from_event "I/wm_resume_activity: [0,12345,42,com.miHoYo.Yuanshen/com.miHoYo.MainActivity]"
assert_eq "$EVT_PKG" "com.miHoYo.Yuanshen" "正确解析 wm_resume_activity 包名"
AS_BAD=$(sh "$ROOT/webui.sh" apps_set_status "com.good.app,bad;rm")
assert_eq "$AS_BAD" "ERR=bad_pkg" "非法包名被 apps_set_status 原子拦截"
AS_OK=$(sh "$ROOT/webui.sh" apps_set_status "com.miHoYo.Yuanshen,com.tencent.tmgp.sgame,com.miHoYo.Yuanshen")
case "$AS_OK" in
  "OK=apps_count=2;"*"APP_COUNT=2;"*) ok "apps_set_status 原子去重保存并单次往返返回状态" ;;
  *) fail "apps_set_status 输出异常: $AS_OK" ;;
esac
AG_OUT=$(sh "$ROOT/webui.sh" apps_get)
assert_eq "$AG_OUT" "APPS=com.miHoYo.Yuanshen,com.tencent.tmgp.sgame" "apps_get 严格输出单行去重名单"
# 原生应用中文名拉取（META= 协议、用户/系统过滤与本地缓存复用）
LA_CMD='printf "0|com.miHoYo.Yuanshen|原神\n0|com.tencent.tmgp.sgame|王者荣耀\n1|com.android.settings|设置\n"'
LA_USER=$(BYPASS_APP_LABELS_CMD="$LA_CMD" sh "$ROOT/webui.sh" list_apps user refresh)
LA_LINES=$(printf '%s\n' "$LA_USER" | wc -l | tr -d ' ')
assert_eq "$LA_LINES" "1" "webui.sh list_apps (META=) 严格输出单行"
case "$LA_USER" in
  "META=com.miHoYo.Yuanshen|原神"*"com.tencent.tmgp.sgame|王者荣耀"*) ok "list_apps user 正确返回用户应用中文名" ;;
  *) fail "list_apps user 输出异常: $LA_USER" ;;
esac
case "$LA_USER" in
  *"com.android.settings"*) fail "list_apps user 不应包含未勾选的系统应用" ;;
  *) ok "list_apps user 正确过滤未勾选的系统应用" ;;
esac
LA_ALL=$(BYPASS_APP_LABELS_CMD="exit 1" sh "$ROOT/webui.sh" list_apps all)
case "$LA_ALL" in
  *"com.android.settings|设置"*) ok "list_apps all 命中本地缓存并包含系统应用中文名" ;;
  *) fail "list_apps all 缓存未命中或缺少系统应用: $LA_ALL" ;;
esac
rm -f "$APPS_META_CACHE"
# 应用图标批量提取与缓存校验（ICONS= 单行协议 + 非法包名拒绝 + 缓存复用）
IC_CMD='for p in "$@"; do printf "%s|UklGRgAA\n" "$p"; done'
IC_OUT=$(BYPASS_APP_ICONS_CMD="$IC_CMD" sh "$ROOT/webui.sh" app_icons "com.miHoYo.Yuanshen,bad;pkg,com.tencent.tmgp.sgame")
IC_LINES=$(printf '%s\n' "$IC_OUT" | wc -l | tr -d ' ')
assert_eq "$IC_LINES" "1" "webui.sh app_icons 严格输出单行"
case "$IC_OUT" in
  "ICONS=com.miHoYo.Yuanshen|UklGRgAA"*"com.tencent.tmgp.sgame|UklGRgAA"*) ok "app_icons 正确提取并忽略非法包名" ;;
  *) fail "app_icons 输出异常: $IC_OUT" ;;
esac
IC_HIT=$(BYPASS_APP_ICONS_CMD="exit 1" sh "$ROOT/webui.sh" app_icons "com.miHoYo.Yuanshen")
assert_eq "$IC_HIT" "ICONS=com.miHoYo.Yuanshen|UklGRgAA" "app_icons 二次请求直接命中本地磁盘缓存"
rm -rf "$ICON_CACHE_DIR"
sh "$ROOT/webui.sh" apps_set >/dev/null
assert_eq "$(sh "$ROOT/webui.sh" apps_get)" "APPS=" "apps_set 空参干净清空名单"

# ------------------------------------------------------------
echo
echo "=== 6. 事件驱动守护（bypassd.sh + FIFO + 模拟 logcat）集成测试 ==="
# ------------------------------------------------------------
if mkfifo "$TMP_BASE/probe.fifo" 2>/dev/null; then
  rm -f "$TMP_BASE/probe.fifo"

  # 准备集成测试环境（关闭定时，80/75 阈值，开启 42/38 高温保护）
  sh "$ROOT/webui.sh" set ENABLED=1 ENABLE_THRESHOLD=80 DISABLE_THRESHOLD=75 SCHEDULE_ENABLED=0 TEMP_PROTECT=1 TEMP_HIGH=42 TEMP_LOW=38 >/dev/null
  printf '78\n' > "$SYS_SANDBOX/sys/class/power_supply/battery/capacity"
  printf '330\n' > "$SYS_SANDBOX/sys/class/power_supply/battery/temp"
  printf '100\n' > "$SYS_SANDBOX/sys/devices/platform/soc/soc:smart_charge/soc_limit"
  printf '0\n' > "$SYS_SANDBOX/sys/devices/platform/soc/soc:smart_charge/smart_night"

  # 模拟 logcat：从控制管道读取注入的事件行并实时输出到 stdout
  MOCK_SRC="$TMP_BASE/mock_events.fifo"
  mkfifo "$MOCK_SRC"
  MOCK_LOGCAT="$TMP_BASE/fake_logcat"
  cat > "$MOCK_LOGCAT" <<EOF
#!/usr/bin/env bash
exec 7<>"$MOCK_SRC"
while IFS= read -r line <&7; do
  printf '%s\n' "\$line"
done
EOF
  chmod 755 "$MOCK_LOGCAT"

  emit_event() {
    ( exec 6<>"$MOCK_SRC"; printf '%s\n' "$1" >&6 )
  }

  # 模拟前台应用 logcat
  MOCK_APP_SRC="$TMP_BASE/mock_app_events.fifo"
  mkfifo "$MOCK_APP_SRC"
  MOCK_APP_LOGCAT="$TMP_BASE/fake_app_logcat"
  cat > "$MOCK_APP_LOGCAT" <<EOF
#!/usr/bin/env bash
exec 7<>"$MOCK_APP_SRC"
while IFS= read -r line <&7; do
  printf '%s\n' "\$line"
done
EOF
  chmod 755 "$MOCK_APP_LOGCAT"

  emit_app_event() {
    ( exec 6<>"$MOCK_APP_SRC"; printf '%s\n' "$1" >&6 )
  }

  wait_node_val() {
    _f="$1"; _want="$2"; _i=0
    while [ "$_i" -lt 40 ]; do
      [ "$(tr -d '\r\n' < "$_f" 2>/dev/null)" = "$_want" ] && return 0
      sleep 0.1; _i=$((_i + 1))
    done
    return 1
  }

  export BYPASS_LOGCAT_BIN="$MOCK_LOGCAT"
  export BYPASS_APP_LOGCAT_BIN="$MOCK_APP_LOGCAT"
  MOCK_BG_FILE="$TMP_BASE/mock_bg_apps"
  : > "$MOCK_BG_FILE"
  export BYPASS_MOCK_BG_FILE="$MOCK_BG_FILE"
  sh "$ROOT/bypassd.sh" >/dev/null 2>&1 &
  DP=$!

  # 等待 FIFO 就绪
  _w=0
  while [ ! -p "$EVENT_FIFO" ] && [ "$_w" -lt 40 ]; do sleep 0.1; _w=$((_w + 1)); done

  if [ -p "$EVENT_FIFO" ] && kill -0 "$DP" 2>/dev/null; then
    ok "bypassd.sh 启动成功并建立事件 FIFO (PID=$DP)"

    # 场景 A：初始 78% → 正常充电 (soc_limit=100)
    wait_node_val "$SOC_FOUND" "100" && ok "78% 初始状态保持正常充电 (soc_limit=100)" || fail "初始 soc_limit 异常"

    # 场景 B：模拟电量升至 80% → 事件直驱，无需等待任何轮询，瞬间停充 (soc_limit=79)
    printf '80\n' > "$SYS_SANDBOX/sys/class/power_supply/battery/capacity"
    emit_event "I/battery_level: [80,4250,330]"
    wait_node_val "$SOC_FOUND" "79" && ok "battery_level=80 事件直驱瞬间停充 (soc_limit=79)" || fail "80% 未触发停充 (got=$(cat "$SOC_FOUND"))"

    # 场景 C：滞回区 76% → 维持停充 (soc_limit=79)
    printf '76\n' > "$SYS_SANDBOX/sys/class/power_supply/battery/capacity"
    emit_event "I/battery_level: [76,4120,320]"
    sleep 1.2
    assert_eq "$(tr -d '\r\n' < "$SOC_FOUND")" "79" "滞回区 76% 维持旁路不抖动 (soc_limit=79)"

    # 场景 C2：高温保护开启时，同电量(76%)且低温(26.0°C)的电压微变事件必须零开销跳过，不误唤醒 reconcile
    printf '100\n' > "$SOC_FOUND"
    emit_event "I/battery_level: [76,4125,260]"
    sleep 0.6
    assert_eq "$(tr -d '\r\n' < "$SOC_FOUND")" "100" "高温保护开启时低温电压微变零唤醒跳过"

    # 场景 C3：滞回区内遭外部 HAL 静默清零(soc_limit=100)，守卫/唤醒后按逻辑滞回态 HYST_BYPASS 自动拉回停充(79)
    sh "$ROOT/webui.sh" wake >/dev/null
    wait_node_val "$SOC_FOUND" "79" && ok "滞回区遭外部清零后按逻辑滞回态自动恢复旁路 (soc_limit=79)" || fail "滞回区外部清零未能自动拉回 (got=$(cat "$SOC_FOUND"))"

    # 场景 C4：原本处于滞回旁路区(76%)时进出指定应用，退出应用后必须继续维持常规滞回旁路(79)，不得提前恢复充电
    sh "$ROOT/webui.sh" apps_set "com.miHoYo.Yuanshen" >/dev/null
    sh "$ROOT/webui.sh" set APP_BYPASS=1 APP_EXIT_DELAY=0 >/dev/null
    _aw0=0
    while { [ ! -f "$APP_FEEDER_PID_FILE" ] || [ ! -f "$APP_LOGCAT_PID_FILE" ]; } && [ "$_aw0" -lt 40 ]; do sleep 0.1; _aw0=$((_aw0 + 1)); done
    sleep 0.2
    emit_app_event "I/wm_set_resumed_activity: [0,com.miHoYo.Yuanshen/.MainActivity,resumeTopActivity]"
    wait_node_val "$SOC_FOUND" "75" && ok "滞回区内打开指定应用切入应用旁路 (soc_limit=75)" || fail "滞回区打开指定应用未生效 (got=$(cat "$SOC_FOUND"))"
    emit_app_event "I/wm_set_resumed_activity: [0,com.miui.home/.launcher.Launcher,resumeTopActivity]"
    wait_node_val "$SOC_FOUND" "79" && ok "滞回区退出指定应用后继续维持常规旁路 (soc_limit=79，不提前补电)" || fail "滞回区退出应用后误提前充电 (got=$(cat "$SOC_FOUND"))"
    sh "$ROOT/webui.sh" set APP_BYPASS=0 >/dev/null
    sh "$ROOT/webui.sh" apps_set "" >/dev/null

    # 场景 D：降至 75% → 事件直驱恢复充电 (soc_limit=100)
    printf '75\n' > "$SYS_SANDBOX/sys/class/power_supply/battery/capacity"
    emit_event "I/battery_level: [75,4080,315]"
    wait_node_val "$SOC_FOUND" "100" && ok "battery_level=75 事件直驱恢复充电 (soc_limit=100)" || fail "75% 未恢复充电"

    # 场景 E：高温保护 43.0°C → 暂停充电 (soc_limit=74)，回落 37.5°C → 恢复 (soc_limit=100)
    printf '430\n' > "$SYS_SANDBOX/sys/class/power_supply/battery/temp"
    emit_event "I/battery_level: [75,4090,430]"
    wait_node_val "$SOC_FOUND" "74" && ok "43.0°C 触发高温暂停充电 (soc_limit=74)" || fail "高温保护未触发 (got=$(cat "$SOC_FOUND"))"
    printf '375\n' > "$SYS_SANDBOX/sys/class/power_supply/battery/temp"
    emit_event "I/battery_level: [75,4090,375]"
    wait_node_val "$SOC_FOUND" "100" && ok "37.5°C 降温解除高温保护 (soc_limit=100)" || fail "降温未解除高温保护"

    # 场景 F：立即旁路 at 77%（滞回区内！）→ 停充 (soc_limit=76)；点「自动规则」必须立即恢复充电 (soc_limit=100)！
    printf '77\n' > "$SYS_SANDBOX/sys/class/power_supply/battery/capacity"
    sh "$ROOT/webui.sh" override bypass >/dev/null
    wait_node_val "$SOC_FOUND" "76" && ok "滞回区内 77% 一键立即旁路停充 (soc_limit=76)" || fail "77% 立即旁路未生效 (got=$(cat "$SOC_FOUND"))"
    sh "$ROOT/webui.sh" override auto >/dev/null
    wait_node_val "$SOC_FOUND" "100" && ok "滞回区内退出立即旁路后立即恢复充电 (soc_limit=100)" || fail "退出立即旁路卡在滞回区！(got=$(cat "$SOC_FOUND"))"

    # 场景 F2：立即旁路 at 55% → 停充 (soc_limit=54)；拔电 → 自动解除临时模式、恢复 100 且撤除定时器（零唤醒！）
    printf '55\n' > "$SYS_SANDBOX/sys/class/power_supply/battery/capacity"
    sh "$ROOT/webui.sh" override bypass >/dev/null
    wait_node_val "$SOC_FOUND" "54" && ok "一键立即旁路锁定 55% 停充 (soc_limit=54)" || fail "立即旁路未生效 (got=$(cat "$SOC_FOUND"))"

    # 场景 F3：指定应用自动旁路（插电按需监听、进应用即停充、短切小窗防抖、超时退出恢复、锁屏立即退出）
    printf '50\n' > "$SYS_SANDBOX/sys/class/power_supply/battery/capacity"
    sh "$ROOT/webui.sh" override auto >/dev/null
    wait_node_val "$SOC_FOUND" "100"
    sh "$ROOT/webui.sh" apps_set "com.miHoYo.Yuanshen" >/dev/null
    sh "$ROOT/webui.sh" set APP_BYPASS=1 APP_EXIT_DELAY=2 >/dev/null
    _aw=0
    while { [ ! -f "$APP_FEEDER_PID_FILE" ] || [ ! -f "$APP_LOGCAT_PID_FILE" ]; } && [ "$_aw" -lt 40 ]; do sleep 0.1; _aw=$((_aw + 1)); done
    sleep 0.2
    [ -f "$APP_FEEDER_PID_FILE" ] && [ -f "$APP_LOGCAT_PID_FILE" ] && ok "插电且开启应用旁路后按需拉起前台应用事件流" || fail "未拉起前台应用事件流"

    emit_app_event "I/wm_set_resumed_activity: [0,com.miHoYo.Yuanshen/.MainActivity,resumeTopActivity]"
    wait_node_val "$SOC_FOUND" "49" && ok "打开指定应用(50%)事件直驱瞬间停充 (soc_limit=49)" || fail "打开指定应用未触发停充 (got=$(cat "$SOC_FOUND"))"
    assert_eq "$(read_line "$APP_STATE_FILE")" "com.miHoYo.Yuanshen" "运行态准确记录当前触发旁路的包名"

    # 短切非白名单弹窗后 0.4s 切回游戏 → 防抖期间保持旁路不抖动
    emit_app_event "I/wm_set_resumed_activity: [0,com.tencent.mm/.Popup,resumeTopActivity]"
    sleep 0.4
    emit_app_event "I/wm_set_resumed_activity: [0,com.miHoYo.Yuanshen/.MainActivity,resumeTopActivity]"
    sleep 0.3
    assert_eq "$(tr -d '\r\n' < "$SOC_FOUND")" "49" "切出弹窗后迅速返回游戏，防抖维持旁路不抖动"

    # 切回桌面并超过 2s 退出延迟 → 自动退出应用旁路并恢复充电
    emit_app_event "I/wm_set_resumed_activity: [0,com.miui.home/.launcher.Launcher,resumeTopActivity]"
    wait_node_val "$SOC_FOUND" "100" && ok "离开指定应用超过延迟后自动恢复充电 (soc_limit=100)" || fail "离开指定应用后未恢复充电 (got=$(cat "$SOC_FOUND"))"

    # 再次进入游戏后锁屏(screen_toggled: 0) → 立即退出应用旁路恢复充电
    emit_app_event "I/wm_set_resumed_activity: [0,com.miHoYo.Yuanshen/.MainActivity,resumeTopActivity]"
    wait_node_val "$SOC_FOUND" "49" && ok "再次打开游戏重新触发停充 (soc_limit=49)" || fail "二次打开游戏未触发停充"
    emit_app_event "I/screen_toggled: 0"
    wait_node_val "$SOC_FOUND" "100" && ok "锁屏(screen_toggled:0)立即暂停应用旁路并恢复充电" || fail "锁屏未退出应用旁路 (got=$(cat "$SOC_FOUND"))"

    # 场景 F4：后台/投屏保活旁路 (APP_BYPASS_BG=1) — 解决 CarWith 车机投屏 / 后台导航 / 音乐息屏保活
    R_BG_BAD=$(sh "$ROOT/webui.sh" set APP_BYPASS_BG=2 2>&1)
    assert_contains "$R_BG_BAD" "ERR=bad_value" "非法 APP_BYPASS_BG=2 被后端拦截"
    sh "$ROOT/webui.sh" apps_set "com.miui.carlink,com.salt.music" >/dev/null
    R_BG_ON=$(sh "$ROOT/webui.sh" set_status APP_BYPASS=1 APP_BYPASS_BG=1 APP_EXIT_DELAY=1)
    assert_contains "$R_BG_ON" "APP_BYPASS_BG=1;" "set_status 原子保存并回传 APP_BYPASS_BG=1"

    # 无需任何前台事件：检测到后台/投屏活跃服务(com.miui.carlink)自动进入旁路
    printf 'com.miui.carlink\n' > "$MOCK_BG_FILE"
    send_event "EVT:WAKE"
    wait_node_val "$SOC_FOUND" "49" && ok "APP_BYPASS_BG=1 无需主屏前台，命中后台/投屏应用即刻旁路 (soc_limit=49)" || fail "后台/投屏应用未触发旁路 (got=$(cat "$SOC_FOUND"))"
    assert_eq "$(read_line "$APP_STATE_FILE")" "com.miui.carlink" "运行态记录后台/投屏旁路包名 (com.miui.carlink)"

    # 锁屏(screen_toggled: 0)期间仍保持旁路不退
    emit_app_event "I/screen_toggled: 0"
    sleep 0.5
    assert_eq "$(tr -d '\r\n' < "$SOC_FOUND")" "49" "APP_BYPASS_BG=1 锁屏后后台/投屏应用继续保持旁路不退"

    # 切回主屏前台打开音乐再退回桌面超过 APP_EXIT_DELAY(1s) → 后台服务仍在故保持旁路
    printf 'com.salt.music\n' > "$MOCK_BG_FILE"
    emit_app_event "I/wm_set_resumed_activity: [0,com.salt.music/.PlayerActivity,resumeTopActivity]"
    sleep 0.2
    emit_app_event "I/wm_set_resumed_activity: [0,com.miui.home/.launcher.Launcher,resumeTopActivity]"
    sleep 1.4
    assert_eq "$(tr -d '\r\n' < "$SOC_FOUND")" "49" "退回桌面超过退出延迟后，活跃后台音乐继续保持旁路 (soc_limit=49)"

    # 后台音乐/投屏停止（清空活跃列表）→ 自动退出旁路恢复充电
    : > "$MOCK_BG_FILE"
    send_event "EVT:WAKE"
    wait_node_val "$SOC_FOUND" "100" && ok "后台/投屏应用停止活跃后自动退出旁路并恢复充电 (soc_limit=100)" || fail "后台应用停止后未恢复充电 (got=$(cat "$SOC_FOUND"))"

    # 后台旁路生效期间关闭 APP_BYPASS_BG=0 → 立即退出后台旁路
    printf 'com.miui.carlink\n' > "$MOCK_BG_FILE"
    send_event "EVT:WAKE"
    wait_node_val "$SOC_FOUND" "49" >/dev/null
    sh "$ROOT/webui.sh" set APP_BYPASS_BG=0 >/dev/null
    wait_node_val "$SOC_FOUND" "100" && ok "运行中关闭 APP_BYPASS_BG=0 立即退出后台旁路 (soc_limit=100)" || fail "关闭 APP_BYPASS_BG=0 后未退出后台旁路 (got=$(cat "$SOC_FOUND"))"

    # 恢复 APP_BYPASS_BG=1 + 后台活跃态，再拔电 → 必须彻底撤除定时器与前台监听（未插电零唤醒）
    sh "$ROOT/webui.sh" set APP_BYPASS_BG=1 >/dev/null
    wait_node_val "$SOC_FOUND" "49" >/dev/null
    sh "$ROOT/webui.sh" override bypass >/dev/null

    printf '0\n' > "$SYS_SANDBOX/sys/class/power_supply/usb/online"
    printf 'Discharging\n' > "$SYS_SANDBOX/sys/class/power_supply/battery/status"
    emit_event "I/battery_status: [3,2,1,0,Li-poly]"
    wait_node_val "$SOC_FOUND" "100" && ok "拔电瞬间恢复 soc_limit=100" || fail "拔电未恢复 soc_limit"
    _tw=0
    while { [ -f "$TIMER_PID_FILE" ] || [ -f "$TIMER_SLEEP_PID_FILE" ] || [ -f "$APP_FEEDER_PID_FILE" ] || [ -f "$APP_LOGCAT_PID_FILE" ]; } && [ "$_tw" -lt 30 ]; do
      sleep 0.1; _tw=$((_tw + 1))
    done
    assert_eq "$(read_override)" "auto" "拔电自动清除临时覆盖模式"
    if [ ! -f "$TIMER_PID_FILE" ] && [ ! -f "$TIMER_SLEEP_PID_FILE" ] && [ ! -f "$APP_FEEDER_PID_FILE" ] && [ ! -f "$APP_LOGCAT_PID_FILE" ]; then
      ok "未插电零唤醒：已撤除全部定时器及前台应用监听进程"
    else
      fail "未插电仍残留定时器或应用监听进程！(timer=$(cat "$TIMER_PID_FILE" 2>/dev/null) app_feeder=$(cat "$APP_FEEDER_PID_FILE" 2>/dev/null))"
    fi
    : > "$MOCK_BG_FILE"
    sh "$ROOT/webui.sh" set APP_BYPASS=0 APP_BYPASS_BG=0 >/dev/null
    sh "$ROOT/webui.sh" apps_set "" >/dev/null

    # 场景 G：EVT:STOP 优雅退出且退出码为 4
    send_event "EVT:STOP"
    wait "$DP"
    DRC=$?
    assert_eq "$DRC" "4" "EVT:STOP 优雅退出返回约定码 4"
    if [ ! -e "$EVENT_FIFO" ] && [ ! -d "$DAEMON_LOCK" ]; then
      ok "退出后自动释放锁与 FIFO，无残留"
    else
      fail "退出后锁或 FIFO 未清理"
    fi

    # 场景 G2：守护进程内热切换精确↔兼容模式 + 立即旁路联动拔电/低电自动关总开关
    printf '1\n' > "$SYS_SANDBOX/sys/class/power_supply/usb/online"
    printf 'Charging\n' > "$SYS_SANDBOX/sys/class/power_supply/battery/status"
    printf '82\n' > "$SYS_SANDBOX/sys/class/power_supply/battery/capacity"
    printf '320\n' > "$SYS_SANDBOX/sys/class/power_supply/battery/temp"
    printf '100\n' > "$SOC_FOUND"
    printf '0\n' > "$FOUND"
    sh "$ROOT/webui.sh" set ENABLED=1 MODE_PREF=precise ENABLE_THRESHOLD=80 DISABLE_THRESHOLD=75 LOW_BATT_SAFETY=30 SCHEDULE_ENABLED=0 TEMP_PROTECT=0 APP_BYPASS=0 >/dev/null
    sh "$ROOT/bypassd.sh" >/dev/null 2>&1 &
    DP2=$!
    _w2=0
    while [ ! -p "$EVENT_FIFO" ] && [ "$_w2" -lt 40 ]; do sleep 0.1; _w2=$((_w2 + 1)); done
    if [ -p "$EVENT_FIFO" ] && kill -0 "$DP2" 2>/dev/null; then
      wait_node_val "$SOC_FOUND" "79" && ok "热切换前置：精确模式 82% 停充 (soc_limit=79)" || fail "热切换前置失败"
      sh "$ROOT/webui.sh" set MODE_PREF=compat >/dev/null
      wait_node_val "$FOUND" "1" && wait_node_val "$SOC_FOUND" "100" && \
        ok "运行中热切兼容模式：旧 soc_limit 自动复位 100，新 smart_night=1 接管" || \
        fail "运行中热切兼容模式失败 (soc=$(cat "$SOC_FOUND") night=$(cat "$FOUND"))"
      sh "$ROOT/webui.sh" set MODE_PREF=precise >/dev/null
      wait_node_val "$SOC_FOUND" "79" && wait_node_val "$FOUND" "0" && \
        ok "运行中切回精确模式：旧 smart_night 复位 0，soc_limit=79 恢复" || \
        fail "运行中切回精确模式失败 (soc=$(cat "$SOC_FOUND") night=$(cat "$FOUND"))"
      # 模拟联动开启立即旁路，电量跌到 30% 安全线 → 自动解除并联动关闭总开关退出(rc=4)
      printf '35\n' > "$SYS_SANDBOX/sys/class/power_supply/battery/capacity"
      set_override "bypass:35:autoen"
      send_event "EVT:RELOAD"
      wait_node_val "$SOC_FOUND" "34" && ok "联动立即旁路锁定 35% (soc_limit=34)" || fail "联动立即旁路未生效"
      printf '30\n' > "$SYS_SANDBOX/sys/class/power_supply/battery/capacity"
      emit_event "I/battery_level: [30,3800,320]"
      wait "$DP2"
      DRC2=$?
      load_config "$CONF_FILE"
      assert_eq "$DRC2/$ENABLED/$(read_override)" "4/0/auto" "联动立即旁路触及 30% 安全线自动解除并联动关闭总开关"
    else
      fail "热切换/联动测试守护未能启动"
      kill -9 "$DP2" 2>/dev/null
    fi

    # 场景 G3：联动立即旁路期间拔电 → 自动解除并联动关闭总开关退出(rc=4)
    printf '1\n' > "$SYS_SANDBOX/sys/class/power_supply/usb/online"
    printf 'Charging\n' > "$SYS_SANDBOX/sys/class/power_supply/battery/status"
    printf '60\n' > "$SYS_SANDBOX/sys/class/power_supply/battery/capacity"
    load_config "$CONF_FILE"
    ENABLED=1; MODE_PREF=precise; save_config "$CONF_FILE"
    rm -f "$STOP_FLAG"
    set_override "bypass:60:autoen"
    sh "$ROOT/bypassd.sh" >/dev/null 2>&1 &
    DP3=$!
    _w3=0
    while [ ! -p "$EVENT_FIFO" ] && [ "$_w3" -lt 40 ]; do sleep 0.1; _w3=$((_w3 + 1)); done
    if [ -p "$EVENT_FIFO" ] && kill -0 "$DP3" 2>/dev/null; then
      wait_node_val "$SOC_FOUND" "59" >/dev/null
      printf '0\n' > "$SYS_SANDBOX/sys/class/power_supply/usb/online"
      printf 'Discharging\n' > "$SYS_SANDBOX/sys/class/power_supply/battery/status"
      emit_event "I/battery_status: [3,2,1,0,Li-poly]"
      wait "$DP3"
      DRC3=$?
      load_config "$CONF_FILE"
      assert_eq "$DRC3/$ENABLED/$(read_override)" "4/0/auto" "联动立即旁路拔电自动解除并联动关闭总开关"
    else
      fail "联动拔电测试守护未能启动"
      kill -9 "$DP3" 2>/dev/null
    fi
    printf '1\n' > "$SYS_SANDBOX/sys/class/power_supply/usb/online"
    printf 'Charging\n' > "$SYS_SANDBOX/sys/class/power_supply/battery/status"
    printf '80\n' > "$SYS_SANDBOX/sys/class/power_supply/battery/capacity"
    load_config "$CONF_FILE"
    ENABLED=1; save_config "$CONF_FILE"
    sh "$ROOT/webui.sh" stop >/dev/null 2>&1
    rm -f "$STOP_FLAG"

    # 场景 H：OPLUS (oplus_mmi) 真旁路事件驱动守护集成测试（1-100% 阈值 + 滞回 + 立即旁路 + 拔电复位）
    OP_INT_SYS="$TMP_BASE/op_int_sys"
    OP_INT_DATA="$TMP_BASE/op_int_data"
    mkdir -p "$OP_INT_SYS/sys/class/oplus_chg/battery" \
             "$OP_INT_SYS/sys/class/power_supply/battery" \
             "$OP_INT_SYS/sys/class/power_supply/usb" \
             "$OP_INT_DATA"
    OP_MMI="$OP_INT_SYS/sys/class/oplus_chg/battery/mmi_charging_enable"
    printf '1\n' > "$OP_MMI"
    printf '76\n' > "$OP_INT_SYS/sys/class/power_supply/battery/capacity"
    printf 'Charging\n' > "$OP_INT_SYS/sys/class/power_supply/battery/status"
    printf '%s\n' '-608' > "$OP_INT_SYS/sys/class/power_supply/battery/current_now"
    printf '4299000\n' > "$OP_INT_SYS/sys/class/power_supply/battery/voltage_now"
    printf '250\n' > "$OP_INT_SYS/sys/class/power_supply/battery/temp"
    printf 'Fast\n' > "$OP_INT_SYS/sys/class/power_supply/battery/charge_type"
    printf '1\n' > "$OP_INT_SYS/sys/class/power_supply/usb/online"
    printf 'USB_PD\n' > "$OP_INT_SYS/sys/class/power_supply/usb/type"

    BYPASS_SYS_ROOT="$OP_INT_SYS" BYPASS_DATA_DIR="$OP_INT_DATA" sh "$ROOT/webui.sh" set ENABLED=1 ENABLE_THRESHOLD=80 DISABLE_THRESHOLD=75 SCHEDULE_ENABLED=0 TEMP_PROTECT=0 >/dev/null
    OP_MOCK_SRC="$TMP_BASE/op_mock_events.fifo"
    mkfifo "$OP_MOCK_SRC"
    OP_MOCK_LOGCAT="$TMP_BASE/op_fake_logcat"
    cat > "$OP_MOCK_LOGCAT" <<EOF
#!/usr/bin/env bash
exec 7<>"$OP_MOCK_SRC"
while IFS= read -r line <&7; do
  printf '%s\n' "\$line"
done
EOF
    chmod 755 "$OP_MOCK_LOGCAT"
    op_emit() { ( exec 6<>"$OP_MOCK_SRC"; printf '%s\n' "$1" >&6 ); }

    BYPASS_SYS_ROOT="$OP_INT_SYS" BYPASS_DATA_DIR="$OP_INT_DATA" BYPASS_LOGCAT_BIN="$OP_MOCK_LOGCAT" sh "$ROOT/bypassd.sh" >/dev/null 2>&1 &
    OP_DP=$!
    _ow=0
    while [ ! -p "$OP_INT_DATA/run/event.fifo" ] && [ "$_ow" -lt 40 ]; do sleep 0.1; _ow=$((_ow + 1)); done
    if [ -p "$OP_INT_DATA/run/event.fifo" ] && kill -0 "$OP_DP" 2>/dev/null; then
      wait_node_val "$OP_MMI" "1" && ok "OPLUS 守护 76% 保持正常充电 (mmi_charging_enable=1)" || fail "OPLUS 初始状态异常"
      printf '80\n' > "$OP_INT_SYS/sys/class/power_supply/battery/capacity"
      op_emit "I/battery_level: [80,4250,260]"
      wait_node_val "$OP_MMI" "0" && ok "OPLUS 80% 事件直驱瞬间停充 (mmi_charging_enable=0)" || fail "OPLUS 80% 未停充 (got=$(cat "$OP_MMI"))"
      printf '77\n' > "$OP_INT_SYS/sys/class/power_supply/battery/capacity"
      op_emit "I/battery_level: [77,4180,260]"
      sleep 0.3
      assert_eq "$(tr -d '\r\n' < "$OP_MMI")" "0" "OPLUS 滞回区 77% 维持真旁路不抖动"
      printf '75\n' > "$OP_INT_SYS/sys/class/power_supply/battery/capacity"
      op_emit "I/battery_level: [75,4120,255]"
      wait_node_val "$OP_MMI" "1" && ok "OPLUS 75% 事件直驱恢复充电 (mmi_charging_enable=1)" || fail "OPLUS 75% 未恢复充电"
      # 50% 一键立即旁路（验证 <80% 任意电量真旁路）
      printf '50\n' > "$OP_INT_SYS/sys/class/power_supply/battery/capacity"
      BYPASS_SYS_ROOT="$OP_INT_SYS" BYPASS_DATA_DIR="$OP_INT_DATA" sh "$ROOT/webui.sh" override bypass >/dev/null
      wait_node_val "$OP_MMI" "0" && ok "OPLUS 50% 一键立即旁路停充 (mmi_charging_enable=0)" || fail "OPLUS 50% 立即旁路未生效"
      # 拔电复位回 1
      printf '0\n' > "$OP_INT_SYS/sys/class/power_supply/usb/online"
      printf 'Discharging\n' > "$OP_INT_SYS/sys/class/power_supply/battery/status"
      op_emit "I/battery_status: [3,2,1,0,Li-poly]"
      wait_node_val "$OP_MMI" "1" && ok "OPLUS 拔电自动复位 mmi_charging_enable=1" || fail "OPLUS 拔电未复位"
      BYPASS_SYS_ROOT="$OP_INT_SYS" BYPASS_DATA_DIR="$OP_INT_DATA" sh "$ROOT/webui.sh" stop >/dev/null 2>&1
      wait "$OP_DP" 2>/dev/null
    else
      fail "OPLUS 集成测试守护未能启动"
      kill -9 "$OP_DP" 2>/dev/null
    fi
  else
    fail "bypassd.sh 未能启动"
    kill -9 "$DP" 2>/dev/null
  fi
  unset BYPASS_LOGCAT_BIN BYPASS_APP_LOGCAT_BIN BYPASS_MOCK_BG_FILE
else
  skip "当前宿主环境不支持 mkfifo，跳过 FIFO 实时事件流集成测试"
fi

# ------------------------------------------------------------
echo
echo "=== 6.5 电流正负方向自动识别与归一化测试 (CUR_SIGN) ==="
# ------------------------------------------------------------
INV_SYS="$TMP_BASE/inv_sys"
INV_DATA="$TMP_BASE/inv_data"
mkdir -p "$INV_SYS/sys/class/power_supply/battery" "$INV_SYS/sys/class/power_supply/usb" "$INV_DATA"
printf '1\n' > "$INV_SYS/sys/class/power_supply/battery/night_charging"
printf '84\n' > "$INV_SYS/sys/class/power_supply/battery/capacity"
printf 'Discharging\n' > "$INV_SYS/sys/class/power_supply/battery/status"
printf '%s\n' '-420000' > "$INV_SYS/sys/class/power_supply/battery/current_now"
printf '3970000\n' > "$INV_SYS/sys/class/power_supply/battery/voltage_now"
printf '284\n' > "$INV_SYS/sys/class/power_supply/battery/temp"
printf 'N/A\n' > "$INV_SYS/sys/class/power_supply/battery/charge_type"
printf '0\n' > "$INV_SYS/sys/class/power_supply/usb/online"
printf 'USB_PD\n' > "$INV_SYS/sys/class/power_supply/usb/type"

# 1. 反向内核未插电放电上报 -420mA → 自动标定 CUR_SIGN=-1 并归一化为 +420000 uA（放电正值）
INV_ST1=$(BYPASS_SYS_ROOT="$INV_SYS" BYPASS_DATA_DIR="$INV_DATA" sh "$ROOT/webui.sh" status)
assert_contains "$INV_ST1" "CUR_SIGN=-1;" "反向内核未插电负电流自动标定 CUR_SIGN=-1"
assert_contains "$INV_ST1" "CURRENT=420000;" "反向内核放电电流归一化为正值 (+420000 uA)"
assert_eq "$(tr -d '\r\n' < "$INV_DATA/state/cur_sign" 2>/dev/null)" "-1" "CUR_SIGN=-1 持久化缓存至 state/cur_sign"

# 2. 反向内核插电充电上报 +769mA（网友截图同款）→ 命中缓存取反为 -769000 uA（充电负值），且 compat 模式正确识别正在充电(BYPASS=0)
printf '1\n' > "$INV_SYS/sys/class/power_supply/usb/online"
printf 'Charging\n' > "$INV_SYS/sys/class/power_supply/battery/status"
printf 'Fast\n' > "$INV_SYS/sys/class/power_supply/battery/charge_type"
printf '769000\n' > "$INV_SYS/sys/class/power_supply/battery/current_now"
INV_ST2=$(BYPASS_SYS_ROOT="$INV_SYS" BYPASS_DATA_DIR="$INV_DATA" sh "$ROOT/webui.sh" status)
assert_contains "$INV_ST2" "CUR_SIGN=-1;" "插电态继续沿用已缓存 CUR_SIGN=-1"
assert_contains "$INV_ST2" "CURRENT=-769000;" "反向内核充电 +769mA 归一化为 -769000 uA（UI 正确显示「充 3.1 W」）"
assert_contains "$INV_ST2" "BYPASS=0;" "反向内核 compat 仍在充电(+769mA)时准确判定 BYPASS=0"

# 3. 反向内核进入旁路电流降为 +15mA → 归一化 -15000 uA，准确判定 BYPASS=1
printf '15000\n' > "$INV_SYS/sys/class/power_supply/battery/current_now"
INV_ST3=$(BYPASS_SYS_ROOT="$INV_SYS" BYPASS_DATA_DIR="$INV_DATA" sh "$ROOT/webui.sh" status)
assert_contains "$INV_ST3" "BYPASS=1;" "反向内核电流降至 +15mA 时准确判定 BYPASS=1"

# 4. 标准内核未插电放电上报 +380mA → 自动标定 CUR_SIGN=1 并保持 +380000 uA
STD_DATA="$TMP_BASE/std_data"
mkdir -p "$STD_DATA"
printf '0\n' > "$INV_SYS/sys/class/power_supply/usb/online"
printf 'Discharging\n' > "$INV_SYS/sys/class/power_supply/battery/status"
printf '380000\n' > "$INV_SYS/sys/class/power_supply/battery/current_now"
STD_ST=$(BYPASS_SYS_ROOT="$INV_SYS" BYPASS_DATA_DIR="$STD_DATA" sh "$ROOT/webui.sh" status)
assert_contains "$STD_ST" "CUR_SIGN=1;" "标准内核未插电正电流自动标定 CUR_SIGN=1"
assert_contains "$STD_ST" "CURRENT=380000;" "标准内核放电电流保持正值 (+380000 uA)"

# ------------------------------------------------------------
echo
echo "=== 6.6 内核防死锁写入冷却与连点合并防抖测试 (Layer A + Layer B) ==="
# ------------------------------------------------------------
CD_SYS="$TMP_BASE/cd_sys"
CD_DATA="$TMP_BASE/cd_data"
mkdir -p "$CD_SYS/sys/devices/platform/soc/soc:smart_charge" \
         "$CD_SYS/sys/class/power_supply/battery" \
         "$CD_SYS/sys/class/power_supply/usb" "$CD_DATA"
CD_SN="$CD_SYS/sys/devices/platform/soc/soc:smart_charge/smart_night"
CD_SL="$CD_SYS/sys/devices/platform/soc/soc:smart_charge/soc_limit"
printf '0\n' > "$CD_SN"
printf '100\n' > "$CD_SL"
printf '41\n' > "$CD_SYS/sys/class/power_supply/battery/capacity"
printf 'Charging\n' > "$CD_SYS/sys/class/power_supply/battery/status"
printf '%s\n' '-2000000' > "$CD_SYS/sys/class/power_supply/battery/current_now"
printf '3950000\n' > "$CD_SYS/sys/class/power_supply/battery/voltage_now"
printf '260\n' > "$CD_SYS/sys/class/power_supply/battery/temp"
printf 'Fast\n' > "$CD_SYS/sys/class/power_supply/battery/charge_type"
printf '1\n' > "$CD_SYS/sys/class/power_supply/usb/online"
printf 'USB_PD\n' > "$CD_SYS/sys/class/power_supply/usb/type"

# Layer B：write_node 硬冷却测试（BYPASS_NODE_COOLDOWN_CS=110 = 1.1s）
_cd_rc=$(
  BYPASS_SYS_ROOT="$CD_SYS" BYPASS_DATA_DIR="$CD_DATA" BYPASS_NODE_COOLDOWN_CS=110 bash -c '
    . "$1/lib/common.sh"
    mono_cs_fast; t0=$MONO_CS
    write_node "$2" 40 || exit 11
    write_node "$2" 100 || exit 12
    mono_cs_fast; t1=$MONO_CS
    dt=$((t1 - t0))
    [ "$dt" -ge 90 ] || { echo "TOO_FAST:$dt"; exit 13; }
    [ -s "$NODE_WRITE_CS_FILE" ] || exit 14
    echo "OK:$dt"
  ' _ "$ROOT" "$CD_SL"
)
case "$_cd_rc" in
  OK:*) ok "Layer B write_node 单调硬冷却生效（连续两次写间隔 ${_cd_rc#OK:} cs ≥ 90 cs）" ;;
  *)    fail "Layer B write_node 硬冷却失败: $_cd_rc" ;;
esac

# Layer A：bypassd 高频连点 立即旁路 ↔ 临时充满 合并防抖测试（3.0s 冷却下毫秒级交替切换 5 次，守护零阻塞、中间 0 写节点，到期合并落盘最终态）
if mkfifo "$TMP_BASE/cd_fifo_test" 2>/dev/null; then
  rm -f "$TMP_BASE/cd_fifo_test" "$CD_DATA/run/node_write_cs" "$CD_DATA/bypass.log"
  CD_MOCK_SRC="$TMP_BASE/cd_mock_events.fifo"
  mkfifo "$CD_MOCK_SRC"
  CD_MOCK_LOGCAT="$TMP_BASE/cd_fake_logcat"
  cat > "$CD_MOCK_LOGCAT" <<EOF
#!/usr/bin/env bash
exec 7<>"$CD_MOCK_SRC"
while IFS= read -r line <&7; do
  printf '%s\n' "\$line"
done
EOF
  chmod 755 "$CD_MOCK_LOGCAT"
  BYPASS_SYS_ROOT="$CD_SYS" BYPASS_DATA_DIR="$CD_DATA" sh "$ROOT/webui.sh" set ENABLED=1 ENABLE_THRESHOLD=80 DISABLE_THRESHOLD=75 SCHEDULE_ENABLED=0 TEMP_PROTECT=0 APP_BYPASS=0 >/dev/null
  BYPASS_SYS_ROOT="$CD_SYS" BYPASS_DATA_DIR="$CD_DATA" BYPASS_NODE_COOLDOWN_CS=300 BYPASS_LOGCAT_BIN="$CD_MOCK_LOGCAT" sh "$ROOT/bypassd.sh" >/dev/null 2>&1 &
  CD_DP=$!
  _cw=0
  while [ ! -p "$CD_DATA/run/event.fifo" ] && [ "$_cw" -lt 40 ]; do sleep 0.1; _cw=$((_cw + 1)); done
  if [ -p "$CD_DATA/run/event.fifo" ] && kill -0 "$CD_DP" 2>/dev/null; then
    # 第 1 次点击立即旁路 → 立即写入 soc_limit=40
    printf 'bypass:41\n' > "$CD_DATA/run/override"
    ( exec 6<>"$CD_DATA/run/event.fifo"; printf 'EVT:RELOAD\n' >&6 )
    _cw1=0
    while [ "$(tr -d '\r\n' < "$CD_SL" 2>/dev/null)" != "40" ] && [ "$_cw1" -lt 30 ]; do sleep 0.1; _cw1=$((_cw1 + 1)); done
    assert_eq "$(tr -d '\r\n' < "$CD_SL")" "40" "冷却防抖前置：首次立即旁路无延迟直接写 soc_limit=40"
    # 紧接着 0.25s 内高频交替连点 5 次（最终停在 full），冷却期内不得覆写 soc_limit=100
    for _ov in full "bypass:41" full "bypass:41" full; do
      printf '%s\n' "$_ov" > "$CD_DATA/run/override"
      ( exec 6<>"$CD_DATA/run/event.fifo"; printf 'EVT:RELOAD\n' >&6 )
      sleep 0.04
    done
    sleep 0.3
    assert_eq "$(tr -d '\r\n' < "$CD_SL")" "40" "高频连点冷却期内非阻塞推迟写入（soc_limit 保持 40 不撞内核）"
    # 等待 3.0s 冷却定时器到期 → 自动合并落盘最终态 soc_limit=100
    _cw2=0
    while [ "$(tr -d '\r\n' < "$CD_SL" 2>/dev/null)" != "100" ] && [ "$_cw2" -lt 55 ]; do sleep 0.1; _cw2=$((_cw2 + 1)); done
    assert_eq "$(tr -d '\r\n' < "$CD_SL")" "100" "冷却到期后自动合并落盘最终态（临时充满 -> soc_limit=100）"
    _wcnt=$(grep -cE '停充（soc_limit=|放开充电上限' "$CD_DATA/bypass.log" 2>/dev/null || echo 0)
    assert_eq "$_wcnt" "2" "6 次连续高频切换仅执行 2 次真实硬件写入（防抖合并 100% 生效）"
    BYPASS_SYS_ROOT="$CD_SYS" BYPASS_DATA_DIR="$CD_DATA" BYPASS_NODE_COOLDOWN_CS=300 sh "$ROOT/webui.sh" stop >/dev/null 2>&1
    wait "$CD_DP" 2>/dev/null
  else
    fail "冷却防抖集成测试守护未能启动"
    kill -9 "$CD_DP" 2>/dev/null
  fi
fi

# ------------------------------------------------------------
echo
echo "=== 7. customize.sh 安全闸门、uninstall.sh 还原与 supervise.sh 测试 ==="
# ------------------------------------------------------------
# 7.1 customize.sh 拒绝非法 MODPATH 且绝不删除该目录
BAD_MOD="$TMP_BASE/should_not_delete"
mkdir -p "$BAD_MOD"
printf 'KEEP\n' > "$BAD_MOD/important"
if MODPATH="$BAD_MOD" sh "$ROOT/customize.sh" >/dev/null 2>&1; then
  fail "customize.sh 放行了非法 MODPATH"
else
  ok "customize.sh 拒绝非法 MODPATH"
fi
[ -f "$BAD_MOD/important" ] && ok "非法 MODPATH 目录毫发无损（防误删闸门生效）" || fail "非法 MODPATH 被误删！"

# 7.2 uninstall.sh 按 orig.env 还原 smart_night 与 soc_limit 并删除数据目录
U_DATA="$TMP_BASE/udata"
mkdir -p "$U_DATA"
printf '1\n' > "$SYS_SANDBOX/sys/devices/platform/soc/soc:smart_charge/smart_night"
printf '67\n' > "$SYS_SANDBOX/sys/devices/platform/soc/soc:smart_charge/soc_limit"
cat > "$U_DATA/orig.env" <<EOF
ORIG_NODE=$SYS_SANDBOX/sys/devices/platform/soc/soc:smart_charge/smart_night
ORIG_NIGHT_VAL=0
ORIG_NIGHT_MODE=644
ORIG_SOC_FILE=$SYS_SANDBOX/sys/devices/platform/soc/soc:smart_charge/soc_limit
ORIG_SOC_VAL=100
EOF
MODULE_DIR="$ROOT" BYPASS_DATA_DIR="$U_DATA" BYPASS_SYS_ROOT="$SYS_SANDBOX" sh "$ROOT/uninstall.sh" >/dev/null 2>&1
assert_eq "$(tr -d '\r\n' < "$SYS_SANDBOX/sys/devices/platform/soc/soc:smart_charge/smart_night")" "0" "uninstall.sh 正确还原 smart_night=0"
assert_eq "$(tr -d '\r\n' < "$SYS_SANDBOX/sys/devices/platform/soc/soc:smart_charge/soc_limit")" "100" "uninstall.sh 正确还原 soc_limit=100"
[ ! -d "$U_DATA" ] && ok "uninstall.sh 彻底清理数据目录" || fail "uninstall.sh 未清理数据目录"

# 7.2b uninstall.sh 正确还原 OPLUS mmi_charging_enable=1
OU_DATA="$TMP_BASE/oudata"
mkdir -p "$OU_DATA"
printf '0\n' > "$OP_SYS/sys/class/oplus_chg/battery/mmi_charging_enable"
cat > "$OU_DATA/orig.env" <<EOF
ORIG_NODE=$OP_SYS/sys/class/oplus_chg/battery/mmi_charging_enable
ORIG_NIGHT_VAL=1
ORIG_NIGHT_MODE=644
EOF
MODULE_DIR="$ROOT" BYPASS_DATA_DIR="$OU_DATA" BYPASS_SYS_ROOT="$OP_SYS" sh "$ROOT/uninstall.sh" >/dev/null 2>&1
assert_eq "$(tr -d '\r\n' < "$OP_SYS/sys/class/oplus_chg/battery/mmi_charging_enable")" "1" "uninstall.sh 正确还原 OPLUS mmi_charging_enable=1"

# 7.3 supervise.sh 在 ENABLED=0（守护退出码 4）时同步退出且不残留锁
S_DATA="$TMP_BASE/sdata"
mkdir -p "$S_DATA"
printf 'ENABLED=0\n' > "$S_DATA/config.conf"
MODULE_DIR="$ROOT" BYPASS_DATA_DIR="$S_DATA" BYPASS_SYS_ROOT="$SYS_SANDBOX" sh "$ROOT/supervise.sh" >/dev/null 2>&1
SRC=$?
assert_eq "$SRC" "0" "supervise.sh 收到守护退出码 4（ENABLED=0）后同步干净退出"
[ ! -d "$S_DATA/run/supervise.lock" ] && ok "supervise.sh 退出后自动释放看护锁" || fail "supervise.sh 残留看护锁"

# ------------------------------------------------------------
echo
echo "=== 8. 模块打包与产物结构验证 ==="
# ------------------------------------------------------------
if command -v python3 >/dev/null 2>&1; then PY=python3; elif command -v python >/dev/null 2>&1; then PY=python; else PY=""; fi
if [ -n "$PY" ]; then
  if "$PY" "$ROOT/build_zip.py" >/dev/null; then
    ok "build_zip.py 打包成功"
    case "$CUR_VER" in
      *beta*|*alpha*|*rc*|*test*|*BETA*|*ALPHA*|*RC*|*TEST*) ZIP_PATH="$ROOT/dist/测试版-bypass-charger-${CUR_VER}.zip" ;;
      *) ZIP_PATH="$ROOT/dist/bypass-charger-${CUR_VER}.zip" ;;
    esac
    if [ -f "$ZIP_PATH" ]; then
      "$PY" - "$ZIP_PATH" <<'PYEOF'
import sys, zipfile
z = zipfile.ZipFile(sys.argv[1])
names = z.namelist()
expected = [
    "META-INF/com/google/android/update-binary",
    "META-INF/com/google/android/updater-script",
    "module.prop", "customize.sh", "service.sh", "supervise.sh",
    "bypassd.sh", "webui.sh", "tile_bridge.sh", "uninstall.sh",
    "lib/common.sh", "lib/applabels.dex", "app/bypass_tiles.apk",
    "webroot/index.html"
]
assert set(names) == set(expected), f"entry mismatch: {names}"
for info in z.infolist():
    assert "\\" not in info.filename, f"backslash in {info.filename}"
    raw = z.read(info.filename)
    perm = (info.external_attr >> 16) & 0o777
    if info.filename.endswith(".dex"):
        assert raw.startswith(b"dex\n035\x00"), f"bad dex header in {info.filename}"
        assert perm == 0o444, f"bad perm {oct(perm)} on {info.filename}"
    elif info.filename.endswith(".apk"):
        assert raw.startswith(b"PK\x03\x04"), f"bad apk header in {info.filename}"
        assert perm == 0o644, f"bad perm {oct(perm)} on {info.filename}"
    else:
        assert b"\r" not in raw, f"CR in {info.filename}"
    if info.filename.endswith(".sh") and info.filename != "lib/common.sh":
        assert perm == 0o755, f"bad perm {oct(perm)} on {info.filename}"
PYEOF
      if [ $? -eq 0 ]; then
        ok "zip 路径正斜杠、Unix 权限位、纯 LF 换行校验全部通过"
      else
        fail "zip 结构校验失败"
      fi
    else
      fail "未生成目标 zip: $ZIP_PATH"
    fi
  else
    fail "build_zip.py 打包失败"
  fi
else
  skip "未检测到 python，跳过打包验证"
fi

echo
echo "============================================================"
echo " 测试统计：通过 $PASS | 失败 $FAIL | 跳过 $SKIP"
echo "============================================================"
[ "$FAIL" -eq 0 ]
