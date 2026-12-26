# Video Locator 维护文档

- [产品和使用说明](../README.md) · [公开仓库首页稿](distribution/README.md) · [问题反馈](https://github.com/ixiehao/VideoLocator/issues)
- [构建、测试与第三方组件](BUILDING.md) · [官网源码与预览](WEBSITE.md) · [GitHub 远端与发布对接说明](GITHUB-REMOTE.md)
- [SQLite 索引、可选组件与跨系统约定](../Index/README.md) · [画面检索评测](../tools/visual-evaluation/画面检索评测.md)

## 开发与验证

构建需要 macOS 和 Swift。素材库、播放器和手动标记使用 Swift、SQLite 与 AVFoundation。画面检索的可选 Python 模块位于 `Index/`，用 `PYTHONPATH="$PWD/Index" python3.14 -B -m unittest discover -s Index/tests` 运行工具测试。模型与推理库通过应用按需安装。

运行 `swift test --disable-sandbox` 验证原生逻辑。媒体测试使用授权或合成样片，通过测试代码中列出的 `VL_*` 环境变量提供路径。录像、数据库和应用控制目录使用隔离测试数据。

## 打包与发布

1. 在 `build-app.sh` 中递增版本与构建号。正式构建运行 `VIDELOCATOR_RELEASE_REPOSITORY=ixiehao/VideoLocator sh build-app.sh`。应用的「帮助 → 检查更新…」读取该仓库的公开 Releases。
2. 运行 `sh package-trial.sh` 生成当前架构的 DMG 及 `.sha256`。正式发布使用 [双架构 CI](../.github/workflows/macos.yml) 验证和分别打包 Apple Silicon 与 Intel。打包工具按 [README](i18n/README.zh-CN.md#构建安装包) 配置。
3. 挂载成品，核对 Finder 安装布局、签名、架构、最低系统及应用启动。检查最终镜像中的文件与二进制，确认未包含开发路径、真实素材、索引、测试缓存或凭据。对应 UUID 的 dSYM 随维护记录单独归档。
4. 用相同版本的 `v<版本>` tag 发布安装包和校验文件。同步本仓库七种 README、[变更记录](../CHANGELOG.md) 与三语官网。发布后以匿名方式检查 `releases/latest`、下载安装包及校验文件并复核 SHA-256。已发布版本需要修改时发布新版本。

## 隐私与第三方组件

公开仓库使用 [MIT 许可证](../LICENSE) 发布应用源码、构建脚本和测试，并提供正式版本下载与问题反馈。测试素材、真实索引和维护记录由本地工作区管理。随包组件的许可见 [Tabler Icons](../Resources/Tabler/LICENSE.txt) 与 [可选模型声明](../Resources/SemanticModel/NOTICE.md)。
