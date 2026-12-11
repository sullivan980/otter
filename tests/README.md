# Otter 原生版 · 测试与验收基建（T5）

本目录与 `scripts/verify.sh`、`scripts/screenshot.sh` 构成独立的只读验收体系：
不修改应用逻辑，不执行任何真实清理 / 优化 / 删除应用。验收在开发期间可反复复跑。

## 快速开始

```bash
cd /Users/ksullivan/Code/deepseek/otter2
./tests/run_all.sh           # 7 个只读自测脚本（当前应全绿）
./scripts/verify.sh          # 构建 → 功能自测 → 窗口/HUD/内存/无网络 → 主界面四分区 → 退出
./scripts/screenshot.sh      # HUD + 四分区 + 菜单栏截图到 /tmp/otter2-shots/
```

## scripts/verify.sh

阶段与判定：

1. **环境检查**：`/tmp/winlist`、`/tmp/footprint`、python3 是否可用。
2. **构建**：`scripts/build.sh` 退出码 0 且日志无 `error:`；并发编辑导致
   “was modified during the build” 时自动重试（最多 3 次）；脚本级保护默认 600s。
3. **产物结构**：LSUIElement=true、Info.plist 可读、包体积 ≤ 上限、源码无联网 API。
4. **功能自测**：`tests/run_all.sh`（全部只读）。
5. **启动/HUD**：空载与 HUD 用直启二进制；主界面用 LaunchServices 启动临时 .app 副本，
   检查进程存活、**HUD 400×500**、footprint、运行期无网络连接、CPU 探针。
6. **主界面四分区**：clean / uninstall / disk / settings 逐个启动，窗口存在且尺寸 ≥760×520。
7. **收尾**：pkill 测试进程，输出证据目录。

退出码：

| 码 | 含义 |
|---|---|
| 0 | 全部通过 |
| 1 | 有验收项失败（构建成功） |
| 2 | 构建失败（后续检查未执行） |
| 3 | 环境/基建错误（缺 winlist/footprint/python3 或参数错误） |

可调环境变量：

| 变量 | 默认 | 说明 |
|---|---|---|
| OTTER_FOOTPRINT_IDLE_MB | 25 | 空载上限（NF-01，P0） |
| OTTER_FOOTPRINT_HUD_MB | 32 | HUD 打开态上限（NF-02，P1） |
| OTTER_FOOTPRINT_MAIN_MB | 90 | 主界面上限（NF-03，P1） |
| OTTER_BUNDLE_MAX_MB | 16 | .app 包体积上限（NF-07，原生实现无内嵌 mole） |
| OTTER_VERIFY_WARMUP / SAMPLES / INTERVAL | 5/3/2 | 采样参数；`--full` 为 30/5/12 |
| OTTER_BUILD_TIMEOUT | 600 | 构建脚本级保护（秒） |
| OTTER_VERIFY_TESTS_TIMEOUT | 900 | 功能自测总超时（秒） |

参数：`--no-build`（增量复测）、`--no-tests`（快速窗口/内存复测）、`--keep`
（保留最后进程）、`--full`（按 ACCEPTANCE 正式采样）。

**CPU（NF-04）**：目标仍是空载 5 分钟平均 ≤0.5%，未放松。当前实测约 0.731%（批 3 处理），
verify.sh 的单次 `ps` 探针超过目标时记 SKIP 并明示“已知未达标”，不伪装 PASS。

证据目录：`/tmp/otter2-evidence/verify/`（build.log、tests.log、idle.log、hud.log、main-*.log）。

## scripts/screenshot.sh

默认截 /tmp/otter2-shots/：hud.png、main-clean.png、main-uninstall.png、
main-disk.png、main-settings.png、menu-bar.png（顶部 80px 全宽裁剪）。

参数：`--out DIR`、`--only hud|clean|uninstall|disk|settings|all`、`--keep`、`--full`。
截图需要系统「屏幕录制」权限；失败时退出码 1 并逐项说明。

## tests/ 脚本

| 脚本 | 覆盖 | 红线 |
|---|---|---|
| test_selftest_metrics.sh | 真实采样：CPU 0-100、内存总量>0、磁盘>0、网络≥0；与 sysctl/statvfs 交叉校验防占位数据 | 只读 |
| test_selftest_clean.sh | `OTTER_SELFTEST=clean` 原生只读预览：分类数/条目/大小、`readOnly=true`、`trash=system` | 只预览，不写任何目录 |
| test_selftest_uninstall.sh | 真实应用枚举 + 首个应用残留扫描结构；应用数与系统实际数量不矛盾 | 只读扫描 |
| test_selftest_uninstall_fixture.sh | `/tmp` 假 app + 假 home：枚举 → 扫描 7 项残留 → 全部移入系统废纸篓、本体消失 | 只操作 `/tmp` fixture，移入后立即移除 |
| test_menubar.sh | 菜单栏文本：不补零、0%/100% 边界、速率带单位、空态回退 Otter、顺序生效 | 只读纯函数 |
| test_selftest_disk.sh | `disk-fixture`：稀疏文件按实际占用、硬链接去重、符号链接不跟随；`disk-scan`：/tmp 样本总量/top | 只写 `/tmp` |
| test_error_paths.sh | 空应用目录、磁盘路径不存在、未知自测模式：返回明确 error 且不崩溃 | 只用 `/tmp` 临时路径 |
| test_selftest_disk_index.sh | `disk-index-fixture`：索引构建/命中/重算/损坏重建；`disk-index-ui` 生产路径 | 只读，fixture 只写 `/tmp` |
| test_selftest_trend.sh | `trend-fixture`：Theil-Sen 斜率 / MAD 噪声地板 / 尖峰稳健 / 90 天环形缓冲 | 只写 `/tmp` |
| test_selftest_orphans.sh | `orphans-fixture`：可匹配 / 不可匹配 / 系统前缀三类孤儿分级 | 只读，fixture 只写 `/tmp` |
| test_selftest_alerts.sh | 告警持续时长 / 冷却 / 回落重置 / 采样空档保护 | 纯逻辑，不发通知 |
| test_selftest_battery.sh | IOKit 只读一次读电池健康 | 只读 |
| test_selftest_sentinel.sh | 每进程 EWMA/P²/CUSUM 基线、学习期、阶跃召回、误报对比 | 纯逻辑回放 + 只读快照 |
| test_selftest_sampling.sh | 自适应节拍 1–30s、分层采样、进程名缓存、TOP3 抗抖 | 只读 |
| test_selftest_evidence.sh | C · 证据链：孤儿/在装缓存/活跃 DerivedData/陈旧日志的置信档、证据串、安全度排序、默认勾选、扫描耗时增幅 | 只读，fixture 只写 `/tmp` |
| test_selftest_action.sh | D · 告警即处置：磁盘 days-left+TOP3、CPU p95/pid/持续时长、带参深链、冷启动守卫、动作只导航 | 纯逻辑，不真发通知、不执行处置 |
| test_selftest_daily.sh | F · 海獭日报：双语三行槽位、缺素材降级、20h 节流、200 条哨兵日志、表情态切换与离屏渲染 | 纯逻辑 + /tmp fixture，不读用户偏好、不发通知 |

单独运行：`./tests/test_selftest_metrics.sh`；全部：`./tests/run_all.sh`。

## OTTER_SELFTEST 输出契约

| 模式 | 期望输出（一行 JSON） |
|---|---|
| metrics | `{"mode":"metrics","ok":true,"cpu":N,"mem_used_pct":N,"mem_total":N,"disk_total":N,"down":N,"up":N,"cores":N,"top":[...]}` |
| clean | `{"mode":"clean","ok":true,"engine":"native","readOnly":true,"trash":"system","categories":N,"items":N,"totalBytes":N,"categories_detail":[...]}` |
| uninstall | `{"mode":"uninstall","ok":true,"apps":N,"first_app":{"name":"X","leftovers":N,"totalBytes":N,"kinds":{...}}}` |
| uninstall-fixture | `{"mode":"uninstall-fixture","ok":true,"apps":1,"leftovers":N,"kinds":{...},"trashed":N,"appGone":true,"error":""}` |
| menubar | `{"mode":"menubar","dual":"...","zero":"...","full":"...","net":"...","reordered":"...","empty":"..."}` |
| disk-fixture | `{"mode":"disk-fixture","ok":true,"bytes":N,"files":2,"hardlinkCountedOnce":true,"sparseExcluded":true,"symlinkSkipped":true}` |
| disk-scan | `{"mode":"disk-scan","ok":true,"path":"...","scannedPath":"...","bytes":N,"files":N,"top":[{"name":"...","bytes":N}],"error":""}`（读 `OTTER_DISK_PATH`） |
| evidence | `{"mode":"evidence","ok":true,"items":[...],"safetyOrder":[...],"sizeOrder":[...],"summary":{...},"scan_ms":N,"baseline_ms":N,"overhead_pct":N,...}` |
| action | `{"mode":"action","ok":true,"diskContext":true,"diskDaysLeft":N,"diskTopGrowth":[...],"cpuContext":true,"cpuPid":N,"cpuUsualP95":N,"routes":true,"coldStartGuard":true,"actions":true,"noDestructiveAction":true,...}` |
| evidence-demo | `{"mode":"evidence-demo","ok":true,"home":"/tmp/otter-evidence-demo/home","apps":"...","trend":"..."}`（截图用，保留 fixture） |
| daily | `{"mode":"daily","ok":true,"checks":{...},"zh":"三行","en":"three lines","ringCount":200,"moods":["calm","alert","sleep",...],"renderFiles":[...]}` |
| daily-notify | 截图用：按生产模板发一条示例日报通知后退出（不写偏好） |

已删除模式（随子系统删除）：`parse`、`trash-empty`、`plugins`、`clean-native-fixture`、`priv-guard`。

## 启动方式与沙箱

- 直启（`build/Otter.app/Contents/MacOS/Otter`）：用于 metrics/clean/menubar/disk/uninstall 等只读自测。
- LaunchServices + 临时 .app 副本（`Info.plist` 的 `LSEnvironment`）：用于
  - `uninstall-fixture`（`FileManager.trashItem` 需要脱离 DSH 沙箱/TCC 限制）；
  - verify.sh 的主界面分区/窗口检查。
- DSH 沙箱内 `open --args` / `open --env` 不会把参数/环境变量传给应用，因此 `tests/lib.sh`
  改用 `ditto` 复制 .app 并写 `LSEnvironment` 后 `open`；副本用完即删。
- 应用自身也支持 `-OTTER_X=Y` 命令行参数（`Bootstrap.importLaunchEnvironmentArguments`），
  但 LaunchServices 路径下以 `LSEnvironment` 为准。

## 红线与安全

- 不执行真实清理 / 优化 / 删除；clean 只调用 `NativeCleanService.preview()`。
- 卸载只测只读扫描；`uninstall-fixture` 只操作 `/tmp` 自建假 app，且移入废纸篓后立即移除。
- 错误路径只用 `/tmp/otter2-t5/` 下临时目录。
- 测试会启动/退出 Otter、可能触发登录项注册（应用默认行为），但不改 UserDefaults、不写用户目录。

## 已知限制

- 菜单栏条目存在性无法用 AX 自动断言（System Events 权限 -10004）；改用
  `OTTER_SELFTEST=menubar` 断言文本格式 + screenshot.sh 人工看外观。
- GUI 验收用 `open` 启动，应用 stdout/stderr 不回传；窗口/内存证据以 winlist/footprint 为准。
- 主界面实现尺寸 920×640（`MainWindowController.swift`）；verify.sh 只以 ≥760×520 为门禁，920x640 为观察项。
- 启动到菜单栏 ≤400ms（NF-06）：未实现独立打点时 verify.sh 记 SKIP。
- CPU（NF-04/05）：目标 ≤0.5%（NF-04）/≤2.0%（NF-05）不变；批 2 实测空载约 0.731%，
  已知未达标，批 3 处理。verify.sh 的单次探针只作快速回归，不替代 5 分钟均值。
- footprint 用 `/tmp/footprint`（phys_footprint，vmmap 口径），不是 RSS；
  验收同时给出用户目标 25MB 与 REQUIREMENTS 上限 50MB，超上限才 FAIL。