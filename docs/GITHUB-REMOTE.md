# GitHub 远端与发布对接说明

本说明记录 Video Locator 的 Git 基线、`main` 推送经过与后续 GitHub 对接步骤。本地提交、测试和整理文档不代表获得新的远端操作授权；下方「待授权操作」在用户明确授权前不得执行。

## 当前本地与远端状态

- 仓库根目录：工作区的 `VideoLocator/`，默认分支 `main`，已配置远端 `origin` 为 `https://github.com/ixiehao/VideoLocator.git`，本地 `main` 跟踪 `origin/main`。
- 远端历史：2026-12-10 至 2026-12-11 的公开提交（从 `v0.3.95` 发布提交 `632c95b` 到 `1a54df6 Optimize website and README images`）。标签 `v0.3.95` 仍指向原提交，未移动。
- 本地基线：`ecd1cc4 初始化 VideoLocator 源码基线`（2026-12-19）。它与远端 `main` 没有共同祖先，内容领先远端（关于窗口、公开首页稿与英文截图、图标与本地化更新等 39 个文件差异）。
- 合并与推送：2026-12-22 在本地以「保留本地内容」的方式合并远端 `main`（`git merge --allow-unrelated-histories -X ours origin/main`，并移除 5 个远端独有、本地基线已弃用的 Tabler SVG，使合并后的树与已测试提交一致），生成合并提交 `ef548c9`（父提交为本地 `084cd14` 与远端 `1a54df6`），随后普通快进推送 `1a54df6..ef548c9`。其中 `084cd14` 是性能与界面优化提交。
- 不要强推或改写 `main` 的已公开历史，也不要移动已发布的 `v0.3.95` 标签；后续同步统一用合并或变基后快进推送。
- 公开文档指向的仓库是 `https://github.com/ixiehao/VideoLocator`，官网是 `https://ixiehao.github.io/VideoLocator/`。
- `.gitignore` 已排除构建和打包产物（`.build/`、`dist/`）、本地维护记录与 dSYM（`维护记录/`）、本机素材库索引（`*.sqlite3`、`.VideoLocator.*`）、导入的模型与运行时权重、Python 缓存及 `.DS_Store`。`dist/` 与 `维护记录/` 不入库。

## 待授权操作

以下操作均需用户明确同意后再执行；涉及远端设置、发布或对外内容的改动，执行前先核对现状与凭据（由本机凭据助手或 `gh auth` 管理，不写入仓库文件）。

| 序号 | 操作 | 说明 |
| --- | --- | --- |
| 1 | 仓库设置与 GitHub Pages | Pages 已启用（2026-12-22 核对）：仓库公开，`https://ixiehao.github.io/VideoLocator/` 及 `/zh/`、`/ja/`、`sitemap.xml` 均返回 200。`website/` 由 `.github/workflows/pages.yml`（工作流 `Deploy Video Locator website`）在 `main` 分支的页面、校验脚本或工作流变更时验证并部署，Pages 发布来源为 GitHub Actions，HTTPS 强制；最近一次部署为 2026-12-11 成功。仓库描述与主页已填写；主题（topics）为空未设置；`main` 未设分支保护（无保护规则、无 rulesets，可直接推送）；合并方式允许 merge、squash、rebase，未开启合并后自动删除分支；Wiki 开启、Discussions 关闭；社交预览需在仓库网页设置中人工核对（API 不返回）。以上设置是否调整需另行授权。 |
| 2 | 版本与标签 | 已发布的 `v0.3.95` 标签指向原发布提交（构建号 98），不要替换或移动。`build-app.sh` 已递增为 0.4.1（构建号 104），对应 2026-12-26 本地试用包（内置预览播放器替换为 NextFramePlayerKit `Kit-v0.2.1` / `9ab121e`）；`main` 上仍有一批 0.4.x 本地提交（含 NextFramePlayerKit 接入与本次打包文档）尚未推送到 `origin/main`，也未创建 `v0.4.1` 标签或 Release，相关远端操作需另行授权。后续版本继续递增版本和构建号。 |
| 3 | 正式构建与安装包 | 执行 `VIDELOCATOR_RELEASE_REPOSITORY=ixiehao/VideoLocator sh build-app.sh`；配置打包 Python 后执行 `sh package-trial.sh`，生成 `dist/VideoLocator-<版本>-Mac-AppleSilicon.dmg` 与 `.sha256`。 |
| 4 | 创建 GitHub Release | 使用对应 `v<版本>` 标签发布正式安装包与校验文件，按实际发布类型标注预览或正式，写明仅支持 Apple Silicon、macOS 14 及以上、ad-hoc 签名且未公证。`dist/` 里的组件压缩包与校验文件是否随 Release 公开，需先核对既有发布安排和许可后决定。 |
| 5 | 同步公开首页稿 | `docs/distribution/README.md` 是公开仓库首页稿；发布后如需同步到 GitHub 文档仓库，需单独授权。 |

## 推送前检查

1. **仓库状态**：确认 `git status --short --branch` 干净、`git log -1 --oneline` 为预期提交；检查 `git diff --check`。
2. **公开范围**：检查待提交差异，确认不含个人路径、账号、令牌、真实素材、本机索引、缓存、模型权重或测试日志。`.gitignore` 不替代人工检查。
3. **回归验证**：按 [维护文档](README.md) 与 [BUILDING.md](BUILDING.md) 运行验证，记录环境与实际结果。
   - `swift test --disable-sandbox`
   - `PYTHONPATH="$PWD/Index" python3.14 -B -m unittest discover -s Index/tests`
   - `python3 .github/scripts/check-website.py`
4. **许可与组件**：保留根目录 `LICENSE`（MIT）、`Resources/Tabler/LICENSE.txt` 及 `Resources/SemanticModel/NOTICE.md`、`Resources/ActionModel/NOTICE.md`。不要把需要单独下载的模型权重或推理库提交进仓库。
5. **安装包复核**：挂载最终 DMG，核对 Finder 布局、应用与「应用程序」链接、`codesign --verify --deep --strict`、架构与最低系统，确认包内没有开发路径、真实素材、索引、缓存或凭据；计算并比对 SHA-256。

## 发布后回读（需授权发布后执行）

- 以匿名方式访问 `https://github.com/ixiehao/VideoLocator/releases/latest`，核对标签、附件文件名和校验文件。
- 下载正式 DMG 与 `.sha256`，核对 SHA-256 与发布说明一致。
- 重新检查官网 `https://ixiehao.github.io/VideoLocator/`、`/zh/`、`/ja/` 和三语下载链接。
- 若检查发现错误，不覆盖已发布标签或产物；通常通过发布新版本修复。
