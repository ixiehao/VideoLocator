# Video Locator

**Which video has the moment you remember?** Video Locator helps you organize your personal video library on your Mac. Add your own tags to key moments, or enable visual search so the app can recognize scenes in indexed footage. Search for a tag or describe what you remember, then click a result to jump to its timestamp in the original video.

Want to see the highlights from a whole folder at a glance? [ShotMap](https://ixiehao.github.io/ShotMap/) turns the frames you choose into one contact sheet per video, with optional timecodes.

[Website](https://ixiehao.github.io/VideoLocator/) · [Download for Mac](https://github.com/ixiehao/VideoLocator/releases/latest) · [Report an issue](https://github.com/ixiehao/VideoLocator/issues)

[English](README.md) · [简体中文](docs/i18n/README.zh-CN.md) · [Français](docs/i18n/README.fr.md) · [Русский](docs/i18n/README.ru.md) · [Español](docs/i18n/README.es.md) · [日本語](docs/i18n/README.ja.md) · [한국어](docs/i18n/README.ko.md)

<img src="website/assets/share-find-videos-en.png" width="820" alt="Video Locator — Find videos by tag or scene, and jump to the matching moment." />

<img src="website/assets/library-en.webp" width="760" alt="Video Locator library with a video selected, a frame preview, and manual tags">

## Install

Choose the **Apple Silicon** or **Intel** DMG from [GitHub Releases](https://github.com/ixiehao/VideoLocator/releases/latest). Both builds require macOS 14 or later. Open it and drag Video Locator to Applications. The release page includes a SHA-256 checksum. The app is ad-hoc signed and has not been notarized by Apple.

Libraries, system-supported previews, and manual tags work right away. The **Language** menu offers English, 简体中文, 繁體中文, and 日本語. To check for a new release, choose **Help → Check for Updates…**.

Choose **Video Locator → About Video Locator** to copy the installed version, find official links, or read bundled licenses.

## Browse and mark footage

1. Choose **Add Folder**. Subfolders are included, and the list fills in as the library is scanned.
2. Select a video and use the timeline, filmstrip, or **Quick Browse** thumbnails to find a frame. Apply an existing label or type a new one in **Manual Marking**.
3. Search by filename or tag. Click a tagged result to jump back to the marked frame. In **Tag Library**, you can manage labels or transfer tag names between libraries via import and export.

The filmstrip shows the full video or a 10- or 30-second window, with your labels as markers. Click a thumbnail or marker to seek, and filter markers by label. The compact and enlarged previews share the same playback position.

Scroll over the preview image with a mouse or trackpad to move through the video. Hold Option to move in smaller increments. This works in the library preview and the enlarged player. Scrolling over the **Quick Browse** or marked thumbnails still moves the thumbnail strip.

The list and grid sort by name by default. You can also sort by modification date, size, or folder.

## Search inside videos with a model

Optional visual search requires Apple Silicon. The Intel build supports libraries, system-supported previews, and manual tags.

1. Install the standard macOS build of **Python 3.14** and run it natively on Apple Silicon. In Video Locator, open **Models & Runtimes** and choose **Recheck**.
2. Turn on **Enable Visual Search**, then select a model. Use **macOS Vision** for common scene and object keywords, or install **SigLIP 2 Base** and the **inference runtime** for queries written as descriptions.
3. Choose **Build Visual Index** for a library. Select **Visual** in the search mode control. With SigLIP 2, you can search in English or Chinese, for example `snow-covered mountains` or `雪山`.
4. Review the matching thumbnails. Results are grouped by video, and each thumbnail jumps to a matching timestamp. To keep a match, mark it with one of your own tags.

Matches depend on the model and sampled frames. Brief scenes may be missed, and similar scenes can appear in the results. Search is limited to footage indexed with the selected model.

<img src="website/assets/visual-search-en.webp" width="760" alt="Search Frames results for snow-covered mountains, with a matching timestamp selected">

### Automatic tag suggestions

Video Locator has an experimental SigLIP 2 workflow that uses manually labeled examples from a library to suggest the same tags at timestamps in other videos. Automatic tag suggestions are paused and have no user-facing control in this release. The released model workflow finds matching frames for you to review and tag.

## Models and dependencies

| Component | Used for | How to get it |
| --- | --- | --- |
| Python 3.14 | Runs the optional visual indexing and search tools | Install the standard macOS build and select **Recheck** in the app. |
| macOS Vision | Recognizes common objects and scenes | Included with macOS. Choose it in **Models & Runtimes** after enabling Visual Search. |
| SigLIP 2 Base | Matches text descriptions to video frames, including Chinese queries | Download about 365 MiB in **Models & Runtimes**, or import a compatible offline package. |
| Inference runtime | Runs SigLIP 2 locally using ONNX Runtime, NumPy, Pillow, SentencePiece, Protobuf, FlatBuffers, and Packaging | Download about 29 MiB or import separately in **Models & Runtimes**. |
| FFmpeg and ffprobe | Provide still-frame browsing for some formats the system player cannot open, such as some MKV and WebM files | Install locally if needed. Check their status in **Models & Runtimes**. |

**Models & Runtimes** also accepts a compatible custom SigLIP 2 224 model with `image.onnx`, `text.onnx`, and `tokenizer.model`. After import, select the model and build its visual index. [Python for macOS](https://www.python.org/downloads/macos/) · [SigLIP 2 model card](https://huggingface.co/google/siglip2-base-patch16-224)

<img src="website/assets/models-runtimes-en.webp" width="760" alt="Models and Runtimes showing Python status, the Visual Search switch, and model choices">

## Build from source

Clone the `main` branch or check out the tag for a current release to build the macOS app. See the [build, packaging and test guide](docs/BUILDING.md). The `v0.3.95` tag records the first binary release. The open-source application is available on [`main`](https://github.com/ixiehao/VideoLocator/tree/main).

## Where your data stays

Frame analysis, search, and tagging run on your Mac. Update checks contact GitHub, and optional component downloads contact their distribution providers. Screenshots above use synthetic footage in an isolated library.

The portable SQLite catalog, visual index, tags, and cover timestamps stay with the library. When moving a library, keep `VideoLocator.catalog.sqlite3` and any `VideoLocator.sqlite3` files alongside the videos. Tagging and indexing preserve the original video files.

Icons by Tabler Icons, licensed under MIT. [Tabler Icons](https://github.com/tabler/tabler-icons/tree/v3.57.0)

See the [maintainer documentation](docs/README.md) for testing, packaging, and publishing.

## License

Video Locator is free and open source under the [MIT License](LICENSE). Third-party components retain their own licenses. [Third-party components](docs/BUILDING.md#third-party-components)
