# tools —— 真机排查与适配工具

这些脚本仅用于 root 设备手动排查，不打包进模块 zip，也不参与运行。

- **`diag.sh`**：只读诊断报告（系统信息、模块配置与进程、事件流状态、电池遥测、控制节点权限与当前值）。
- **`probe_charge_nodes.sh`**：新机型精确充电节点全面探测脚本（支持 **MT 管理器直接勾选 Root 执行**，全程 100% 只读零风险，自动探测 `soc_limit` / `smart_chg` / `xm_power` / `power_supply` / 平台目录 / `.ko` 驱动符号指纹，并自动保存报告至 `/sdcard/Download/bypass_probe_<机型>_<时间>.txt`）。
- **`test_mtk_precise.sh`**：天玑 MTK 机型 0–100% 精确节点安全实测脚本（只读提取 `.ko` 符号 + 插电 5 秒安全验证 `smart_chg` / `sc_tuisoc`，带 `trap` 自动还原）。
- **`reset.sh`**：将安全的充电控制节点（`smart_night` / `night_charging` / `soc_limit` / `smart_chg`）复位为正常充电默认值；刻意不触碰 `charge_control_limit` 与 `input_suspend`。

用法示例：
```bash
adb push tools/diag.sh /data/local/tmp/
adb shell "su -c 'sh /data/local/tmp/diag.sh'"
```
