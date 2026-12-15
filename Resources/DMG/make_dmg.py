# 生成带安装引导底图的 DMG：python make_dmg.py <Say Here.app> <底图.png> <输出.dmg> [卷名]
# 用 dmgbuild（build.sh 会装进 build/.dmgvenv），但不写它的 pBBk 书签：
# 实测 macOS 26 的 Finder 遇到 dmgbuild 写的 pBBk 就不显示底图，只留旧式别名 backgroundImageAlias 就正常（Wispr Flow 的安装包也只有别名）。
# 注意卷名：挂载时如果已经有同名的卷，新卷会变成“Say Here 1”，别名对不上，底图也不显示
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
