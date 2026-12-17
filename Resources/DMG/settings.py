# dmgbuild settings: the install window shown when the DMG opens (background, icon positions, window size). Called by make_dmg.py
# (see there why the dmgbuild command isn't used directly)
# The background comes from background.html (rendered per language by render.sh); the icon centers line up with the arrow on it: y=250, x 260–399
import os

app = defines["app"]  # noqa: F821 (values dmgbuild injects with -D)
app_name = os.path.basename(app)

format = "UDZO"
filesystem = "HFS+"
files = [app]
symlinks = {"Applications": "/Applications"}
icon = os.path.join(app, "Contents/Resources/AppIcon.icns")  # the volume icon on the desktop / in the sidebar once mounted
background = defines["background"]  # noqa: F821  2x image, 144 dpi; Finder shows it at 660×540pt

window_rect = ((200, 140), (660, 532))  # height includes the title bar (about 32pt on macOS 26); content area 500pt
default_view = "icon-view"
show_status_bar = False
show_tab_view = False
show_toolbar = False
show_pathbar = False
show_sidebar = False
icon_size = 112
text_size = 13
arrange_by = None
hide_extensions = [app_name]
icon_locations = {
    app_name: (180, 250),
    "Applications": (480, 250),
    # People who have Finder show hidden files would see these two files too: move them outside the window
    ".background.png": (180, 900),
    ".VolumeIcon.icns": (480, 900),
}
