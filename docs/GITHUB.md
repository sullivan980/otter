# GitHub 发布

仓库：https://github.com/sullivan980/otter

## 已配置
- remote：`ssh://git@ssh.github.com:443/sullivan980/otter.git`
  （本机 22 端口被网络拦截，仓库内 `core.sshCommand` 固定走 443）
- 分支：master
- 标签：v0.27.0

## 首次创建 Release（网页，约 1 分钟）
1. 打开 https://github.com/sullivan980/otter/releases/new
2. Tag 选 `v0.27.0`
3. 标题填 `v0.27.0`
4. 上传本机 `otter2/Otter.dmg` 作为 asset
5. Publish release

## 备用更新源（不走 GitHub API，不限流）
仓库根目录的 `update.json` 可直接作为自定义 JSON 更新源：

    https://raw.githubusercontent.com/sullivan980/otter/master/update.json

每次发版改 version / dmg / page / notes 即可。

## Otter 内开启自动更新
0.28+ 已默认填好；旧版本在 设置 → 更新 填：

    https://api.github.com/repos/sullivan980/otter/releases/latest

点「检查更新」，应显示已是最新（或新版本）。
之后每次发版：打 tag → Release 上传新 DMG → 用户端即可检查到。

## 以后推送
    git push
    git push origin <tag>

SSH 443 配置已写入仓库本地（不污染全局 ~/.ssh/config）。

## 注意
- 历史里仍包含已删除的 mole 代码，仓库当前为 Public；
  如需彻底移除历史，可在发布稳定版后重建一个干净仓库。
## 应用内「检查更新」

0.32+ 起应用自带更新检查（菜单栏右键「检查更新…」、设置 →「更新」）：

1. 读仓库根 `update.json`（`https://raw.githubusercontent.com/sullivan980/otter/master/update.json`）；
2. 远端版本 > 当前版本时提供「下载并安装」；
3. 下载走 `update.json` 里的 `dmg` 地址 → 挂载 → 校验 bundle id / 版本 / 签名 → 退出后替换 `/Applications/Otter.app` 并重启。

发版时两种投递方式二选一：

- **GitHub Release**（CI 可用时）：打 tag → Actions 构建并上传 DMG、自动改 `update.json`；
- **仓库内 DMG**（CI 不可用时）：把 DMG 放到 `dist/Otter-<version>.dmg`，`update.json` 的 `dmg` 指向对应 raw 地址。

命令行验收：

    ./build/Otter.app/Contents/MacOS/Otter --check-update
    OTTER_UPDATE_CURRENT=0.31.0 ./build/Otter.app/Contents/MacOS/Otter --check-update   # 强制按旧版本比较
