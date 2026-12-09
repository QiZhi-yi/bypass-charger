#!/system/bin/sh
# ============================================================
# KsuWebUI 后端 —— 自动旁路供电（版本号见 module.prop，不在此写死）
#
# 作者: 爱哭的小女孩龍（酷安）
# 原版: 酷安@柳下惠77  v9.9（原版无 WebUI，本文件为新增）
#
# 所有读写逻辑集中在这里，前端只负责展示。
# 用法:
#   sh webui.sh status              输出单行状态（; 分隔的 KV）
#   sh webui.sh set KEY VALUE       写配置并回读校验
#   sh webui.sh log                 输出日志（换行转义为 \n）
#   sh webui.sh start|stop          启停守护进程
#
# 注意: KernelSU 的 ksu.exec 同步接口只回传一行输出，
#       所以这里所有命令都必须只输出单行。
# ============================================================

MODULE_DIR="/data/adb/modules/bypass_charger"
# 充电控制节点写操作的串行化锁（与守护进程共用，杜绝并发写死锁）
. "$MODULE_DIR/common.sh"
# 配置放在模块目录外，更新模块时不会被清空
CONF_FILE="/data/adb/bypass_charger/config.sh"
PID_FILE="$MODULE_DIR/daemon.pid"
LOG_FILE="$MODULE_DIR/bypass.log"
CAP_FILE="/sys/class/power_supply/battery/capacity"
STAT_FILE="/sys/class/power_supply/battery/status"
CUR_FILE="/sys/class/power_supply/battery/current_now"
TEMP_FILE="/sys/class/power_supply/battery/temp"

NODE_CACHE="$MODULE_DIR/node.path"

find_node() {
  # 1. 缓存路径仍有效就直接用
  if [ -f "$NODE_CACHE" ]; then
    _c=""; read -r _c 2>/dev/null < "$NODE_CACHE"
    # 缓存文件可能被污染：只采纳白名单内的节点路径，否则重新探测
    if [ -n "$_c" ] && [ -e "$_c" ] && node_path_ok "$_c"; then
      echo "$_c"; return 0
    fi
  fi

  # 2. 公共探测（common.sh，与守护进程、安装脚本共用同一份逻辑），命中后写缓存
  _f=$(find_control_node)
  if [ -n "$_f" ]; then
    echo "$_f" > "$NODE_CACHE" 2>/dev/null
    chmod 644 "$NODE_CACHE" 2>/dev/null
    echo "$_f"; return 0
  fi

  return 1
}

# ------------------------------------------------------------
# 配置：所有项统一放在 $CONF_FILE，每行行尾注释标明功能。
# 顺序固定，便于用户直接编辑；缺失项自动补默认值。
# ------------------------------------------------------------
CONF_KEYS="ENABLED ENABLE_THRESHOLD DISABLE_THRESHOLD CHECK_INTERVAL SCHEDULE_ENABLED SCHEDULE_START SCHEDULE_END"

conf_default() {
  case "$1" in
    ENABLED)            echo 1 ;;
    ENABLE_THRESHOLD)   echo 80 ;;
    DISABLE_THRESHOLD)  echo 75 ;;
    CHECK_INTERVAL)     echo 15 ;;
    SCHEDULE_ENABLED)   echo 0 ;;
    SCHEDULE_START)     echo "23:00" ;;
    SCHEDULE_END)       echo "07:00" ;;
  esac
}

conf_comment() {
  case "$1" in
    ENABLED)            echo "模块总开关：1=启用旁路 / 0=关闭（恢复充电并退出进程）" ;;
    ENABLE_THRESHOLD)   echo "停止充电阈值(%)：电量升到此值开启旁路" ;;
    DISABLE_THRESHOLD)  echo "恢复充电阈值(%)：电量降到此值恢复充电，须低于停止阈值至少 5" ;;
    CHECK_INTERVAL)     echo "巡检间隔(秒)：插电时多久检查一次电量，5-600" ;;
    SCHEDULE_ENABLED)   echo "定时旁路开关：1=仅在下面时段启用 / 0=全天启用" ;;
    SCHEDULE_START)     echo "定时开始时间(HH:MM)" ;;
    SCHEDULE_END)       echo "定时结束时间(HH:MM)，跨午夜时填小于开始时间的值" ;;
  esac
}

# 取配置值：必须剥掉行尾注释，否则回读校验会带上注释导致误判写入失败
read_key() {
  grep "^$1=" "$CONF_FILE" 2>/dev/null | tail -1 | cut -d= -f2- | cut -d'#' -f1 | tr -d ' \t\r'
}

# 按固定顺序重写整份配置：$1/$2 为本次要写入的键与值（可省略＝仅规范化）
render_conf() {
  _out=""
  for _key in $CONF_KEYS; do
    _val=$(read_key "$_key")
    [ -z "$_val" ] && _val=$(conf_default "$_key")
    [ -n "$1" ] && [ "$_key" = "$1" ] && _val="$2"
    _out="$_out$_key=$_val  # $(conf_comment "$_key")
"
  done
  printf '%s' "$_out" > "$CONF_FILE" 2>/dev/null
  chmod 666 "$CONF_FILE" 2>/dev/null
}

ensure_conf() {
  # 配置被污染（非白名单键/值，可能带 $(...) 注入）时整份重置：
  # 清空后走下面的规范化重写（read_key 读不到值 → 全部用默认），
  # 宁可丢一次设置，也绝不让 status 里的 source 执行注入命令。
  if [ -f "$CONF_FILE" ] && ! conf_sane "$CONF_FILE"; then
    : > "$CONF_FILE" 2>/dev/null
  fi
  if [ ! -f "$CONF_FILE" ]; then
    mkdir -p "/data/adb/bypass_charger" 2>/dev/null
    # 迁移旧版：旧配置在模块目录内（先把值读出来，再按新格式重写）
    _OLD_CONF="$MODULE_DIR/config.sh"
    [ -f "$_OLD_CONF" ] && cp "$_OLD_CONF" "$CONF_FILE" 2>/dev/null
  fi
  # 规范化：补齐缺失项、把行上方注释改成行尾注释。
  # 用一次 grep -c 判断 7 个键是否齐全（避免 7 次 read_key 的进程开销），
  # 再用一次 grep -q 判断是否已是行尾注释格式。不合规才重写一次，之后每次 status 都是纯读。
  _need=0
  _n=$(grep -cE '^(ENABLED|ENABLE_THRESHOLD|DISABLE_THRESHOLD|CHECK_INTERVAL|SCHEDULE_ENABLED|SCHEDULE_START|SCHEDULE_END)=' "$CONF_FILE" 2>/dev/null)
  [ "${_n:-0}" -lt 7 ] && _need=1
  grep -q '  # ' "$CONF_FILE" 2>/dev/null || _need=1
  [ "$_need" = "1" ] && render_conf
}

# 原地重写配置：不用 sed -i（目录不可写会失败），直接整份重写，
# 同时保证顺序、注释、缺失项都正确。
write_conf() {
  render_conf "$1" "$2"
}

set_key() {
  k="$1"; v="$2"
  [ -z "$k" ] && { echo "ERR=no_key"; return 1; }
  # 仅允许已知键
  case "$k" in
    ENABLED|ENABLE_THRESHOLD|DISABLE_THRESHOLD|CHECK_INTERVAL|SCHEDULE_ENABLED|SCHEDULE_START|SCHEDULE_END) ;;
    *) echo "ERR=unknown_key"; return 1 ;;
  esac
  # 时间类型（HH:MM）与数值类型分别校验
  case "$k" in
    SCHEDULE_START|SCHEDULE_END)
      case "$v" in
        [01][0-9]:[0-5][0-9]|2[0-3]:[0-5][0-9]) ;;
        *) echo "ERR=bad_time"; return 1 ;;
      esac
      ;;
    *)
      case "$v" in
        ''|*[!0-9]*) echo "ERR=bad_value"; return 1 ;;
      esac
      ;;
  esac
  case "$k" in
    ENABLED|SCHEDULE_ENABLED) [ "$v" -gt 1 ] && { echo "ERR=bad_value"; return 1; } ;;
    ENABLE_THRESHOLD)
      [ "$v" -lt 1 ] || [ "$v" -gt 100 ] && { echo "ERR=out_of_range"; return 1; }
      ;;
    DISABLE_THRESHOLD)
      [ "$v" -lt 1 ] || [ "$v" -gt 100 ] && { echo "ERR=out_of_range"; return 1; }
      # 关系校验：恢复阈值必须低于停止阈值、且至少相差 5%，否则拒绝（防绕过前端直接调后端）
      _et=$(read_key ENABLE_THRESHOLD)
      [ -z "$_et" ] && _et=80
      case "$_et" in ''|*[!0-9]*) _et=80 ;; esac
      [ "$v" -ge "$_et" ] && { echo "ERR=threshold_order"; return 1; }
      [ $((_et - v)) -lt 5 ] && { echo "ERR=threshold_gap"; return 1; }
      ;;
    CHECK_INTERVAL) { [ "$v" -lt 5 ] || [ "$v" -gt 600 ]; } && { echo "ERR=out_of_range"; return 1; } ;;
  esac

  ensure_conf
  write_conf "$k" "$v"

  # 回读校验：写不进去就放开权限再试一次
  if [ "$(read_key "$k")" != "$v" ]; then
    chmod 666 "$CONF_FILE" 2>/dev/null
    write_conf "$k" "$v"
  fi

  if [ "$(read_key "$k")" = "$v" ]; then
    echo "OK=$k=$v"
  else
    # 把失败原因一并返回，前端会显示出来
    echo "ERR=write_failed:$k uid=$(id -u 2>/dev/null)"
  fi
}

# 看护是否存活（认 /proc/<pid>/cmdline，防 pid 复用误判）
supervisor_alive() {
  [ -f "$MODULE_DIR/.supervise.lock/pid" ] || return 1
  _sp=""; read -r _sp 2>/dev/null < "$MODULE_DIR/.supervise.lock/pid"
  [ -n "$_sp" ] || return 1
  [ -r "/proc/$_sp/cmdline" ] || return 1
  case "$(tr '\0' ' ' 2>/dev/null < "/proc/$_sp/cmdline")" in
    *supervise.sh*) return 0 ;;
  esac
  return 1
}

# 递归杀树 / 清扫孤儿 logcat 定义在 common.sh（与看护、卸载共用）

# 停掉插拔监听器（按锁文件 pid，校验 cmdline 防 pid 复用）
kill_watch() {
  _wl="/data/adb/bypass_charger/.watch.lock"
  _wp=""; [ -f "$_wl/pid" ] && { _wp=""; read -r _wp 2>/dev/null < "$_wl/pid"; }
  case "$_wp" in
    ''|*[!0-9]*) ;;
    *)
      case "$(tr '\0' ' ' 2>/dev/null < "/proc/$_wp/cmdline")" in
        *watch.sh*) kill_tree "$_wp" ;;
      esac
      ;;
  esac
  rm -rf "$_wl" 2>/dev/null
  sweep_logcat
}

# ============================================================
# 模块关闭 / 启用：关闭 = 恢复充电 + 退出全部后台进程
#
# 以前关闭总开关只是把 ENABLED 写成 0，守护进程仍每 60 秒醒一次，
# 看护、监听与 logcat 也一直常驻，关闭模块后仍然耗电。
# 现在关闭总开关直接停掉「看护 → 守护 → 监听」整条链路，并恢复充电；
# 重新打开时再重新拉起，做到「不启用就不耗电」。
# ============================================================
stop_all() {
  # 先写停止标记：看护/监听/守护看到后都不会再被拉起
  : > "$MODULE_DIR/.stop" 2>/dev/null

  # 先停看护（它会拉起守护与监听），再停守护，避免杀守护的间隙又被拉起
  if supervisor_alive; then
    _sp=""; read -r _sp 2>/dev/null < "$MODULE_DIR/.supervise.lock/pid"
    [ -n "$_sp" ] && kill_tree "$_sp"
    rm -rf "$MODULE_DIR/.supervise.lock" 2>/dev/null
  fi

  # 停守护：TERM 让它走 cleanup；长睡时 3 秒内不醒就整树 -9
  PID=$(daemon_pid)
  if [ -n "$PID" ]; then
    kill "$PID" 2>/dev/null
    i=0
    while [ -d "/proc/$PID" ] && [ "$i" -lt 15 ]; do
      sleep 0.2; i=$((i + 1))
    done
    [ -d "/proc/$PID" ] && kill_tree "$PID" 2>/dev/null
    sleep 0.5
  fi

  # 停监听（含 logcat 子进程）
  kill_watch

  # 兜底恢复充电（守护被 -9 时 cleanup 不会执行）
  NODE=$(find_node)
  if [ -n "$NODE" ]; then
    write_node "$NODE" 0
    _sd=${NODE%/*}
    [ -e "$_sd/soc_limit" ] && write_node "$_sd/soc_limit" 100
  fi
}

start_all() {
  rm -f "$MODULE_DIR/.stop" 2>/dev/null
  if ! supervisor_alive; then
    ( sh "$MODULE_DIR/supervise.sh" >/dev/null 2>&1 & )
    sleep 2
  fi
  # 已在长睡的真实守护立刻醒来重新裁决
  _dp=$(daemon_pid)
  [ -n "$_dp" ] && kill -USR1 "$_dp" 2>/dev/null
  return 0
}

case "$1" in
  status)
    MYUID=$(id -u 2>/dev/null)

    ensure_conf
    . "$CONF_FILE" 2>/dev/null

    NODE=$(find_node)
    [ -z "$NODE" ] && SUP=0 || SUP=1

    # 有 soc_limit 且可写才走精确模式（任意阈值），否则退回夜间充电模式（最低 80%）
    MODE=compat
    if [ -n "$NODE" ] && [ -e "${NODE%/*}/soc_limit" ] && node_writable "${NODE%/*}/soc_limit"; then MODE=precise; fi

    # 与守护使用同一套配置兜底：手动改配置写坏/越界时，status 显示实际生效值，
    # 避免 WebUI 显示值与守护行为不一致（守护每轮也用这些默认值/边界值纠正）。
    [ -z "$ENABLED" ] && ENABLED=1
    [ -z "$ENABLE_THRESHOLD" ] && ENABLE_THRESHOLD=80
    [ -z "$DISABLE_THRESHOLD" ] && DISABLE_THRESHOLD=75
    [ -z "$CHECK_INTERVAL" ] && CHECK_INTERVAL=15
    [ -z "$SCHEDULE_ENABLED" ] && SCHEDULE_ENABLED=0
    [ -z "$SCHEDULE_START" ] && SCHEDULE_START="23:00"
    [ -z "$SCHEDULE_END" ] && SCHEDULE_END="07:00"
    case "$ENABLED" in ''|*[!0-9]*) ENABLED=1 ;; esac
    case "$ENABLE_THRESHOLD" in ''|*[!0-9]*) ENABLE_THRESHOLD=80 ;; esac
    [ "$ENABLE_THRESHOLD" -lt 1 ] && ENABLE_THRESHOLD=1
    [ "$ENABLE_THRESHOLD" -gt 100 ] && ENABLE_THRESHOLD=100
    case "$DISABLE_THRESHOLD" in ''|*[!0-9]*) DISABLE_THRESHOLD=75 ;; esac
    [ "$DISABLE_THRESHOLD" -lt 1 ] && DISABLE_THRESHOLD=1
    [ "$DISABLE_THRESHOLD" -gt 100 ] && DISABLE_THRESHOLD=100
    case "$CHECK_INTERVAL" in ''|*[!0-9]*) CHECK_INTERVAL=15 ;; esac
    [ "$CHECK_INTERVAL" -lt 5 ] && CHECK_INTERVAL=5
    [ "$CHECK_INTERVAL" -gt 600 ] && CHECK_INTERVAL=600
    case "$SCHEDULE_ENABLED" in ''|*[!0-9]*) SCHEDULE_ENABLED=0 ;; esac
    case "$SCHEDULE_START" in [01][0-9]:[0-5][0-9]|2[0-3]:[0-5][0-9]) ;; *) SCHEDULE_START="23:00" ;; esac
    case "$SCHEDULE_END" in [01][0-9]:[0-5][0-9]|2[0-3]:[0-5][0-9]) ;; *) SCHEDULE_END="07:00" ;; esac
    # 兼容模式厂商固定 80% 才停；恢复阈值必须低于停止阈值（与守护的纠错一致）
    if [ "$MODE" = "compat" ] && [ "$ENABLE_THRESHOLD" -lt 80 ]; then ENABLE_THRESHOLD=80; fi
    if [ "$DISABLE_THRESHOLD" -ge "$ENABLE_THRESHOLD" ]; then
      DISABLE_THRESHOLD=$((ENABLE_THRESHOLD - 5))
      [ "$DISABLE_THRESHOLD" -lt 1 ] && DISABLE_THRESHOLD=1
    fi

    # 版本号从 module.prop 动态读取，避免前端硬编码漏更新
    VER=$(sed -n 's/^version=//p' "$MODULE_DIR/module.prop" 2>/dev/null)
    [ -z "$VER" ] && VER="?"

    # 先清空再 read：sysfs 末行若无换行符，read 赋值成功却返回非 0，
    # 用 `read ... || x=""` 会把读到的值清空（曾导致状态显示为 0/unknown）。
    NODE_VAL=""; read -r NODE_VAL 2>/dev/null < "$NODE";      [ -z "$NODE_VAL" ] && NODE_VAL=-1
    CAP="";      read -r CAP 2>/dev/null < "$CAP_FILE";       [ -z "$CAP" ] && CAP=0
    PST="";      read -r PST 2>/dev/null < "$STAT_FILE";      [ -z "$PST" ] && PST=unknown
    CUR="";      read -r CUR 2>/dev/null < "$CUR_FILE";       [ -z "$CUR" ] && CUR=0
    TMP="";      read -r TMP 2>/dev/null < "$TEMP_FILE";      [ -z "$TMP" ] && TMP=0

    # 旁路生效判定（权威信号，前端直接用它显示「旁路中」，不再靠充电状态/电流启发式）：
    #   精确模式：插电 且 soc_limit < 100（充电上限被压低 = 已停止充电）
    #   兼容模式：插电 且 smart_night == 1
    BYPASS=0
    _pw=0
    _u=""; read -r _u 2>/dev/null < /sys/class/power_supply/usb/online
    [ "$_u" = "1" ] && _pw=1
    _w=""; read -r _w 2>/dev/null < /sys/class/power_supply/wireless/online
    [ "$_w" = "1" ] && _pw=1
    if [ "$_pw" = "1" ]; then
      if [ "$MODE" = "precise" ]; then
        _sl=""; read -r _sl 2>/dev/null < "${NODE%/*}/soc_limit"
        case "$_sl" in ''|*[!0-9]*) _sl=100 ;; esac
        [ "$_sl" -lt 100 ] && BYPASS=1
      elif [ "$NODE_VAL" = "1" ]; then
        # 兼容模式：标记为 1 还不够。厂商会无视这个标记自行恢复充电（平板早上充满到 100%），
        # 所以还要看是否真的在充电：充电中且电流 > 0.5A 就不算旁路，否则徽章会骗人。
        _ac=$(tr -cd '0-9' < "$CUR_FILE" 2>/dev/null)
        case "$_ac" in ''|*[!0-9]*) _ac=0 ;; esac
        if [ "$PST" = "Charging" ] && [ "$_ac" -gt 500000 ] 2>/dev/null; then
          BYPASS=0
        else
          BYPASS=1
        fi
      fi
    fi

    PID=$(daemon_pid)
    if [ -n "$PID" ]; then
      ALIVE=1
    else
      ALIVE=0
      PID=none
    fi

    [ -f "$MODULE_DIR/disable" ] && KDIS=1 || KDIS=0

    # 定时：判断当前是否在窗口内
    [ -z "$SCHEDULE_ENABLED" ] && SCHEDULE_ENABLED=0
    [ -z "$SCHEDULE_START" ] && SCHEDULE_START="23:00"
    [ -z "$SCHEDULE_END" ] && SCHEDULE_END="07:00"
    SCHED_ACTIVE=0
    if [ "$SCHEDULE_ENABLED" = "1" ]; then
      _now=$(date '+%H:%M')
      if [ "$SCHEDULE_START" \< "$SCHEDULE_END" ]; then
        { [ "$_now" \< "$SCHEDULE_START" ] || [ "$_now" \> "$SCHEDULE_END" ]; } || SCHED_ACTIVE=1
      else
        { [ "$_now" \< "$SCHEDULE_START" ] && [ "$_now" \> "$SCHEDULE_END" ]; } || SCHED_ACTIVE=1
      fi
    fi

    # 有效启用状态：主开关 AND（定时关 或 在窗口内）
    EFF_ENABLED=${ENABLED:-1}
    if [ "$SCHEDULE_ENABLED" = "1" ] && [ "$SCHED_ACTIVE" = "0" ]; then
      EFF_ENABLED=0
    fi

    # 必须输出单行！KernelSU 的同步 exec 只回传一行输出
    printf 'SUPPORTED=%s;NODE=%s;NODE_VAL=%s;CAP=%s;CHARGE_STATUS=%s;CURRENT=%s;TEMP=%s;ENABLED=%s;EFF_ENABLED=%s;ENABLE_THRESHOLD=%s;DISABLE_THRESHOLD=%s;CHECK_INTERVAL=%s;KSU_DISABLED=%s;DAEMON_PID=%s;DAEMON_ALIVE=%s;UID=%s;MODE=%s;BYPASS=%s;VERSION=%s;SCHEDULE_ENABLED=%s;SCHEDULE_START=%s;SCHEDULE_END=%s;SCHEDULE_ACTIVE=%s\n' \
      "$SUP" "${NODE:-none}" "$NODE_VAL" "$CAP" "$PST" "$CUR" "$TMP" \
      "${ENABLED:-1}" "$EFF_ENABLED" "${ENABLE_THRESHOLD:-80}" "${DISABLE_THRESHOLD:-75}" \
      "${CHECK_INTERVAL:-15}" "$KDIS" "$PID" "$ALIVE" "$MYUID" "$MODE" "$BYPASS" "$VER" \
      "$SCHEDULE_ENABLED" "$SCHEDULE_START" "$SCHEDULE_END" "$SCHED_ACTIVE"
    ;;

  set)
    _old=$(read_key "$2")
    _r=$(set_key "$2" "$3")
    # 记录真实执行情况，便于排查"设置不生效"
    /system/bin/log -t bypass_webui "set $2=$3 old=$_old result=$_r uid=$(id -u 2>/dev/null)" 2>/dev/null
    # 同时写文件：logcat 环形缓冲会被冲掉，文件不会，排查时更可靠
    _wl="$MODULE_DIR/webui.log"
    echo "$(date '+%m-%d %H:%M:%S') set $2=$3 old=$_old result=$_r uid=$(id -u 2>/dev/null)" >> "$_wl" 2>/dev/null
    _n=$(wc -l < "$_wl" 2>/dev/null)
    [ -n "$_n" ] && [ "$_n" -gt 300 ] && tail -150 "$_wl" > "$_wl.tmp" 2>/dev/null && mv "$_wl.tmp" "$_wl" 2>/dev/null
    # 总开关是特殊键：关闭要恢复充电并退出全部进程，打开要重新拉起
    case "$_r" in
      OK=*)
        if [ "$2" = "ENABLED" ]; then
          case "$3" in
            0)
              stop_all
              echo "$(date '+%m-%d %H:%M:%S') [I] WebUI：关闭旁路供电，已恢复充电并退出所有进程" >> "$LOG_FILE" 2>/dev/null
              ;;
            1)
              start_all
              echo "$(date '+%m-%d %H:%M:%S') [I] WebUI：开启旁路供电，已拉起看护/守护/监听" >> "$LOG_FILE" 2>/dev/null
              ;;
          esac
        fi
        ;;
    esac
    # 通知守护进程立刻重新裁决，不必等满一个巡检周期
    _dpid=$(daemon_pid)
    [ -n "$_dpid" ] && kill -USR1 "$_dpid" 2>/dev/null
    echo "$_r"
    ;;

  wake)
    # WebUI 打开时调用：唤醒处于长睡的守护进程，立刻裁决一次并刷新状态。
    # status 本身即时读 sysfs，但旁路开关的裁决由守护进程负责，需要唤醒它。
    _dpid=$(daemon_pid)
    if [ -n "$_dpid" ]; then
      kill -USR1 "$_dpid" 2>/dev/null
      echo "OK=woken"
    else
      echo "ERR=no_daemon"
    fi
    ;;

  start)
    # 手动拉起守护（配置里 ENABLED 保持原样）。模块已关闭时不允许单独启动。
    if [ "$(read_key ENABLED)" = "0" ]; then
      echo "ERR=disabled"
    elif supervisor_alive; then
      start_all
      echo "OK=already_running"
    else
      start_all
      echo "OK=started"
    fi
    ;;

  stop)
    stop_all
    echo "OK=stopped"
    ;;

  log)
    # 同样输出单行：换行用字面量 \n 转义，前端再还原
    if [ -f "$LOG_FILE" ]; then
      printf 'LOG='
      tail -n 40 "$LOG_FILE" | awk '{printf "%s\\n", $0}'
      printf '\n'
    else
      echo 'LOG=(暂无日志)'
    fi
    ;;

  *)
    echo "ERR=unknown_command"
    ;;
esac
