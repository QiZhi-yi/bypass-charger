# 自动旁路供电 (Bypass Charger) v11

> 基于**统一事件驱动零轮询架构**的 Android 旁路供电模块（Magisk / KernelSU / SukiSU / APatch）。
> 适配小米 / 红米（MIUI 14 ~ HyperOS 4）与 OPPO / 一加 / 真我（ColorOS / RealmeUI `oplus_chg_v2`），在达到设定电量、打开指定/投屏应用或触发高温保护时停止给电池充电、改由适配器直接供电。
> **彻底移除巡检间隔**：插拔与电量变化毫秒级响应，未插电**零定时唤醒**，关闭开关零后台进程。

**作者：爱哭的小女孩龍（酷安）** · **原作者：酷安 @柳下惠77（v9.9）**

---

## 核心特性

| 特性 | 说明 |
|---|---|
| **事件驱动零轮询** | 监听系统 `battery_level` + `battery_status` 事件直驱 FIFO，彻底取消 `CHECK_INTERVAL`，无过冲、不空转 |
| **未插电零唤醒** | 拔电即恢复充电并撤除全部定时器；看护进程阻塞在内核 `wait()`，摆脱旧版 5 秒轮询，待机零耗电 |
| **五级跨厂商精确适配 + 双模热切** | 支持高通 `soc_limit`、玄戒 O1 Surge MCA `smart_chg` bit4、天玑 MTK `smart_chg` bit1、OPPO/一加/真我 `oplus_chg_v2`（`mmi_charging_enable` / `chg_up_limit`）**1–100%** 精确控制，以及兼容模式（80–100%）；双模机型支持 WebUI 随时热切换 |
| **控制中心 5 枚快捷开关** | 可选安装约 25 KB 零权限无图标伴生壳 APK，在系统控制中心提供总开关 / 立即旁路（唯一支持联动开关总闸）/ 临时充满 / 定时旁路 / 高温旁路，原生 `inotifyd` 零轮询哨兵 0 CPU、毫秒响应 |
| **指定应用与后台/投屏保活旁路** | WebUI 勾选游戏/车机应用（原生 `applabels.dex` 显示中文名与图标），插电打开即旁路；可选开启「后台运行 / 投屏保活」（支持 CarWith、后台导航/播歌，息屏不退且过滤缓存进程），未插电仍 100% 零唤醒 |
| **小米内核防死锁双层护盾** | 内建 2.00 秒单调时钟写入冷却硬闸门 + 非阻塞连点合并防抖，彻底规避小米 `mca_smart_charge.ko` 高频写入触发内核 `D` 态 AB-BA 死锁 |
| **智能遥测与电流极性校正** | 自动识别实时协商充电协议（SuperVOOC / UFCS / PD PPS / USB PD / QC 等）、2S 双电芯电压校正与 `CUR_SIGN` 正反电流方向自动标定 |
| **快捷临时模式与自定义安全线** | 一键「立即旁路」（默认 ≤30% 低电安全线，支持 10–75% 自定义）或「临时充满」（充至 100% 一次），拔电自动还原 |
| **高温暂停保护** | 可选电池高温自动暂停充电（默认 42°C 停 / 38°C 恢复，带滞回防抖） |
| **精确定时窗口** | 半开区间 `[开始, 结束)`（支持跨午夜），插电时精确对准窗口边界唤醒，未插电不唤醒 |
| **极速关闭零进程** | 关闭总开关后通过 FIFO 发送 `EVT:STOP` 毫秒级优雅退出并恢复充电，开机与升级亦不拉起 |
| **安全无注入配置** | 配置采用 `0644` 键值文件 + 纯 `read` 解析（零 `source`）+ 原子批量写入，完全免疫命令注入与半写竞态 |
| **无重启热升级** | 支持从旧版 v10.x 直接覆盖升级，自动迁移配置、清理旧进程并热启动（兼容临时 root 设备） |

---

## 架构概览

```text
service.sh（开机就绪检查）
  └── supervise.sh（零轮询 wait() 看护，0 唤醒，崩溃瞬时退避重启）
        └── bypassd.sh（单进程 FIFO 事件多路复用守护）
              ├── logcat -b events（battery_level + battery_status 直写 FIFO）
              ├── 按需单次定时器（仅插电时挂载：定时边界 / 兼容 20s 复核 / 市电守卫）
              └── webui.sh 控制通道（O_RDWR 非阻塞写入 EVT:RELOAD / EVT:STOP）
```

### 与旧版 v10.x 的对比

| 维度 | 旧版 v10.3.8 | 重构版 v11.3.0 |
|---|---|---|
| 巡检间隔 | 必须配置 5–600s 轮询 | **完全移除**，由电量/插拔事件直接驱动 |
| 看护进程唤醒 | 每 5 秒醒一次（17,280 次/天） | **0 次/天**（阻塞在 `wait()`） |
| 未插电待机唤醒 | 守护每 60 秒醒 + 看护每 5 秒醒 | **0 次定时唤醒**（撤除全部定时器） |
| 1–100% 精确模式覆盖 | 仅高通 `soc_limit` | **高通 `soc_limit` + 玄戒 Surge MCA `smart_chg` bit4 + 天玑 MTK `smart_chg` bit1** |
| WebUI 响应速度 | 多次 `ksu.exec` + 上百次外部进程 fork | **热路径近零 fork + 单次往返保存（提速 100×+）** |
| 防系统墓碑冻结 | 无（管理器热装易被连带冻结） | **`setsid` + 根 cgroup 逃逸 + `oom_score_adj=-900`** |
| 常驻后台脚本 | `supervise` + `auto_bypass` + `watch` + `logcat` + `while` + `sleep` | `supervise` + `bypassd` + `logcat` |
| 配置加载方式 | `chmod 666` + `source` + 正则补丁 | `chmod 644` + 纯 `read` 解析（结构上零注入） |
| 锁与运行文件位置 | 混在 `/data/adb/modules/...`（升级易冲掉） | 独立于 `/data/adb/bypass_charger/run/` |
| 快捷控制与控温 | 无 | 一键立即旁路 / 临时充满 / 高温暂停保护 / **指定应用自动旁路** |

---

## 机型四级自动适配链

| 优先级 | 控制通道 | 控制协议 | 代表实测机型 |
| :---: | :--- | :--- | :--- |
| **1 级（精确 1–100%）** | `soc_limit` | 写 `T-1` 停充，`100` 恢复 | 小米 17（SM8850）等高通旗舰 |
| **2 级（精确 1–100%）** | `smart_chg` bit4 (`0x10`) | Surge MCA 架构：写 `(T<<16)\|17` 停充，`16` 恢复 | 小米平板 7 Ultra（玄戒 O1）等 MCA 机型 |
| **3 级（精确 1–100%）** | `smart_chg` bit1 (`0x02`) | 非 MCA 平台：写 `(T<<16)\|3` 停充，`2` 恢复 | Redmi K80 至尊版（天玑 MT6991）等 MTK / 通用 `battery/smart_chg` 机型 |
| **4 级（兼容 80–100%）** | `smart_night` / `night_charging` | 写 `1` 停充，`0` 恢复 | 更老无 `smart_chg` 机型 |

---

## 配置文件

位于 `/data/adb/bypass_charger/config.conf`（位于模块目录外，升级不丢失；从旧版 `config.sh` 自动迁移）：

```conf
ENABLED=1
MODE_PREF=auto
ENABLE_THRESHOLD=80
DISABLE_THRESHOLD=75
LOW_BATT_SAFETY=30
SCHEDULE_ENABLED=0
SCHEDULE_START=23:00
SCHEDULE_END=07:00
TEMP_PROTECT=0
TEMP_HIGH=42
TEMP_LOW=38
APP_BYPASS=0
APP_BYPASS_BG=0
APP_EXIT_DELAY=8
```

指定应用白名单独立存放于 `/data/adb/bypass_charger/bypass_apps.list`（每行一个包名，纯 `read` 安全解析，升级保留）。

---

## 目录结构

```text
.
├── module.prop                        模块元数据（含在线更新 updateJson）
├── customize.sh                       只读机型硬检测、原值记录、配置迁移与热升级
├── service.sh                         开机自启入口
├── supervise.sh                       零轮询 wait() 进程看护
├── bypassd.sh                         统一事件驱动零轮询守护进程
├── webui.sh                           KsuWebUI 单行协议后端
├── uninstall.sh                       停止服务、还原节点原始值与权限、清理数据
├── lib/
│   └── common.sh                      公共核心库（节点/配置/遥测/定时/进程单一事实来源）
├── webroot/
│   └── index.html                     离线零依赖响应式 WebUI
├── META-INF/com/google/android/       Magisk 兼容安装脚本
├── tools/                             真机只读诊断、节点探测与安全复位工具
├── tests/
│   └── run_tests.sh                   自动化单元测试与事件流集成测试
├── build_zip.py                       模块打包脚本（含 LF 换行强制校验）
└── update.json                        在线更新清单
```

---

## 构建与测试

```bash
# 运行完整自动化测试套件（语法、安全防线、状态机、FIFO 事件流、WebUI 协议、打包校验）
bash tests/run_tests.sh

# 打包可刷入 zip（输出至 dist/bypass-charger-v11.0.5.zip）
python3 build_zip.py
```

---

## 硬件安全原则

本模块严格遵循多机型真机验证总结的安全红线：
1. **仅写白名单内的安全节点**（`smart_night`、`night_charging`、`soc_limit`、`smart_chg`），绝不触碰 `charge_control_limit`（部分 MTK 机型充电中写会直接内核 panic）与 `input_suspend`（会切断 VBUS 变耗电池）。
2. **全部节点写入经非阻塞 `flock -n` 串行化**，杜绝并发写触发厂商充电驱动内核死锁。
3. **安装检测全程只读**，不写任何充电节点。
4. **卸载与关闭强制还原**，保证不会残留限充上限导致充不满电。
