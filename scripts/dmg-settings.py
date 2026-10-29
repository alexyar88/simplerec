"""Finder layout, written without automating Finder so it also works in CI."""
from pathlib import Path

application = Path(defines["app"])
format = "UDZO"
filesystem = "HFS+"
files = [str(application)]
symlinks = {"Applications": "/Applications"}
icon = str(application / "Contents/Resources/SimpleRec.icns")
background = defines["background"]
window_rect = ((160, 160), (660, 420))
default_view = "icon-view"
show_status_bar = False
show_tab_view = False
show_toolbar = False
show_pathbar = False
show_sidebar = False
show_icon_preview = False
include_icon_view_settings = True
include_list_view_settings = False
arrange_by = None
icon_size = 112
text_size = 15
label_pos = "bottom"
icon_locations = {"SimpleRec.app": (180, 220), "Applications": (480, 220)}
