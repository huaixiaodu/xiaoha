# CarWithin 移植版 ipa 构建说明（已就绪，本分支 = carwithin）

本分支已包含：CarWithin 完整源码 + NinebotDash 三功能移植（iOS 端）+ 双构建配置。

## 当前状态
- GitHub Actions 已随本次 push 自动触发（workflow "Build unsigned IPA (CarWithin)"，双 macOS 镜像池抢机器）。
- 构建完成页面：https://github.com/huaixiaodu/xiaoha/actions
- 下载：进入该次运行页 → Artifacts → `CarWithin-unsigned-ipa`（或 `-alt`）。

## Codemagic 构建（备用/主用均可）
1. 打开 codemagic.io → Applications 里已有的 xiaoha 应用（与本仓库相连）；
2. Start new build 时：Branch 选 **carwithin**，Workflow 选 **carwithin-unsigned-ipa**；
3. 完成后在 build 页 Artifacts 下载 `CarWithin-unsigned.ipa`。
   （若应用列表里还没有 carwithin-unsigned-ipa workflow：应用设置里刷新/重新解析 codemagic.yaml 即可出现。）

## 签名安装
爱思助手 / Sideloadly + Apple ID 自签（免费 ID 7 天有效）。

## MFi 配件身份（真车本机 CarPlay 必需）
从官方 v1.0.10 ipa 提取 certificate.p7b / leaf.cer / private.x963 → base64：
- Actions：仓库 Settings → Secrets and variables → Actions → New repository secret，
  建 MFI_CERT_P7B_B64 / MFI_LEAF_CER_B64 / MFI_PRIVATE_X963_B64（值为文件 base64），
  两个 job 的 "Stage MFi identity" 步骤会自动解码写入 App/BundledIdentity/，配好后重新构建即可。
- Codemagic：Environment variables 建变量组 mfi_identity（三变量，secure）→ workflow 构建设置勾选 → 重新构建，yaml 自动注入。

## 本分支内容
- CarWithin 上游 v1.1.2 源码（AGPL-3.0）+ 三功能移植（见仓库根 使用说明.md 的改动文件表）
- codemagic.yaml（workflow: carwithin-unsigned-ipa）
- Tools/ci_build_carwithin.sh（generate_project.py → xcodebuild 未签名 → 打包）
- .github/workflows/build-ipa.yml（push carwithin 分支自动触发，双镜像池）
