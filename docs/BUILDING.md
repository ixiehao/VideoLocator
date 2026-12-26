# Build Video Locator for macOS

Video Locator uses Swift, SQLite and AVFoundation for its library, manual tags and native playback. The Python tools in `Index/` support optional visual search. The app is available under the [MIT License](../LICENSE).

## Build the app

Use an Apple Silicon or Intel Mac with Xcode 26.3 or later and the macOS SDK. The app targets macOS 14 or later. Build natively on the target architecture. Optional visual search requires Apple Silicon.

```sh
git clone https://github.com/ixiehao/VideoLocator.git
cd VideoLocator
sh build-app.sh
```

The build creates and ad-hoc signs `dist/Video Locator.app`. Open that app to use the library, preview and manual tagging. Run `VIDELOCATOR_RELEASE_REPOSITORY=ixiehao/VideoLocator sh build-app.sh` to configure the official GitHub update source.

The buildable source is on the default branch. The `v0.3.95` tag predates source publication and contains the release README. The original installer is the DMG attached to that release.

### Preview player: NextFramePlayerKit

Native previews run on [NextFramePlayerKit](https://github.com/ixiehao/NextFramePlayer), pinned to the public `Kit-v0.2.2` revision in `Package.swift` and locked in `Package.resolved`. The first build resolves the package from GitHub; no separate checkout is needed.

```sh
swift package resolve
sh build-app.sh
```

Set `VIDEOLOCATOR_NEXTFRAMEPLAYER_PATH` to an absolute Kit checkout only while changing the Kit itself; the dependency then resolves locally instead of from GitHub. To package that development build, also set `VIDEOLOCATOR_ALLOW_DEVELOPMENT_KIT=1`. The resulting app uses the version suffix `-dev`.

One Kit session is shared by the compact and expanded previews. The existing library, search, index verification, draft and mark submission still own their original data, and the timeline, 12/24/48 quick browse and marked thumbnails remain available. The embedded filmstrip adds full/local time ranges, true-frame thumbnail seeks, hover previews and filtering of visible marks. A media file the session cannot open falls back to the original native and compatible-still paths. Marking checks the current source, confirmed transport and original database preconditions; no new database schema or bridge connection is needed. `build-app.sh` bundles the Kit resources plus the Kit and vendored MediaPlayback MIT licenses; the frozen Kit source supplies the MIT license.


## Package a DMG

Python 3.14 is used here as a build tool. Install the pinned packaging tools, then build and verify the disk image.

```sh
python3.14 -m venv .build/dmg-tools
.build/dmg-tools/bin/python3 -m pip install -r Resources/Installer/requirements.txt
sh build-app.sh
sh package-trial.sh
```

The architecture-specific DMG and its `.sha256` file are written under `dist/`. The [macOS workflow](../.github/workflows/macos.yml) verifies both architectures. On the default branch it also records the verified release files. The packaging script mounts the image to verify the Finder layout and the app signature. `PACKAGING_PYTHON` can point to a separate interpreter with the same packaging tools installed.

## Run tests

```sh
swift test --disable-sandbox
PYTHONPATH="$PWD/Index" python3.14 -B -m unittest discover -s Index/tests
python3 .github/scripts/check-website.py
```

Use synthetic or licensed media for playback tests. FFmpeg and these environment variables enable media-dependent tests. See the [Swift tests](../Tests/VideoLibraryTests) for the fixture expectations.

The `MediaPlayback` Swift target supplies wheel and trackpad input, timecode formatting, and native seeking. NextFramePlayerKit handles native preview seeking, while Video Locator handles compatible still-frame seeking. To check input routing, scroll over the video in both preview sizes, then scroll over **Quick Browse** and a marked thumbnail strip. Check that Option reduces the seek distance and that the thumbnail strips still scroll horizontally.

| Variable | Fixture |
| --- | --- |
| `VL_SCRUB_TEST_VIDEO` | H.264 MP4 of at least 20 seconds |
| `VL_COVER_TEST_VIDEO` | MP4 with distinct colors across its timeline |
| `VL_COMPATIBLE_SCRUB_TEST_VIDEO` | 24 fps WebM with distinct final frames |
| `VL_RELIABILITY_FIXTURES` | Folder with `02-h264.mkv`, `03-vp9.webm`, `transport.mkv` and `audio-tail.webm` |
| `VL_LONG_PREVIEW_FIXTURES` | Folder with `long-h264.mp4`, `long-h264.mkv` and `long-vp9.webm` |

The optional inference dependencies can be configured under **Models & Runtimes**. If validating the Python tests against that installed runtime, include its dependency directory alongside `Index` in `PYTHONPATH`. See [index and component documentation](../Index/README.md).

## Third-party components

- The shared MediaPlayback module uses the MIT License. [Included license](../Vendor/MediaPlayback/LICENSE)
- Tabler Icons Outline v3.57.0 uses the MIT License. [Included license](../Resources/Tabler/LICENSE.txt)
- The optional SigLIP 2 and Qwen model weights and inference dependencies are installed separately. Their sources and individual licenses are documented in the [visual search notice](../Resources/SemanticModel/NOTICE.md) and [action search notice](../Resources/ActionModel/NOTICE.md).
- FFmpeg and ffprobe are optional external executables. Installed runtime components retain their upstream license files.
