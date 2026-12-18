# Otter 水獭 · 原生版（otter2）

菜单栏常驻的 macOS 小工具：实时 CPU / 内存 / 磁盘 / 上传 / 下载，清理磁盘垃圾，干净卸载应用。
清理 / 卸载 / 磁盘分析均为原生 Swift 实现，无第三方 CLI / mole 依赖。

## 为什么重做

旧版 Tauri + WKWebView（`otter/`，冻结留档）：空载约 208MB RSS、菜单栏富文本不可读、缺自启/通知/引导/插件化。
原生版实测：**空载 footprint 18.9MB、HUD 打开 18.9MB、主界面扫描中约 36MB**（活动监视器口径），菜单栏默认 `42% 61%`（不补零、带单位、越界才变色）。

## 构建 / 运行

```bash
cd otter2
./scripts/build.sh          # 开发构建，包含 tests/Swift 自测入口
./scripts/build.sh --release # 正式构建，排除自测入口和模拟数据
open build/Otter.app

./scripts/make_dmg.sh       # 组装 Otter-<版本>.dmg（Applications 软链）
./scripts/verify.sh         # 一键验收（构建/窗口/内存/测试/网络）
```

依赖：macOS 13+、命令行工具（swiftc / codesign / hdiutil）。无第三方依赖。
注意：当前 CommandLineTools 27.x 的 SDK 缺 SwiftUI 宏插件，build.sh 默认使用 `MacOSX26.5.sdk`（可用 `OTTER_SDK` 覆盖）。

## 功能

- **菜单栏**：自定义勾选（CPU/内存/磁盘/上传/下载）、固定宽度防抖动、5 种显示样式（数值/带名称/图标/中点/趋势）、獭图标可关；图标打开时随「平静 / 警觉 / 睡觉」表情切换；≥85% 才红。
- **HUD**（400×500，全屏 Space 可弹、不抢焦点）：纵向堆叠模块（CPU 曲线 + 8 核、内存曲线、磁盘容量、上下行、TOP3）+ 清理/卸载/主界面。
- **清理**：原生引擎只读扫描用户缓存/日志/废纸篓/Xcode/开发缓存 → 勾选后执行 → 普通项移入系统废纸篓（可恢复）、系统缓存授权后直删；白名单保护。
- **卸载**：应用列表（搜索/排序）→ 关联残留扫描（本体/缓存/偏好/数据/日志/启动项/共享容器）→ 移入系统废纸篓；运行中应用会提示，部分失败可见。
- **磁盘**：只读目录分析（大目录/大文件，可下钻；以实际 allocated size 统计，稀疏文件/硬链接去重）。
- **海獭日报**：每天首次采样时按本地模板生成三行日报（磁盘增量/TOP1 目录、24h 哨兵摘要、days-left），双语、零网络；通知默认开，历史最近 7 条在磁盘分区「空间编年史」下方。
- **设置**：登录自启（SMAppService）、系统通知、界面语言、菜单栏指标勾选/獭图标/高负载变色、空闲采样间隔、阈值告警、清理白名单、关于。
- **已移除**：mole 内置 CLI、HUD/菜单栏插件系统、应用内自建回收站（清理改走系统废纸篓）。

## 架构

```
Sources/Otter/
├── App/          main / AppDelegate / AppState / Onboarding
├── Core/         Models / Formatters / Prefs / Services(协议) / FileTrash / MenuBarFormat
├── Metrics/      RealMetricsSampler（host_processor_info / host_statistics64 / statfs / getifaddrs / libproc）
├── Engine/       NativeCleanService / PrivilegedCleaner / UninstallService
├── Services/     Bootstrap / LoginItem / Notifications
└── UI/           StatusBarController / HUD* / MainWindowController / MainViews/
```

数据流：`AppState` 后台采样（HUD 可见 1s / 隐藏 2s）→ 主线程发布 → 菜单栏 + HUD 刷新。

## 验收与证据

- 规格：`docs/SPEC.md`（顶部有实现现状差异）；验收矩阵：`docs/ACCEPTANCE.md`；测试：`tests/` + `scripts/verify.sh`（证据默认落 `/tmp/otter2-evidence/`）。
- 测试现状：`tests/run_all.sh` 18 个脚本全绿；`scripts/verify.sh` 除已知 NF-04 CPU 目标（≤0.5%，当前约 0.731%，批 3 处理）外全部通过。
- 开发/验收钩子：
  - 环境变量：`OTTER_SHOW_HUD=1`、`OTTER_SHOW_MAIN=1`、`OTTER_MAIN_SECTION=clean`、`OTTER_NO_ONBOARD=1`、`OTTER_AUTO_SCAN=clean|uninstall`、`OTTER_LOGIN_OFF=1`。
  - 自测模式：`OTTER_SELFTEST=metrics|clean|menubar|disk-fixture|disk-scan|uninstall|uninstall-fixture|sentinel|sampling|evidence|action|dedup|daily`（结果一行 JSON；`OTTER_SELFTEST_OUT=<path>` 可落盘）。
  - 跨沙盒：`open -n build/Otter.app --args -OTTER_SHOW_MAIN=1`（启动时由 Bootstrap 把 `-OTTER_*` 参数转环境变量）。测试脚本用带 LSEnvironment 的临时 .app 副本，见 `tests/lib.sh`。

## 与旧版关系

- `otter/`：Tauri 版，冻结留档，仅作业务逻辑参考。
- `otter2/`：本仓库；需求见 `otter/REQUIREMENTS.md`。
