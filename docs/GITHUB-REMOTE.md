# GitHub 远端与发布对接说明

本说明列出 Video Locator 本地 Git 基线与 GitHub 对接所需的步骤。本地提交、测试和整理文档不代表获得远端操作授权；下方「待授权操作」在用户明确授权前不得执行。

## 当前本地基线

- 仓库根目录：工作区的 `VideoLocator/`，默认分支 `main`。
- 已初始化本地 Git 并提交当前源码基线；提交号以 `git log -1 --oneline` 为准。
- 尚未配置 `origin`，也没有本地 tag。不要执行 `git push`、创建 Release、修改仓库设置或上传任何文件。
- 公开文档指向的预期仓库是 `https://github.com/ixiehao/VideoLocator`，官网是 `https://ixiehao.github.io/VideoLocator/`；README 和构建文档还引用既有 `v0.3.95` 发布与标签。接入前先确认远端现状，避免覆盖已有历史。
- `.gitignore` 已排除构建和打包产物（`.build/`、`dist/`）、本地维护记录与 dSYM（`维护记录/`）、本机素材库索引（`*.sqlite3`、`.VideoLocator.*`）、导入的模型与运行时权重、Python 缓存及 `.DS_Store`。`dist/` 当前约 295 MiB、`维护记录/` 约 85 MiB，均不入库。

## 待授权操作

以下操作均需用户明确同意后再执行；涉及远端的操作还需用户提供可用的 GitHub 登录凭据（由本机凭据助手或 `gh auth` 管理，不写入仓库文件）。

| 序号 | 操作 | 说明 |
| --- | --- | --- |
| 1 | 确认远端仓库 | 若 `ixiehao/VideoLocator` 尚不存在，需先决定可见性与归属，再创建空仓库；若已存在，核对默认分支、现有提交、标签和 Releases。 |
| 2 | 配置远端 | 获准后执行 `git remote add origin https://github.com/ixiehao/VideoLocator.git` 并 `git fetch origin`，先比较远端历史。 |
| 3 | 首次推送 | 本地是新建的独立历史，若远端已有提交，`git push -u origin main` 会被拒绝。此时停止并交由用户决定；不要强推，不要覆盖既有 `v0.3.95` 标签或发布。 |
| 4 | 仓库设置与 GitHub Pages | 确认描述、主页、主题、社交预览、分支保护及 Pages 发布来源。`website/` 由 `.github/workflows/pages.yml` 在 `main` 分支的页面或工作流变更时验证并部署；Pages 是否已启用及权限需在仓库设置中核对。 |
| 5 | 版本与标签 | `build-app.sh` 当前版本为 0.3.95（构建号 98），与既有 `v0.3.95` 发布对应。新版本须先递增版本和构建号，不替换已发布标签。 |
| 6 | 正式构建与安装包 | 执行 `VIDELOCATOR_RELEASE_REPOSITORY=ixiehao/VideoLocator sh build-app.sh`；配置打包 Python 后执行 `sh package-trial.sh`，生成 `dist/VideoLocator-<版本>-Mac-AppleSilicon.dmg` 与 `.sha256`。 |
| 7 | 创建 GitHub Release | 使用对应 `v<版本>` 标签发布正式安装包与校验文件，按实际发布类型标注预览或正式，写明仅支持 Apple Silicon、macOS 14 及以上、ad-hoc 签名且未公证。`dist/` 里的组件压缩包与校验文件是否随 Release 公开，需先核对既有发布安排和许可后决定。 |
| 8 | 同步公开首页稿 | `docs/distribution/README.md` 是公开仓库首页稿；发布后如需同步到 GitHub 文档仓库，需单独授权。 |

## 推送前检查

1. **仓库状态**：确认 `git status --short --branch` 干净、`git log -1 --oneline` 为预期基线；检查 `git diff --check`。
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
