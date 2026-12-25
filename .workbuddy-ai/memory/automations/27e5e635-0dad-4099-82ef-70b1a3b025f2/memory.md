# Automation memory: GitHub build status check & auto-retry (huaixiaodu/xiaoha)

## 2026-12-25 09:50 (首次执行)
- 最新 run #6 (51701786383, commit 4b97180 "capture xcodebuild stderr...") 状态 **failed**，耗时 15m 2s，无 artifact。
- 失败原因（Annotations，全部命中 runner 容量特征，无 xcodebuild 编译错误）：
  - "The job was not acquired by Runner of type hosted even after multiple attempts"
  - "Internal server error. Correlation ID: 4ba2e044-a591-43ee-95f8-feb78feddf32"
  - "Due to capacity constraints, jobs targeting macOS arm64 runners may experience longer queue times."
  - 注：workflow 内置 3-attempt retry（attempt-2/3 均 0s 未启动即被取消）。
- 判定：容量问题 → 执行重试。工作区 clean、与 origin/main 同步。
- 操作：`git commit --allow-empty -m "ci: scheduled retry (runner capacity)"` → 新提交 841d58d，`git push origin main` 成功（4b97180..841d58d）。
- 结果：新 run #7 (51704726521) 已触发并处于 **queued** 状态。
- 未做 force push，未修改任何文件内容。

## 环境要点（供后续轮次复用）
- 工作区：C:/Users/Administrator/WorkBuddy AI/2026-12-24-23-50-09/XiaohaMon，remote 为 git@github.com:huaixiaodu/xiaoha.git，SSH 配置（~/.ssh/config → IdentityFile ~/.ssh/xiaohamon_gh）可直接推送。
- 历史 run 失败模式：#2~#6 全部为容量/排队失败（15m 左右超时 "not acquired by Runner"）；尚未有过 success，也尚未出现过 xcodebuild 编译错误（run #6 专门加了 build.log 采集，若未来失败需检查日志中 "xcodebuild error:" 行）。
