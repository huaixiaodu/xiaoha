# NOTICE

## 复用代码来源

`Vendor/NinebotDash/` 下的 16 个 Swift 源文件复用自：

- 项目：**NinebotDash** — https://github.com/zyfzsi/NinebotDash
- 许可：**GNU General Public License v3.0**（见仓库根目录 `LICENSE`）
- 原始版权头已保留在各文件顶部。

涉及文件（4 个 Battery 核心 + 12 个 BMS 相关）：

```
Vendor/NinebotDash/
├── XiaohaAdvertisementParser.swift
├── BatteryTelemetry.swift
├── BatteryTelemetryResolver.swift
├── VoltageBatteryEstimator.swift
└── BMS/
    ├── BMSDriver.swift
    ├── BMSModels.swift
    ├── SmartBMSBLEClient.swift
    ├── ANTBMSDriver.swift
    ├── DalyBMSDriver.swift
    ├── JBDBMSDriver.swift
    ├── JikongBMSDriver.swift
    ├── LanbaoBMSDriver.swift
    ├── LSDMeterBMSDriver.swift
    ├── LuxingBMSDriver.swift
    ├── TianPowerBMSDriver.swift
    └── YanyangBMSDriver.swift
```

## 许可传导

因以静态链接方式编译并分发上述 GPL-3.0 代码，**本项目整体以 GPL-3.0 发布**
（见根目录 `LICENSE`）。任何分发（包括签名后的 IPA）都需遵守 GPL-3.0：
提供对应完整源码、保留版权与许可声明。

## 适配层说明

`XiaohaMon/BLETypes.swift` 与 `XiaohaMon/CoreBluetoothBMS.swift` 为本项目新写代码，
按 GPL-3.0 一并发布。它们向 vendor 层提供 `BLEAdapterState` / `BLEDiscoveredDevice`
等类型与 `BMSBLETransport` 实现。

**对 vendor 文件的扩展**（fork 修改，同样以 GPL-3.0 发布）：
`Vendor/NinebotDash/BatteryTelemetry.swift` 的 `BatterySourceKind` 枚举新增
`hellobikeCloud` case（哈啰换电云端兜底数据源，见 `XiaohaMon/HellobikeCloudClient.swift`），
并在 `shortTag` / `summaryText` 中补充对应分支。其余 vendor 文件未做修改。
