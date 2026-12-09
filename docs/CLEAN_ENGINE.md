# 清理引擎（原生，0.8 起）

重构后 mole 已从应用内移除，清理 / 卸载 / 空间扫描全部为原生 Swift 实现。

## 清理分类

| 分类 | 路径 |
|---|---|
| 用户缓存 | ~/Library/Caches/* |
| 用户日志 | ~/Library/Logs/* |
| 废纸篓 | ~/.Trash/* |
| Xcode 缓存 | ~/Library/Developer/Xcode/DerivedData、CoreSimulator/Caches |
| 开发缓存 | ~/.npm/_cacache、~/.gradle/caches |
| 系统缓存（需授权） | /Library/Caches/*（默认不勾选；只允许该前缀，脚本单引号转义） |

- 只列实际占用 >0 的项；白名单路径跳过。
- 按勾选条目执行；普通项移入系统废纸篓（Finder 可恢复，清空废纸篓才真正释放磁盘）。
- 系统缓存需要一次管理员授权（osascript），默认不勾选；`PrivilegedCleaner` 只接受 `/Library/Caches/` 下的路径，拒绝 `..`、符号链接与白名单路径。

## 卸载
- 应用列表来自 /Applications、~/Applications。
- 残留：应用本体、Caches、Preferences、Application Support、Logs、
  Saved Application State、WebKit、HTTPStorages、Containers、Group Containers、
  Application Scripts、LaunchAgents。
- 移入废纸篓，可还原。

## 空间
见 docs/SPACE.md。

## 自测
- OTTER_SELFTEST=clean：原生清理只读预览（分类/条目/字节 + readOnly/trash 语义）。
- OTTER_SELFTEST=uninstall & uninstall-fixture：真实扫描 / /tmp 假应用，断言残留识别与移入废纸篓。
- OTTER_SELFTEST=disk-fixture & disk-scan：稀疏文件/硬链接/符号链接的占用统计。
- 已删除：clean-native-fixture（SafeTrashService 移除）、priv-guard（未接线）。
## 系统废纸篓（安全清理）

- 清理（用户级）不再直接删除，而是逐项移入 macOS 系统废纸篓（`FileManager.trashItem`），
  Finder 可恢复；清空废纸篓后才真正释放磁盘。
- 应用内不再维护自建回收站（`SafeTrashService` 已删除），设置页也没有「Otter 回收站」。
- 系统缓存需要管理员，不进入废纸篓，仍为授权后直接删除（不可恢复）。
