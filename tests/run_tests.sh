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

for f in lib/common.sh bypassd.sh supervise.sh service.sh webui.sh customize.sh uninstall.sh tools/diag.sh tools/probe_charge_nodes.sh tools/reset.sh tools/test_mtk_precise.sh; do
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

# pid_is_daemon cmdline 精准匹配
FAKE_PROC="$TMP_BASE/proc"
mkdir -p "$FAKE_PROC/20001" "$FAKE_PROC/20002" "$FAKE_PROC/20003"
printf 'sh\0%s/bypassd.sh\0' "$ROOT" > "$FAKE_PROC/20001/cmdline"
printf 'sh\0-c\0grep %s/bypassd.sh /tmp/x\0' "$ROOT" > "$FAKE_PROC/20002/cmdline"
printf '/system/bin/app_process64\0zygote\0' > "$FAKE_PROC/20003/cmdline"
PROC_ROOT="$FAKE_PROC"
pid_is_daemon 20001 && ok "pid_is_daemon 匹配真实守护" || fail "pid_is_daemon 未匹配真实守护"
pid_is_daemon 20002 && fail "pid_is_daemon 误匹配含路径参数的无关 shell" || ok "pid_is_daemon 拒绝无关 shell"
pid_is_daemon 20003 && fail "pid_is_daemon 误匹配复用 PID 进程" || ok "pid_is_daemon 拒绝复用 PID 进程"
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

# WebUI 顶部副标题格式验证
grep -q '<div class="h-sub">作者：爱哭的小女孩龍 v<span id="verTx">--</span></div>' "$ROOT/webroot/index.html" && ok "WebUI 顶部副标题为「作者：爱哭的小女孩龍 v版本号」" || fail "WebUI 顶部副标题不匹配"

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

# 日志单行协议
LOG_OUT=$(sh "$ROOT/webui.sh" log)
LOG_LINES=$(printf '%s\n' "$LOG_OUT" | wc -l | tr -d ' ')
assert_eq "$LOG_LINES" "1" "webui.sh log 严格输出单行"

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

  wait_node_val() {
    _f="$1"; _want="$2"; _i=0
    while [ "$_i" -lt 40 ]; do
      [ "$(tr -d '\r\n' < "$_f" 2>/dev/null)" = "$_want" ] && return 0
      sleep 0.1; _i=$((_i + 1))
    done
    return 1
  }

  export BYPASS_LOGCAT_BIN="$MOCK_LOGCAT"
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
    sleep 0.3
    assert_eq "$(tr -d '\r\n' < "$SOC_FOUND")" "79" "滞回区 76% 维持旁路不抖动 (soc_limit=79)"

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

    printf '0\n' > "$SYS_SANDBOX/sys/class/power_supply/usb/online"
    printf 'Discharging\n' > "$SYS_SANDBOX/sys/class/power_supply/battery/status"
    emit_event "I/battery_status: [3,2,1,0,Li-poly]"
    wait_node_val "$SOC_FOUND" "100" && ok "拔电瞬间恢复 soc_limit=100" || fail "拔电未恢复 soc_limit"
    _tw=0
    while { [ -f "$TIMER_PID_FILE" ] || [ -f "$TIMER_SLEEP_PID_FILE" ]; } && [ "$_tw" -lt 30 ]; do
      sleep 0.1; _tw=$((_tw + 1))
    done
    assert_eq "$(read_override)" "auto" "拔电自动清除临时覆盖模式"
    if [ ! -f "$TIMER_PID_FILE" ] && [ ! -f "$TIMER_SLEEP_PID_FILE" ]; then
      ok "未插电零唤醒：已撤除全部定时器进程"
    else
      fail "未插电仍残留定时器进程！(timer=$(cat "$TIMER_PID_FILE" 2>/dev/null) sleep=$(cat "$TIMER_SLEEP_PID_FILE" 2>/dev/null))"
    fi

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
  else
    fail "bypassd.sh 未能启动"
    kill -9 "$DP" 2>/dev/null
  fi
  unset BYPASS_LOGCAT_BIN
else
  skip "当前宿主环境不支持 mkfifo，跳过 FIFO 实时事件流集成测试"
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
    ZIP_PATH="$ROOT/dist/bypass-charger-${CUR_VER}.zip"
    if [ -f "$ZIP_PATH" ]; then
      "$PY" - "$ZIP_PATH" <<'PYEOF'
import sys, zipfile
z = zipfile.ZipFile(sys.argv[1])
names = z.namelist()
expected = [
    "META-INF/com/google/android/update-binary",
    "META-INF/com/google/android/updater-script",
    "module.prop", "customize.sh", "service.sh", "supervise.sh",
    "bypassd.sh", "webui.sh", "uninstall.sh", "lib/common.sh", "webroot/index.html"
]
assert set(names) == set(expected), f"entry mismatch: {names}"
for info in z.infolist():
    assert "\\" not in info.filename, f"backslash in {info.filename}"
    assert b"\r" not in z.read(info.filename), f"CR in {info.filename}"
    perm = (info.external_attr >> 16) & 0o777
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
