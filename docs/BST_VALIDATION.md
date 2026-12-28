# 蓝石驱动验证记录

双端回归验证（2026-12-12）覆盖蓝石实时数据解析、BLE 扫描注册、连接生命周期和设置入口。原始设备捕获回放测试验证 878 条实时帧，其中 53 条跨 ATT 通知边界；解析器重组分片后通过帧校验并解码已确认字段。

| 检查 | 结果 |
|---|---|
| `BSTControllerDriverTest`（Android） | 17 项通过 |
| `AccessoryScanTest`（Android） | 12 项通过 |
| `BSTControllerTests`（Swift / XCTest） | 6 项通过 |
| `NinebotDashPreview --self-test` | 通过（含 BST 黄金样本自检） |
| iOS Xcode 真机目标编译（`generic/platform=iOS`） | 通过 |
| Android Release/Debug Kotlin 编译 | 通过 |

测试覆盖握手、只读轮询、分片与合帧、校验失败、无效数值过滤、状态重置、重连及设备匹配。负电流检查使用合成样本，不能据此确认实车能量回收方向。iOS 实机、其他 BST 型号或密码模式仍需在实车环境分别验证。

## Android MTU 修复回归（2026-12-18）

基于上游 v1.7.2（`890416a`）补齐控制器 MTU 协商。Android 控制器 profile 的 `skipMtuRequest=false` 原先只改变连接优先级，没有调用 `requestMtu`，与蓝石实测可用测试包的初始化流程不同。

旧抓包中已协商 MTU 的会话可还原 890 条通过双重校验的实时帧，其中 878 条构成既有回放夹具。其余 15 个蓝石会话未记录 MTU 协商，没有通过双重校验的实时帧。新增夹具保留其中一个失败会话连续 12 条截断通知的值和原始捕获摘要，避免把外设截断当成可重组分片。

| 检查 | 结果 |
|---|---|
| `ControllerMtuNegotiationTest` | 10 项通过，验证请求顺序、247/517 回调、跳过协商、拒绝/异常/失败/超时回退、重复回调和断开后的旧事件 |
| `AndroidBleTransportFallbackTest` | 2 项通过 |
| `BSTControllerDriverTest` | 18 项通过，含 878 条有效帧回放和新增截断通知回归 |
| `AccessoryScanTest` | 13 项通过 |
| Android Release Kotlin 编译 | 通过 |
| `ControllerMtuNegotiation` 覆盖率 | 行 37/37（100%），分支 24/28（85.71%），JaCoCo 0.8.12 |
| Android Release APK | 构建、签名校验、ZIP 对齐检查通过 |

在 `AndroidApp` 目录运行以下命令。`syncThemes` 与 `syncWhatsNew` 均参与本次构建，Windows 构建环境将其解释器指向已安装的 Python 3。

~~~powershell
.\gradlew.bat :core:test --tests com.zyfzsi.ninebotdash.core.BSTControllerDriverTest --tests com.zyfzsi.ninebotdash.core.AccessoryScanTest
.\gradlew.bat :app:testReleaseUnitTest --tests com.zyfzsi.ninebotdash.ControllerMtuNegotiationTest --tests com.zyfzsi.ninebotdash.AndroidBleTransportFallbackTest
~~~

用户已安装基于 v1.7.2 的独立包名修复 APK，并反馈蓝石控制器蓝牙连接正常、实时数据可以正常读取。本次实机反馈覆盖该用户的设备组合，其他型号和手机仍需分别验证。iOS/Xcode 未在本次修复中重新验证。
