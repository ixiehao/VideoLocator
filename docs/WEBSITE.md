# Video Locator 官网

[英文](../website/index.html) · [简体中文](../website/zh/index.html) · [日本語](../website/ja/index.html)

`website/` 是完整静态站点。首页为英文，简体中文与日文各自有独立页面。画面演示使用原生单选控件与共享样式，所有下载链接指向 GitHub 最新正式发布。

首页从「记得画面，却找不到视频」切入，说明如何在私人素材库里手动标记时间点、按标签查找，以及如何启用可选的画面检索并跳回原片。需要逐段查看精华帧时，链接指向适用语言的 ShotMap 官网。

在项目根目录运行 `python3 -m http.server 4391 --bind 127.0.0.1 --directory website`，即可在本机访问 `http://127.0.0.1:4391/`。也可直接在浏览器打开 `website/index.html`。上线时部署 `website/` 内的静态文件。

## 发布与检查

[English](https://ixiehao.github.io/VideoLocator/) · [简体中文](https://ixiehao.github.io/VideoLocator/zh/) · [日本語](https://ixiehao.github.io/VideoLocator/ja/)

公开仓库的 `main` 分支使用 GitHub Actions 将 `website/` 部署到 GitHub Pages。改动合并后，工作流先验证三语页面、内部链接、资源和 Sitemap，再发布站点。可在项目根目录运行 `python3 .github/scripts/check-website.py` 复核。

## 素材

- 应用截图来自用合成视频搭建的隔离测试库，原图保留在[素材归档](distribution/screenshots)。官网与英文 README 共用无损 WebP，官网为窄屏提供较小变体。简体中文与日文官网使用本地化图注标明英文软件界面。
- 首屏的高山湖泊素材由内置 ImageGen 生成，以同一画面的不同取景演示时间点切换。网页使用 [桌面 WebP](../website/assets/alpine-frame.webp) 与 [窄屏 WebP](../website/assets/alpine-frame-small.webp)，由浏览器按显示宽度和像素密度选择。
- 三语页面各自声明 `assets/share-find-videos-<语言>.png`（1200 × 630 的 sRGB PNG）作为 Open Graph 与 X 分享卡。卡片突出按标签或画面搜索及跳转原片时刻；七语 README 复用同系列对应语种卡片。分享卡仅由网页元数据引用，普通浏览时无需下载。旧分享图地址保留供已有外部引用使用。
- 产品图标沿用现有品牌原稿。功能图标采用 Tabler Icons Outline v3.57.0，其 MIT 声明随站点当前版本保存。 [许可文件](../website/assets/TABLER-LICENSE.txt)

### 首屏图像提示词

> Use case: photorealistic-natural. Asset type: single hero video still for a minimalist macOS video indexing tool's website. Create a beautiful cinematic landscape still of an alpine glacial lake at blue hour, with rugged snow-dusted mountains catching a subtle peach sunrise along their ridges, still deep-blue water reflecting the mountains, and a small row of dark pines for natural scale. Wide landscape, strong readable silhouette, clear rock texture, a slightly filmic editorial look, deep petrol-blue shadows and a quiet concentrated area of amber light. Frame the most interesting silhouette and glacial water at center and slightly right, with landscape details that survive a wide crop. Natural photographic realism, premium cinema color, simple composition. Image only, no lettering, no logos, no watermark, no border, no fake app interface.
