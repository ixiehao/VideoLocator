# Video Locator

在 Mac 上浏览自己的视频素材库。用标签标记画面，之后可以按标签查找，点一下回到原视频的时间点。

[下载 macOS 版](https://github.com/ixiehao/VideoLocator/releases/latest) · [提交问题](https://github.com/ixiehao/VideoLocator/issues) · [English](#english)

## 安装

适用于 Apple Silicon（M 系列芯片），需要 macOS 14 或更新版本。下载 `VideoLocator-<版本>-Mac-AppleSilicon.dmg`，打开后把 Video Locator 拖入「应用程序」。安装包采用 ad-hoc 签名，尚未通过 Apple 公证。下载页同时提供 SHA-256 校验文件。

## 快速上手

1. 点击「添加文件夹」，选择视频目录。文件列表会随扫描逐批显示，并包含子目录。
2. 选中影片，拖动播放器进度条或点击「快速浏览」缩略图。点击现有标签可标记当前画面，也可输入新标签。
3. 通过搜索框查找文件名或标签。点击标签结果会定位到对应画面。素材列表默认按名称升序，也可按修改时间、文件大小或所在文件夹排序。
4. 通过菜单「语言」切换简体中文、繁體中文、English 或日本語。通过「帮助 → 检查更新…」查看最新发布。

轻量模式可直接使用，素材库、基础预览和手动标签无需 Python。需要画面语义检索时，可在「模型与推理库」按需配置。系统播放器无法打开的部分格式可通过本机 FFmpeg 浏览静帧。

## 素材库与隐私

扫描、预览、标签和检索均在本机执行。索引与标记随素材库文件夹保存。移动文件夹或更换电脑时，请一同保留其中的 `VideoLocator.catalog.sqlite3` 以及各目录已有的 `VideoLocator.sqlite3`。标记与封面时间点写入索引，原视频保持原样。

图标采用 Tabler Icons。许可证随安装包分发。 [Tabler Icons](https://github.com/tabler/tabler-icons/tree/v3.49.0)

## English

Video Locator organizes local video folders and lets you tag frames with custom labels. Open a tagged result to jump to its timestamp. The main library and manual tags run without Python. Visual search components can be installed on demand.

Download the DMG for **Apple Silicon with macOS 14 or later**, then drag Video Locator to Applications. The app is ad-hoc signed and has not been notarized by Apple. Indexes and tags are stored alongside your video library. [Download and checksum](https://github.com/ixiehao/VideoLocator/releases/latest)
