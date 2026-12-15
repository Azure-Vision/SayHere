# dmgbuild 的设置：DMG 打开后的安装窗口（底图、图标位置、窗口大小）。由 make_dmg.py 调用（见那里为什么不直接用 dmgbuild 命令）
# 底图来自 background.html（render.sh 按语言渲染），图标中心和底图上的箭头对齐：箭头在 y=250、x 260–399
import os

app = defines["app"]  # noqa: F821 （dmgbuild 注入 -D 的值）
app_name = os.path.basename(app)

format = "UDZO"
filesystem = "HFS+"
files = [app]
symlinks = {"Applications": "/Applications"}
icon = os.path.join(app, "Contents/Resources/AppIcon.icns")  # 挂载后桌面 / 侧栏里的卷图标
background = defines["background"]  # noqa: F821  2 倍图、144 dpi，Finder 按 660×540pt 显示

window_rect = ((200, 140), (660, 532))  # 高度含标题栏（macOS 26 约 32pt），内容区 500pt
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
    # Finder 开了“显示隐藏文件”的人也会看到这两个文件：放到窗口外面
    ".background.png": (180, 900),
    ".VolumeIcon.icns": (480, 900),
}
