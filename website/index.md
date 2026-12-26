# Video Locator

> A personal video library for Mac: tag moments in your own footage or use optional scene recognition to find a shot you remember, then open a result at its timestamp in the original video. Files and indexes stay on your Mac.

<https://ixiehao.github.io/VideoLocator/>

## Features

- **Tag it as you watch.** Add your own labels to individual frames.
- **Go straight to the moment.** Pick a search result to open its timestamp.
- **Keep it local.** Tags and indexes travel with your library folder.

## Tag your own moments

Browse the whole video or a 10- or 30-second filmstrip. Click a frame or tag marker to jump there, filter markers by label, and keep your place when enlarging the preview.

- **Tag:** save a label at the current frame.
- **Find:** search your tags or filter the video list.
- **Return:** open the mark at its original timestamp.

## Find a scene you have not tagged yet

On Apple Silicon, optional visual search recognizes content in indexed frames. With macOS Vision you can look for common scenes and objects. With SigLIP 2, describe a scene in English or Chinese (for example, `snow-covered mountains`) and jump to a matching moment.

### Models and requirements

- Lightweight mode works without Python.
- Visual search requires Python 3.14 and a visual index for the selected model.
- On Apple Silicon, install SigLIP 2 and its inference runtime for text-to-frame search.

## Download

- [Download for Mac](https://github.com/ixiehao/VideoLocator/releases/latest)
- Apple Silicon and Intel · macOS 14 or later
- Choose the DMG for your Mac on the release page and drag the app to Applications. The app is ad-hoc signed and has not been notarized by Apple.

## Related

- [ShotMap](https://ixiehao.github.io/ShotMap/) collects the frames you choose into one contact sheet per video.

## Source

- [GitHub repository](https://github.com/ixiehao/VideoLocator)
- [Setup guide](https://github.com/ixiehao/VideoLocator#search-inside-videos-with-a-model)
