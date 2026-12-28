## NinebotDash v1.7.2 (Build 35) 更新说明

### 特别感谢 · 主题市场上新与社区贡献

打开双端 App 内 **「主题库 → 主题市场」** 即可免发版一键热加载安装以下全部新增社区主题（内置国内镜像加速与启动自动更新提醒）：

- **[@yuyaojinyu](https://github.com/yuyaojinyu)（[`NinebotDash-Themes#5`](https://github.com/zyfzsi/NinebotDash-Themes/pull/5)、[`#10`](https://github.com/zyfzsi/NinebotDash-Themes/pull/10)）—— 两款热加载主题**：
  - **「小蕾姆」（`hot.yuyaojinyu.remq`）**：蓝白配色 Q 版蕾姆动态主题，随档位切换表情，任何档位下停稳 1 秒自动钻进被窝打盹、起步立刻苏醒。
  - **「雪夜圣诞」（`hot.yuyaojinyu.snowy_christmas`）**：零贴图纯代码绘制的 3D 实体锥形圣诞树（11 层×20 面）与雪夜星空、落雪场景，开氮气抬头可看圣诞老人雪橇。
- **[@dowevip](https://github.com/dowevip)（[`NinebotDash-Themes#7`](https://github.com/zyfzsi/NinebotDash-Themes/pull/7)）—— 热加载主题「SIX STARS ALIVE」（`hot.dowevip.sixstars_alive`）**：
  - 六星通缉独立 FluxVM 动态版，包含湿地晨景、艺术街区、夜城窗格、独立大地图导航与地下隧道 NOS 六星警戒。
- **[@pearlboi111](https://github.com/pearlboi111)（pearlboi · [`NinebotDash-Themes#8`](https://github.com/zyfzsi/NinebotDash-Themes/pull/8)、[`#9`](https://github.com/zyfzsi/NinebotDash-Themes/pull/9)）—— 两款竞速风格热加载主题**：
  - **「DUST STAGE · JACK WALL /」（`hot.pearlboi111.dust_stage`）**：车速右侧闪电透明叠路线、机械里程窗与黄色跑车速度游标，越过 40 km/h 触发 4 秒全屏 STRAIGHT UP 动效。
  - **「NITROUS · No.19」（`hot.pearlboi111.nitrous_19`）**：白昼耐力赛主题，白色大灯配减速冰蓝/稳速渐红双光轨，支持呼吸慢眨眼、透明导航与耐力赛计时栏。
- **[@SilenceXSJ](https://github.com/SilenceXSJ)（[`NinebotDash-Themes#11`](https://github.com/zyfzsi/NinebotDash-Themes/pull/11)、[`#14`](https://github.com/zyfzsi/NinebotDash-Themes/pull/14)）—— 两款热加载主题**：
  - **「七龙珠·超赛」（`hot.silencexsj.dragon_ball_ssj`）**：悟空立于夜幕玄武岩擂台，随车速从黑发常态突破至超赛与超二，支持高德导航、胎压与专属氮气特效。
  - **「MiSport Ultra」（`hot.silencexsj.misport_ultra`）**：基于 MiSport 改制的 SU7 Ultra 风格主题，金色点阵随车速、功率与氮气外扩，支持导航分屏、自定义壁纸与 4.3 寸指示灯留位。
- **[@Waynedotapk](https://github.com/Waynedotapk)（RideSafe Wayne · [`NinebotDash-Themes#12`](https://github.com/zyfzsi/NinebotDash-Themes/pull/12)）—— 热加载主题「复古双炮筒」（`hot.waynedotapk.retro_twin_dial`）**：
  - Café Racer 复古机车双圆机械表盘：哑光炭黑盘面配多层拉丝镀铬金属圈与橘红指针，左速右功（`-1.5~7 kW` 含绿区回收/红区），中控复古油表式电量条，原生适配极核 6.2 寸全宽屏、九号屏避让与高德导航热插拔。
- **[@alery315](https://github.com/alery315)（Trailblazer · [`NinebotDash-Themes#13`](https://github.com/zyfzsi/NinebotDash-Themes/pull/13)）—— 热加载主题「NIGHTLINE G」（`hot.alery315.nightline_g_vivid`）**：
  - 面向九号 5 寸屏的夜行列车六档角色联动动态主题（`A/E/D/S/X1/X2` 对应 6 位角色），动态响应车速与纵向 G，动能回收触发薄荷绿特效。
- **社区功能 PR 贡献**：
  - 感谢 **[@Nice-Ljn](https://github.com/Nice-Ljn)**（#140）贡献 **蓝石（BlueStone / BST）控制器双端独立 BLE 只读驱动**。
  - 感谢 **[@wsxlma](https://github.com/wsxlma)**（#152）贡献 **投屏渲染性能优化与关键帧错峰调度**。
  - 感谢 **[@dowevip](https://github.com/dowevip)**（#147）贡献 **25 km/h 档全链路速度读数与预览上限统一**。

### 新增功能与体验升级

- **外部路线一键导入高德骑行导航（iOS / Android 双端，#150）**：
  - 支持直接粘贴 **高德分享链接**（`surl.amap.com` / `amap.com` / `amapuri://`）或导入本地 **GPX / KML 轨迹文件**（支持系统分享菜单直接用 NinebotDash 打开），最多保留 16 个途经点并自动按当前出行模式（电动车/自行车分段拼接、摩托车原生途经点）生成车机骑行导航路线。
- **外置控制器新增支持「蓝石（BlueStone / BST）」只读蓝牙接入（iOS / Android 双端，#140）**：
  - 支持蓝石控制器自动发现与全程只读连接，实时解析控制器上报的车速、转速、母线电压、电流、功率、MOS/电机温度、档位、刹车与故障状态。
- **投屏渲染提速与关键帧错峰调度（#152）**：
  - 缓存常用画笔颜色与渐变对象并预缩放静态贴图/壁纸（完整保留动态导航底图刷新、Live2D 呼吸贴图精度与旋转抗锯齿），同时在繁忙渲染帧上有限度错峰发送定时关键帧（丢包恢复关键帧始终立即发送），大幅降低投屏卡顿与延迟，并附带 30 秒滚动渲染耗时与帧大小分布诊断日志。
- **氮气加速新增「仅两侧爆闪」模式（#138）**：
  - 氮气接管延迟新增 **「无限（仅爆闪）」** 选项，开启后全程仅保留两侧爆闪光效而不切入全屏氮气画面。
- **25 km/h 低速档全界面读数统一封顶（#147）**：
  - 选中 `25 km/h` 速度表满刻度时，实时车速、本次极速、均速、速度历史以及主界面/主题画廊/壁纸/HTTP 预览读数统一按 25 km/h 封顶显示。

### 稳定性与问题修复

- 修复低速（约 6 Hz）九号蓝牙链路在同时开启氮气加速与档位读取时偶发饿死功率/电量轮询的问题（#136），同步延长低频字段保鲜窗口并顺手修掉导航与投屏中的若干小 bug（笑），骑行体验更稳更顺。

## 安装与使用指引

1. **iOS（`iOS 16.0+` arm64）**：下载 **`NinebotDash-1.7.2-build35-unsigned.ipa`**（Bundle ID：`com.zyfzsi.ninebotdash`），通过 **TrollStore** 直接安装，或使用 **Sideloadly / AltStore / SideStore / 爱思助手** 签名安装。
2. **Android / 鸿蒙（`Android 8.0+`）**：下载 **`NinebotDash-Android-1.7.2-build35-release.apk`** 直接安装（同签名支持无缝覆盖升级），授予位置（建议「始终允许」）、附近设备/蓝牙及通知权限即可。
3. **九号一键配对免开官方 App**：彻底关闭官方「九号出行」后台，车辆通电靠近车头，在首页进入「九号车辆蓝牙 → 扫描并一键配对」，待提示车机就绪后短按车上 P 键即可完成配对并自动开启投屏开屏联动；如已备好离线凭证也可手动导入（优先读取）。不配对蓝牙时同样支持手机 GPS + 惯导测速。
4. **极核仪表、主题市场与投屏提示**：九号连上仪表 Wi-Fi（Android 支持 Wi-Fi Direct 直连）后点击「开始投屏」即可；极核 6.2 寸与 AE3 5 寸用户在「设置 → 仪表尺寸」选择对应型号、连上仪表 Wi-Fi 即可投屏（支持已记忆仪表自动重连，极核 6.2 寸支持 `60 FPS`）。打开「主题库 → 主题市场 / 导入」可随时热加载新主题，不投屏时也可直接切换为 **手机全屏横屏仪表模式** 使用。
