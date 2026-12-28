# 蓝石控制器独立驱动

基于蓝石控制器的 BLE 采集与对应录屏实现只读实时遥测。Kotlin 和 Swift 分别实现独立驱动并注册为 bst；SPD 驱动不参与该协议实现。

## 现有驱动的设计范式

已阅读远驱、凌博、速牛、SPD、AUSI、APT 的协议实现，以及共享接口、模型、BLEClient、平台传输、设置页和遥测仲裁。项目沿用既有目录布局：Swift 协议代码位于 Sources/NinebotDashCore/Controllers，Kotlin 对应实现位于 AndroidApp/core/src/main/kotlin/com/zyfzsi/ninebotdash/core/controller；测试分别沿用 Tests/NinebotDashCoreTests 和 AndroidApp/core/src/test。

| 层 | 现有职责 | BST 的接入方式 |
|---|---|---|
| ExternalControllerKind / Registry | 保存品牌标识，创建驱动，扫描识别，提供 BLE profile | 新增 bst、蓝石名称和精确私有服务匹配；设置选项和持久化沿用公共枚举 |
| ControllerBLEProfile | 声明服务、通知、命令特征和链路差异 | 指定完整 UUID，禁止通知和命令特征回退；请求更大的 MTU 并支持通知分片 |
| 平台 BLE transport | 扫描、GATT 发现、CCCD、写入模式、连接回调 | 使用现有 AndroidBleTransport / CoreBluetoothTransport |
| ExternalControllerDriver | 缓冲拆包、校验、只读命令规划、归一化数据、局部缓存重置 | BSTChecksum + BSTFrameAccumulator + BSTControllerDriver；无平台 BLE 对象和独立线程 |
| ExternalControllerBLEClient | 单线程会话、初始化间隔、轮询调度、重连退避、过期保护、行程和峰值 | 由首帧初始化和 tick planner 驱动；会话切换调用 reset |
| ExternalControllerTelemetry / TelemetrySourceArbiter | 公共数据模型、车速接管、手机测速回退、电压和功率来源 | 六个确认字段进入公共模型，功率由同一帧 V×A 计算 |
| 设置与投屏 | 选择品牌/设备、连接、校准、复用所有主题 | 新增蓝石条目和实时摘要，使用公共开关和既有投屏分发 |

各品牌的协议差异保留在各自文件：远驱处理 AA55/5AA5 帧及其校验和参数，凌博处理其串口帧与可选连接密码，速牛处理 28…29 帧和分级读取节奏，SPD 使用 F1F0 与 0A55/CRC16，AUSI 和 APT 分别维护自己的二进制/ASCII 变体。BST 不继承、包装或调用上述品牌的编解码器，也不向它们添加蓝石判断。

公共 BLE profile 新增 allowAnyWriteCharacteristicFallback，默认 true。仅 BST 设为 false：抓包中同一服务还存在蓝牙设置特征，命令特征缺失时必须放弃当前通道，不能选其他可写特征。Android/iOS 传输只增加这项能力判断；其他品牌继续使用原有默认值。

## 已确认的读取内容

| 逻辑 payload 偏移 | 类型 | 字段 | 公共模型 |
|---:|---|---|---|
| 0 | uint32 LE | 后续 44 字节的标准 CRC32 | 校验，不作遥测 |
| 4 | float32 LE | 转速 RPM | motorRpm；rawRpm 仅供兼容而取整 |
| 8 | float32 LE | 母线电压 V | packVoltageVolts |
| 12 | float32 LE | 母线电流 A | lineCurrentAmps |
| 16 | float32 LE | 相线电流 A | phaseACurrentAmps，按公共模型使用幅值 |
| 24 | float32 LE | MOS 温度 °C | controllerTempC，按公共模型取整 |
| 44 | float32 LE | 控制器上报速度 km/h | speedKmh |

车速直接使用偏移 44 的浮点值，随后仅乘应用的车速微调比例，默认 100%。不使用取整 RPM 再计算速度，不重复应用轮周长、极对数和传动比。蓝石设置页隐藏这些不参与计算的输入，保留即时生效的比例滑条。重复编辑比例始终基于原始速度，不累乘已校准结果。

瞬时功率由同一帧母线电压 × 母线电流计算。驱动更新输出/回收功率峰值，共享 client 负责速度行程统计。离线合成负电流测试只证明代码保留符号；本次实测未覆盖回收，不能据此确认实机回收极性。

电机温度、故障码、档位、刹车、电池百分比、第二相电流与参数自动读取均未确认，保持为空；不将未知字解释为这些状态。转速/速度的非规格化 float 残留归零，不当作极对数或档位。MOS 样本均为 16°C，动态温升尚未覆盖。

## 连接和调度

| 用途 | UUID |
|---|---|
| 主服务 | 00002760-08C2-11E1-9073-0E8AC72E1001 |
| 命令，无响应写 | 00002760-08C2-11E1-9073-0E8AC72E0001 |
| 通知 | 00002760-08C2-11E1-9073-0E8AC72E0002 |

按 UUID 发现，不使用抓包句柄。名称识别接受 BST-01B1 一类 BST-/BST_ 名称和“蓝石”前缀；没有可信名称但广播精确服务 UUID 的设备也能识别。Ninebot 主蓝牙识别规则仍在前面拦截。没有配置目标时不会自行连接任意设备。

1. Android 按 `skipMtuRequest=false` 先请求 MTU 247，再发现精确特征并订阅通知；MTU 回调完成后才继续服务发现。请求被拒绝、协商失败或 3.5 秒无回调时继续发现服务，避免初始化永久等待。公共 client 在订阅成功后才通知连接就绪。
2. 发送捕获的会话握手，等待 200ms 后发送首次实时读取。
3. 使用公共 50ms tick、按上一次实际写入时间每约 200ms 读取一次；初始化批次尚未发送完时公共 client 抑制常规轮询。
4. 首次连接 2 秒仍无可用遥测，仅重试一次握手和读取。只收到握手确认不会抑制重试，也不会刷新数据存活时间。
5. 其后使用公共无数据 watchdog 和退避重连；标准首次超时为 5+2 秒，收到过遥测后的超时为 5 秒。新会话重置协议缓冲和缓存，断链清空即时数据。

MTU 协商对已采集的蓝石固件影响数据完整性。实时回复长 56 字节，未协商时抓包多次出现只发送前 20 字节、丢失后续字节的通知。成功协商的会话可回放出 878 条通过 SUM8/CRC32 校验的实时帧，未协商的失败会话没有完整且通过双重校验的实时帧。解析器可以重组完整到达的分片，但无法还原外设没有发送的字节。16 字节命令能发送不代表回复能完整接收，MTU 失败后的兼容性回退也不保证该蓝石固件能输出有效遥测。

仅允许下列两条应用命令，不实现参数修改、自学习或刷写：

~~~text
握手：55 70 06 00 00 00 08 15 19 00 00 00 00 00 00 01
读取：55 70 06 00 00 00 08 40 01 00 00 00 00 00 00 14
~~~

蓝石小程序可能占用控制器连接。使用流程：退出小程序的连接 → 设置中的外接控制器 → 选择“蓝石控制器” → 扫描并选择设备 → 连接。可沿用“开始投屏时自动连接控制器”和“使用控制器实时车速”。控制器连接与极核仪表的投屏连接是两条独立链路。

## 帧校验与边界

~~~text
55 family kind 00 00 00 L [payload，至少占 8 字节] SUM8
总长度 = 8 + max(8, L)
SUM8 = 前面所有字节之和 & 0xFF，包括非零 padding
实时回复 = E0 02，L=48
CRC32 = CRC32(payload[4:48])，与 payload[0:4] 的 LE uint32 比较
握手回复 = 70 02，payload=A5 19 00
~~~

缓冲跨通知分片和同通知多帧，最大 2048 字节，垃圾和外层校验错误逐字节重新同步。只认回复头 70/02、E0/02 和 E0/03；仅确认的握手和双重校验通过的实时帧计入有效遥测统计，其他类型不会更新车速。内层 CRC 失败整帧丢弃。

六个数值必须有限；当前防御性合法域为 RPM 0…25000、速度 0…350km/h、电压 10…320V、母线电流绝对值不超过 1500A、相线电流绝对值不超过 3200A、MOS -50…220°C。这些是损坏数据过滤边界，不代表硬件规格、限速设置或已实测范围。非法样本整体拒绝且不刷新旧读数时间。

## 证据、测试与复现

驱动依据 BLE 会话采样与录屏交叉核对。回放夹具包含 878 条实时帧，其中 53 条跨 ATT 通知；全部外层 SUM8 与内层 CRC32 通过。六项数据与录屏核对，样本包括转速、车速、电压、电流和 MOS 温度。

测试夹具 AndroidApp/core/src/test/resources/bst/realtime-capture.tsv 包含实时通知字节、包号、相对时间和六项期望值。期望值来自独立离线解码与录屏核对，测试按原始通知边界送入驱动。

Android 核心模块测试命令（在 AndroidApp 目录执行）：

~~~powershell
.\gradlew.bat :core:test --tests com.zyfzsi.ninebotdash.core.BSTControllerDriverTest --tests com.zyfzsi.ninebotdash.core.AccessoryScanTest
.\gradlew.bat :app:compileReleaseKotlin
~~~

BST 测试覆盖 878 条实测回放、任意分片和合帧、非零填充、坏 SUM8/CRC32、溢出、非法 float/数值域、未知状态保留为空、校准不累乘、断链清空、旧会话回调隔离、自动重连、只有握手时触发 watchdog、扫描注册和公共仲裁回退。Swift 同步提供黄金样本、分片、校验、注册和校准等 XCTest：

~~~sh
swift test --filter BSTControllerTests --enable-code-coverage
~~~

实机握手与断电重连、温升、其他型号、加密/密码模式及回收极性仍需分别进行实车验证。
