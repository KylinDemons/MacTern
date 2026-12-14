from pathlib import Path

application = Path(defines["app"])
files = [str(application)]
symlinks = {"Applications": "/Applications"}
icon = str(application / "Contents" / "Resources" / "AppIcon.icns")
background = defines["background"]

format = "UDZO"
filesystem = "HFS+"
# The 362 pt window includes a 32 pt title bar above the 330 pt background.
window_rect = ((170, 450), (660, 362))
default_view = "icon-view"
icon_size = 96
text_size = 14
# Align the icon centers with the arrow in background.swift.
icon_locations = {application.name: (180, 204), "Applications": (480, 204)}
