# Makes the DMG with the install-guide background: python make_dmg.py <Say Here.app> <background.png> <output.dmg> [volume name]
# Uses dmgbuild (build.sh installs it into build/.dmgvenv) but doesn't write its pBBk bookmark:
# measured on macOS 26, Finder shows no background when it meets the pBBk dmgbuild writes; keeping only the old-style alias backgroundImageAlias works
# (Wispr Flow's installer has only the alias too).
# Mind the volume name: if a volume with the same name is already mounted, the new one becomes "Say Here 1", the alias no longer matches and there's no background
import os
import sys

import dmgbuild.core as core


class _NoBookmark:
    @staticmethod
    def for_file(path):
        return None


core.Bookmark = _NoBookmark

app, background, out = sys.argv[1:4]
volume = sys.argv[4] if len(sys.argv) > 4 else "Say Here"
settings = os.path.join(os.path.dirname(os.path.abspath(__file__)), "settings.py")
core.build_dmg(out, volume, settings, defines={"app": app, "background": os.path.abspath(background)})
