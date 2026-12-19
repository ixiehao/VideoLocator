"""Write and verify Finder's persisted installer layout."""

from pathlib import Path

window_rect = ((160, 120), (680, 410))
icon_size = 104
app_location = (181, 191)
applications_location = (499, 191)
applications_name = "应用程序"

if "defines" in globals():
    app = Path(defines["app"])
    format = "UDZO"
    filesystem = "HFS+"
    files = [str(app)]
    symlinks = {applications_name: "/Applications"}
    icon = str(app / "Contents/Resources/AppIcon.icns")
    background = defines["background"]
    show_toolbar = False
    show_status_bar = False
    show_sidebar = False
    show_pathbar = False
    show_tab_view = False
    default_view = "icon-view"
    icon_view_settings = {"arrange_by": None, "icon_size": icon_size, "text_size": 13}
    icon_locations = {app.name: app_location, applications_name: applications_location}
elif __name__ == "__main__":
    import os
    import struct
    import sys
    from ds_store import DSStore
    from mac_alias import Alias

    mount, app_name = Path(sys.argv[1]), sys.argv[2]
    applications = mount / applications_name
    image = mount / ".background.png"
    assert applications.is_symlink() and os.readlink(applications) == "/Applications"
    assert (mount / app_name / "Contents/Info.plist").is_file()
    with image.open("rb") as handle:
        header = handle.read(24)
    assert header[:8] == b"\x89PNG\r\n\x1a\n" and header[12:16] == b"IHDR"
    assert struct.unpack(">II", header[16:24]) == window_rect[1]
    with DSStore.open(str(mount / ".DS_Store"), "r") as store:
        assert store["."]["icvl"] == (b"type", b"icnv")
        window = store["."]["bwsp"]
        (left, top), (width, height) = window_rect
        assert window["WindowBounds"] == f"{{{{{left}, {top}}}, {{{width}, {height}}}}}"
        assert not any(window.get(key) for key in ("ShowToolbar", "ShowSidebar", "ShowStatusBar", "ShowPathbar"))
        view = store["."]["icvp"]
        assert view["backgroundType"] == 2 and view["iconSize"] == icon_size and view["arrangeBy"] == "none"
        assert store[app_name]["Iloc"] == app_location
        assert store[applications_name]["Iloc"] == applications_location
        assert not list(store.find(".", b"pBBk"))
        saved = Alias.from_bytes(view["backgroundImageAlias"])
        actual = Alias.for_file(str(image))
        assert saved.volume.creation_date == actual.volume.creation_date
        assert (saved.target.cnid, saved.target.creation_date) == (actual.target.cnid, actual.target.creation_date)
    print("Finder 安装布局已校验")
