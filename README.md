# XiaohaMon — 小哈电量监视器

一个独立的 iOS 应用：在仪表盘上显示你的小哈（九号/纳恩博生态锂电，`HBB...SOCxxx` 广播协议）
电池的**电量、电压、电流、功率、剩余容量、单体电压、温度、循环次数**等信息。

电量解析与 BMS 驱动复用自开源项目
[NinebotDash](https://github.com/zyfzsi/NinebotDash)（GPL-3.0），见 `Vendor/NinebotDash/`。

---

## 功能

| 数据 | 来源 | 说明 |
|---|---|---|
| 电量 SOC | 小哈 BLE 广播 / 智能BMS 直连 / 哈啰云端兜底 / 车机电压估算 | 仲裁优先级见下 |
| 电压 / 电流 / 功率 / 剩余容量 | 智能BMS 直连 / 哈啰云端兜底 | 广播不含这些字段 |
| 单体电压、压差、均衡 | 智能BMS 直连 / 哈啰云端兜底 | 最多显示前 24 串 |
| MOS / 芯片温度、循环次数、故障位 | 智能BMS 直连 | 云端含温度与单体 |
| 近似电压（估算） | 手机收到的小哈 RSSI + 经验曲线 | 精度低，仅兜底 |

电量仲裁（复用 NinebotDash 的 `BatteryTelemetryResolver`，优先级从高到低）：

```
智能BMS(库仑计) → 小哈广播(≤180s 新鲜) → 车机BLE电压估算/原厂SOC → 小哈保鲜期(≤1800s) → 哈啰云端兜底 → 无数据
```

**云端兜底**：BLE（广播 + BMS）都拿不到实时数据时，自动从哈啰换电云端
（`switchpowerapi.hellobike.com`）读取电池镜像：电量、电压、电流、单体电压、
温度、租赁规格容量。BLE 恢复后自动切回。需在「连接」页填入哈啰 App 抓包的
token / ticket / 电池编号；数据按电池 `reportTime` 判新鲜度（默认 25 分钟过期）。

绝不显示手机自身电量。

### 小哈广播原理（零连接）

小哈锂电通过 BLE 广播名公开电量，格式：`HBB` + 序号 + `SOC` + 百分数，例如
`HBB1000000001SOC046` → 46%。**纯被动接收，无需配对、无需连接、不写入**。
应用做 4 秒扫描窗口 + 绑定前缀匹配 + RSSI 防串台规则，后台利用 Service UUID
过滤扫描，锁屏后按最近读数保鲜 30 分钟。

### 电压/电流为什么需要 BMS 直连

广播包只有名字里那一段 SOC，没有电压/电流字段。要看电压电流，请在「连接」页
把你的智能 BMS（锂电保护板/计量仪）按品牌连上，支持 9 个品牌协议自动识别：
JK（Jikong）、JBD、ANT、Daly、TianPower、Yanyang（研扬）、Lanbao（蓝宝）、Luxing、LSD。
没接 BMS 时电压列走电压估算（车机 BLE 或 RSSI 经验曲线），标注「估算」。

---

## 工程

```
XiaohaMon/
├── XiaohaMon.xcodeproj/     # 手写确定性 pbxproj（Tools/gen_pbxproj.py 生成）
├── XiaohaMon/               # 应用源码（SwiftUI + CoreBluetooth）
│   ├── XiaohaMonApp.swift   # 入口 + scenePhase
│   ├── AppState.swift       # 全局状态、持久化、仲裁调用
│   ├── CoreBluetoothBMS.swift # 单 CBCentralManager 双角色：小哈扫描 + BMS 连接
│   ├── BLETypes.swift       # vendor 需要的类型适配层
│   ├── DashboardView.swift  # 仪表盘（SOC 圆环 + 电压/电流/功率/容量卡）
│   ├── ConnectView.swift    # 小哈绑定 + BMS 品牌连接
│   ├── LogView.swift        # BLE 日志
│   ├── Components.swift     # 圆环/卡片/单体条等组件
│   └── Info.plist           # 蓝牙权限文案、后台 bluetooth-central
├── Vendor/NinebotDash/      # GPL-3.0 复用（16 个文件，含 9 品牌 BMS 驱动）
├── Tools/gen_pbxproj.py     # 重新生成 project.pbxproj（新增源文件后跑一次）
├── .github/workflows/build-ipa.yml  # 云端构建未签名 IPA
├── LICENSE                  # GPL-3.0（整项目，因链接 GPL 代码）
└── NOTICE.md                # 署名与来源声明
```

- 最低系统：iOS 16.0，Swift 5，SwiftUI + CoreBluetooth，无第三方依赖。
- Bundle ID：`com.xiaohamon.battery`（改成你自己的再签名）。
- 后台模式：`bluetooth-central`（锁屏续扫小哈广播）。

---

## 拿到 IPA 的三条路径

### A. 本地 Xcode（推荐，直接签真机运行）

1. 用 Xcode 15+ 打开 `XiaohaMon.xcodeproj`；
2. Signing & Capabilities 里选你的 Apple ID 团队，Bundle ID 改成唯一的；
3. 插 iPhone，选中 target，Cmd+R。

### B. GitHub Actions（云端产出未签名 IPA）

1. 把整个目录推到你的 GitHub 仓库；
2. Actions 会自动跑 `build-ipa.yml`，在 artifact 里下载 `XiaohaMon-unsigned.ipa`；
3. 也可在 Actions 页手动 Run workflow。

### C. 未签名 IPA 的签名安装

拿到 `XiaohaMon-unsigned.ipa` 后用以下任一工具自签侧载：

- **Sideloadly**（Windows/macOS，Apple ID 免开发者账号，7 天有效期）；
- **AltStore / SideStore**（同上，可自动续签）；
- **爱思助手**（Windows，投屏安装）；
- 有开发者账号时用 `codesign` + `ldid` 或 Xcode 重签任意证书。

命令行重签示例（有 p12 证书时）：

```bash
# 解包 → 重签 → 回包
unzip XiaohaMon-unsigned.ipa -d stage
rm -rf stage/Payload/XiaohaMon.app/_CodeSignature
codesign -f -s "Apple Development: YOU (TEAMID)" \
  --entitlements entitlements.plist \
  stage/Payload/XiaohaMon.app
cd stage && zip -qry ../XiaohaMon-signed.ipa Payload
```

> 免费个人签名 7 天过期，到期重签即可；TrollStore 用户可直接装未签名 IPA。

---

## 常用操作

- **绑定小哈**：连接页 → 小哈开关打开 → 「选择电池」→ 骑行中/电池工作状态下选信号最强的 → 以后自动跟绑（换电按 RSSI 规则防串台）。
- **接 BMS**：连接页 → 选品牌 → 「扫描设备」→ 点列表项连接。已配对的设备启动自动重连；连不上时点「下一读取通道」换特征通道。
- **演示数据**：`AppState` 预留 demo 模式参数（默认关闭），不影响真实数据。

## 限制说明（如实）

- 小哈广播只有电量：电压/电流/容量等必须接 BMS 才有真实值，否则显示「—」或估算标注。
- iOS 后台 BLE 扫描受系统节流：锁屏后按最近读数保鲜 30 分钟（与 NinebotDash 策略一致）。
- 未签名 IPA 不能直接双击安装到非越狱 iPhone，必须先签名（见路径 C）。
- 各 BMS 品牌固件差异可能导致个别字段缺失，日志页可看到原始解析记录。

## 许可

本项目整体以 GPL-3.0 发布（因复用 NinebotDash 的 GPL 代码）。署名见 `NOTICE.md`。
