# 主题

[English](README.md) · 简体中文

DiffCode 画的每一种颜色都来自主题。内置三套：DiffCode 自己的（`default.json`）、Solarized（`solarized.json`）和 Dracula（`dracula.json`，浅色一侧是 Dracula 官方的浅色版 Alucard），也可以加上你自己的。

在 **设置 ▸ 主题** 中，分别点击浅色模式和深色模式下的预览卡片。例如，浅色可以用 Solarized，深色可以用 Dracula。标有「使用中」的一组决定当前界面配色。**设置 ▸ 通用 ▸ 外观** 设为「跟随系统」后，系统切换外观时会自动使用对应的配色。切换外观和重启应用都会保留两项选择。

同一个主题文件在 Mac、Windows 和 Linux 上都能用。

## 做一个自己的主题

1. 在 **设置 ▸ 主题** 中选好浅色和深色配色，点击 **导出当前主题…**。两组所选的色板会合并为一个完整的 JSON 文件。
2. 用任意文本编辑器打开，改名字，改你想改的颜色。
3. 选 **导入主题…**，挑这个文件。DiffCode 会把它复制到主题文件夹。新主题会出现在两组的「自定义」区域，点击卡片即可为该模式启用。

再导入同名的文件会替换掉原来的副本，改过的主题就是这样更新的。也可以直接改主题文件夹里的副本（同一页面里的 **打开主题文件夹**），切回 DiffCode 时会重新读取。

| | 主题文件夹 |
|---|---|
| Mac | `~/Library/Application Support/DiffCode/Themes` |
| Windows | `%APPDATA%\DiffCode\themes` |
| Linux | `~/.config/DiffCode/themes`（或 `$XDG_CONFIG_HOME/DiffCode/themes`） |

## 格式

主题是一个 JSON 文件，可以只写一部分颜色，其余的取自 `base`。

```json
{
  "name": "Midnight",
  "base": "dracula",
  "dark": {
    "ui.accent": "#FFB86C",
    "ui.window": "#1B1C26"
  }
}
```

- `name`：设置里显示的名字。不写就用文件名。
- `base`：`default`、`solarized` 或 `dracula`，文件里没写的颜色从这里取。不写就是 DiffCode 自己的配色。
- `light` 和 `dark`：按键名给出的颜色（见下表）。可以只写一侧，另一侧用 base 的。
- 颜色写成 `#RRGGBB`，或带透明度的 `#RRGGBBAA`（`#RGB`、`#RGBA` 也行）。叠在别的颜色上面的，比如高亮、选中、悬停，一般要带点透明度。
- 可以写注释（`//` 和 `/* */`），末尾可以多一个逗号。DiffCode 不认识的键会被跳过，所以给新版本写的主题在旧版本里也能用。

文件有错时，导入会告诉你错在哪（比如“dark”中的“ui.accent”不是颜色，或者 JSON 错误的行号和列号）。

## 键名

| 键名 | 用在哪里 |
|---|---|
| `ui.window` | 窗口和代码的底色 |
| `ui.sidebar` | 放项目和文件树的侧栏 |
| `ui.panel` | 和窗口区分开的输入框和面板 |
| `ui.elevated` | 菜单、弹出框和对话框 |
| `ui.border` | 几个主要区域之间的分隔线 |
| `ui.hairline` | 细分隔线和描边 |
| `ui.text` | 文字 |
| `ui.textSecondary` | 次要文字 |
| `ui.textTertiary` | 提示、占位文字和计数 |
| `ui.accent` | 按钮、勾选框、链接和当前选项的标记 |
| `ui.onAccent` | 强调色上面的文字和图标 |
| `ui.hover` | 鼠标悬停处（一般半透明） |
| `ui.pressed` | 按住的按钮（Windows 和 Linux） |
| `ui.selection` | 选中的行（一般半透明） |
| `ui.chip` | 徽标和小按钮（一般半透明） |
| `ui.warning` | 确认对话框里的警示图标 |
| `git.added`、`git.removed` | 新增的文件，以及 +/− 行数 |
| `git.modified`、`git.deleted`、`git.renamed`、`git.untracked`、`git.conflicted` | 按改动类型显示的文件名 |
| `git.ignored` | 文件树里被 Git 忽略的文件 |
| `graph.lane1` … `graph.lane8` | 提交图的各条线 |
| `editor.text` | 代码 |
| `editor.lineNumber` | 行号 |
| `editor.gutterIcon` | 行号栏里的勾选框和按钮 |
| `editor.selection` | 选中的文字 |
| `editor.searchMatch`、`editor.searchCurrent` | 搜索结果，以及当前那一个 |
| `editor.currentLine` | 光标所在行 |
| `editor.separator` | 左右两侧之间的线 |
| `editor.rulerThumb` | 变更总览条上表示可见范围的部分 |
| `diff.modifiedLine`、`diff.modifiedWord`、`diff.modifiedMark` | 修改的行：行底色、改动的词，以及行号栏和总览条上的标记 |
| `diff.addedLine`、`diff.addedWord`、`diff.addedMark` | 新增的行，同上三项 |
| `diff.deletedLine`、`diff.deletedWord`、`diff.deletedMark` | 并排视图里删除的行 |
| `diff.removedLine`、`diff.removedWord`、`diff.removedMark` | 单栏视图里删除的行 |
| `syntax.keyword`、`syntax.string`、`syntax.comment`、`syntax.number`、`syntax.annotation`、`syntax.function`、`syntax.constant`、`syntax.tag`、`syntax.attribute` | 各类代码（tag 和 attribute 指 XML、HTML 的标签和属性） |
| `terminal.background`、`terminal.foreground`、`terminal.cursor`、`terminal.selection` | 终端 |
| `terminal.ansiBlack` … `terminal.ansiWhite`、`terminal.ansiBrightBlack` … `terminal.ansiBrightWhite` | 终端的 16 种颜色，名字和 VS Code 主题里的一样 |

## 内置的文件

这个文件夹里的文件就是内置主题，写法和 **导出当前主题…** 写出来的完全一样。Windows 和 Linux 版在编译时读取它们；Mac 版把它们放在 `Sources/Dif/UI/BuiltinThemeFiles.swift` 里，这个文件由 `Scripts/embed-themes.sh` 从它们生成。改过之后要运行这个脚本，否则测试不通过。

Dracula 的配色依照 [Dracula Theme](https://draculatheme.com) 的规范。
