# 发布 MacTern 更新

MacTern 的「检查更新…」从 GitHub Pages 读取
`https://kylindemons.github.io/MacTern/appcast.xml`。DMG 和增量包从对应版本的
GitHub Release 下载。Debug 和本地预览版的菜单项打开 GitHub Releases。

## 首次配置

1. 将 `.github/workflows/publish-appcast.yml` 合入 GitHub 默认分支，然后在仓库的
   **Settings → Pages → Build and deployment → Source** 选择 **GitHub Actions**。
   如果 `github-pages` 环境限制了部署来源，允许版本标签 `v*` 触发部署，
   或每次发布后从默认分支手动运行部署。
2. 下载与 [Package.resolved](../MacTern.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved)
   中锁定版本一致的 [Sparkle 完整工具包](https://github.com/sparkle-project/Sparkle/releases)。
   解压后运行 `/path/to/Sparkle/bin/generate_keys --account mactern` 一次。
   私钥保存在发布机的钥匙串中，后续发布继续使用同一个账户和密钥。妥善备份私钥。
3. 已安装的旧版用户需要手动安装一次带 Sparkle 的正式版。ad hoc 版首次打开时
   仍可能遇到 Gatekeeper 提示。Sparkle 用内置公钥验证更新清单和下载的更新。

## 每次发布

1. 在 Xcode 中递增 `MARKETING_VERSION` 和 `CURRENT_PROJECT_VERSION`。
   如需生成增量包，将最近几个**实际发布过的、带 Sparkle 的正式 DMG 原件**
   放入 `.build/release/update-history/`。首个 Sparkle 版本可以跳过此步。
2. 构建 Universal 2 DMG 及 Sparkle 更新产物：

   ```sh
   MACTERN_SPARKLE_BIN='/path/to/Sparkle/bin' \
   ./scripts/package-dmg.sh
   ```

   取得 Developer ID 证书后，可以同时设置 `MACTERN_SIGNING_IDENTITY` 和
   `MACTERN_NOTARY_PROFILE` 来签名和公证，继续使用同一个 Sparkle 密钥。

3. 创建与版本号匹配的草稿 Release，例如版本 `0.3.0` 对应 tag `v0.3.0`。
   上传 `.build/release/MacTern-0.3.0-Universal.dmg` 以及
   `.build/release/updates/v0.3.0/` 中的 `appcast.xml` 和所有 `.delta`，
   保持文件名和内容原样。上传完成后将 Release 发布为最新正式版。
4. 确认 Actions 中 **Publish Sparkle appcast** 部署成功。它会把最新正式 Release 的
   `appcast.xml` 原样部署到 Pages。需要重试时，可在 Actions 页面手动运行部署。
   用上一版正式应用从菜单检查更新，确认可以安装和重新启动。

Sparkle 只保留符合条件且比完整包小得足够多的增量包。没有适用补丁的用户会下载完整 DMG。
