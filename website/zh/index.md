# Video Locator

> Mac 私人视频素材库：在本机给重要片段手动加标签，也可开启画面检索，让模型自动识别已索引的画面。搜到结果后，点击就能跳回原片对应时间点。原视频、标签和索引都保存在本地。

<https://ixiehao.github.io/VideoLocator/zh/>

## 特点

- **边看边标记。** 为视频里的关键画面添加自定义标签。
- **直接跳转。** 点击搜索结果，定位到对应时间点。
- **素材留在本机。** 标签和索引跟随素材库文件夹保存。

## 给想找回的片段加标签

通过胶片预览查看全片、10 秒或 30 秒范围，点击缩略图或标签标记即可跳转。按标签筛选标记，放大预览时继续保留当前位置。

- **标记：** 为当前画面保存标签。
- **查找：** 搜索标签，或筛选素材列表。
- **跳回：** 从标记直接定位到原片时间点。

## 还没打标签？试着描述画面

在配备 Apple 芯片的 Mac 上，开启画面检索并建立索引。常见场景和物体可以用 macOS Vision 检索；按描述查找画面时，使用 SigLIP 2 输入中文或英文场景描述，就能查看相似画面并跳回原片。

### 模型与运行条件

- 轻量模式无需 Python。
- 启用画面检索需要 Python 3.14，并为选定模型建立画面索引。
- 按描述查找画面时，可按需安装 SigLIP 2 及其推理库。

## 下载

- [下载 Mac 版](https://github.com/ixiehao/VideoLocator/releases/latest)
- Apple 芯片与 Intel · macOS 14 或更新版本
- 在发布页选择对应处理器的 DMG，把应用拖入「应用程序」。应用采用 ad-hoc 签名，尚未通过 Apple 公证。

## 相关应用

- [ShotMap](https://ixiehao.github.io/ShotMap/zh/) 可以把选好的精华帧整理成一张可带时间码的分镜图。

## 源码

- [GitHub 仓库](https://github.com/ixiehao/VideoLocator)
- [画面检索配置指南](https://github.com/ixiehao/VideoLocator/blob/main/docs/i18n/README.zh-CN.md#选择模型和推理库)
