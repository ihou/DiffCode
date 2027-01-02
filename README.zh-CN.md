<p align="center">
  <img src="docs/images/icon.png" width="128" height="128" alt="DiffCode 图标">
</p>

<h1 align="center">DiffCode</h1>

<p align="center">
  <b>像 IDE 一样好用的 Git diff，不用打开 IDE。</b><br>
  一个轻量的原生应用（Mac、Windows 和 Linux）：看清改了什么——你自己的、同事的，或者 coding agent 的——只提交你想提交的。
</p>

<p align="center">
  <a href="LICENSE"><img alt="License: GPL v3" src="https://img.shields.io/badge/license-GPLv3-blue.svg"></a>
  <img alt="macOS 14 及以上" src="https://img.shields.io/badge/macOS-14%2B-lightgrey.svg">
  <img alt="Windows 10 及以上" src="https://img.shields.io/badge/Windows-10%2B-lightgrey.svg">
  <img alt="Swift" src="https://img.shields.io/badge/Swift-AppKit-orange.svg">
  <img alt="Rust" src="https://img.shields.io/badge/Rust-Win32-orange.svg">
</p>

<p align="center">
  <a href="https://ihou.github.io/DiffCode/zh/"><b>官网</b></a> · 下载 <a href="https://github.com/ihou/DiffCode/releases/latest/download/DiffCode.pkg"><b>Mac 版</b></a> / <a href="https://github.com/ihou/DiffCode/releases/latest/download/DiffCode-Intel.pkg"><b>Intel Mac 版</b></a> / <a href="https://github.com/ihou/DiffCode/releases/latest/download/DiffCode-Setup-x64.exe"><b>Windows 版</b></a>（5–6 MB）<br>
  <a href="README.md">English</a> · 简体中文
</p>

![DiffCode 的并排 diff：一个 Kotlin 文件，其中一行不参与这次提交](docs/images/chinese.png)

AI 写的代码越来越多，同事也在不停地推提交，每天花在看 diff 上的时间越来越长。IDE 当然能把改动看得很清楚，可它同时带着代码补全、编译、索引和一堆插件：打开要等，还要占掉几个 GB 内存，就为了看一眼改了什么。DiffCode 只留下看改动需要的核心功能：清楚的并排 diff、Git 树和历史、精确到行的提交，再加一个给 agent 用的终端。原生应用，平时只占 **30–50 MB 内存**。

- **平时只读。** 刷新、diff、搜索都不写仓库，也不占 `index.lock`，可以和 IDE、命令行、agent 同时开着。
- **大文件也快。** 3 万行、800 多处变更的 diff 约 40 ms 打开，滚动一帧的开销远低于刷新间隔。
- **为 agent 时代设计。** 在内置终端里跑 Claude Code、Codex 或任何命令行 agent，它改的东西实时出现在上方的 diff 里。哪行不对直接改，哪处不要单独回滚，满意的部分才提交。

## 功能

**好读的 diff**
- 并排 diff，配色清楚（蓝 = 修改，绿 = 新增，灰 = 删除），曲线连接带、词级高亮、变更总览条；拖动两栏之间的连接带可以让任一边更宽，双击回到正中；`⌥⌘V` 切换为单栏视图。
- `F7` / `⇧F7` 在改动之间跳转，到文件末尾自动进入下一个文件。
- diff 顶栏的「折叠未变更的行」把改动之间没变的代码收成一行「⋯ 128 行未变更」，每处改动前后各留 3 行，点一下展开；留几行在设置里改。
- 工作区那一侧可以直接打字：停手约 1 秒自动保存，编码和换行符逐字节保持原样；agent 同时在改这个文件也不会被悄悄覆盖。
- 语法高亮覆盖 Kotlin、Java、Swift、JS/TS、Python、Go、Rust、C/C++、C#、Dart、Groovy、XML、JSON、YAML、Markdown 等；图片对比、忽略空白、文件内查找。

**Markdown：看到的样子，就是写的地方**
- `.md` 文件打开就是渲染好的页面，直接在页面上写：标题、列表、点一下就能勾选的任务、引用、表格（直接在格子里改）、脚注、仓库里的图片，代码块用和 diff 同一套语法高亮。`**`、`#`、链接地址这些标记只在光标进去时显示，离开就收起。
- 公式和图也直接画出来：`$…$`、`$$…$$` 或 `math` 代码块里的 TeX 公式（分数、根号、求和、矩阵、带编号的公式），以及 Mermaid 的流程图、时序图、类图、状态图、ER 图、饼图和甘特图。光标放进去，上方显示源码，下方的图随着输入实时更新。
- 它还是那个文件，和别的文件一样改：磁盘上就是你打的字，一个字不多改，不会被重新排版；停手约 1 秒自动保存，agent 同时在改也不会被悄悄覆盖。回车延续列表、引用和任务，`⇥` / `⇧⇥` 调整列表层级，`⌘B` / `⌘I` 加粗和斜体，选中文字再粘贴网址就成了链接；`⌘` 点击链接，网址用浏览器打开，仓库里的文件直接在 DiffCode 里打开。截图后直接粘贴，图片存进文件旁边的 `assets/` 并插入链接。
- `⇧⌘M` 或顶栏的三个按钮在「渲染」「源码与渲染并排」「源码」之间切换。有改动的文件照旧先打开 diff；切到渲染后，新增和修改的地方在页面左边用 diff 的颜色标出来——agent 在终端里改 README 时，你看着页面跟着变。`⌘F12` 列出全部标题、一键跳转；「文件」菜单里的「导出为 HTML…」「导出为 PDF…」导出一份独立的文件，公式和图都在里面。
- 页面背后没有浏览器引擎，也不联网：徽章按它的地址直接画出来，网络图片先只显示名称，在设置里允许后才加载。

**精确到行的提交**
- 勾选文件、写提交说明、`⌘↩`。在 diff 里取消勾选某几处改动，或者选中几行右键「不提交选中的行」，就只提交其余部分，没提交的留在工作区。
- 习惯用 git 的暂存区？把「设置 → 提交的内容」选成「暂存区」：列表分成「已暂存」和「未暂存」，勾选就是 `git add`（取消勾选就移出暂存区），diff 里的勾选框可以暂存单处改动或选中的几行，「提交」提交的正是暂存区里的内容——和命令行用的是同一个暂存区。每一步都能 `⌘Z` 撤销。
- 分支领先或落后于上游时，「本地变更」列表顶部直接写出来（`↑2 待推送  ↓1 待拉取`，以上次获取为准），旁边就是「拉取」和「推送」按钮。
- 修改上次提交（Amend）、撤销刚才的提交、`⌥⌘K` 提交并推送；Git 钩子照常运行，失败时显示原始输出。
- 让你自己的 AI 工具写提交说明：点「提交」旁边的 ✨，把这次要提交的内容交给它（改动大时先在本机做成摘要），它的回答填进说明框。提交的右键菜单里「用 … 审查」打开一个终端，让同一个工具审查这次提交。任何从标准输入读提示词、输出回答的命令都行——`claude -p`、`codex exec -`、`dsh headless -`（DeepSeek）、`gemini`、`llm`，在「设置」里选。也可以填一个兼容 OpenAI 接口的服务（DeepSeek、Kimi、通义千问、OpenRouter、本机的 Ollama 等）的地址、模型和密钥来写说明：只有点 ✨ 时才把这次要提交的内容发过去，密钥存在钥匙串、Windows 凭据管理器或 Linux 的密钥环里，不写进设置文件。说明的格式可以跟随仓库最近的提交、用 Conventional Commits，或按你自己写的要求。
- 回滚整个文件或单处改动、把新文件移到废纸篓，都能 `⌘Z` 撤销。

**所有仓库在一个窗口里**
- 侧边栏列出所有项目，带分支、领先 / 落后数和变更数；把文件夹拖进来，或者 `dif ~/work/app ~/work/lib`。包含多个仓库的文件夹会作为一个分组留在列表里，组里的改动数合在一起显示。点分组可以在一个列表里看到所有仓库的改动，按仓库分开：看 diff、回滚，写一条提交说明就能提交到各个仓库（每个仓库各一个提交）。点左边的箭头收起。其他项目可以自己建分组、起名字（右键「移到新分组…」），拖进拖出。拖动项目可以调整顺序，不常打开的拖到「不常用」分隔线下面，可以整个收起来。也可以在设置里把「项目显示在」改成「顶部标签」：每个项目或分组是窗口顶部的一个标签，带改动数、领先 / 落后数和关闭按钮；和 Chrome 一样用 `⌥⌘→` / `⌥⌘←`（Windows / Linux 上是 `Ctrl+PgDn` / `Ctrl+PgUp`）切换标签。
- 仓库很大、只在其中一个文件夹里工作：直接添加这个文件夹，或者右键它选「只看这个文件夹」，文件树、改动、历史和提交就都只算这个文件夹；别处的改动在列表下面写着数量，点一下就能看到。
- 另一台电脑上的仓库：右键项目列表上方的 **+**（或运行「通过 SSH 添加仓库…」），输入 `me@server:/srv/app`（Windows 电脑写成 `me@pc:D:/code/app`，那边装好 Git for Windows 即可；填一个装着几个仓库的文件夹会把它们都加进来）。DiffCode 用你自己的 `ssh`、密钥、agent 和 `~/.ssh/config` 登录（不保存密码），在那台电脑上运行 git：改动、diff、文件树、提交历史和分支都和本地仓库一样，提交、拉取、推送也照常；终端直接打开那个文件夹里的 shell。在 diff 里编辑、回滚文件和单处改动、删除新文件、「添加到 .gitignore」也都可以用，都能用 Ctrl+Z / ⌘Z 撤销；保存前会确认文件没被别人改过，不会覆盖那边刚改的内容。
- 跨项目搜索：随处搜索（`⇧⇧`）、驼峰模糊匹配的查找文件（`⇧⌘O`，`cvm` → `CartViewModel.kt`，也可以粘贴路径或输入文件夹名）、基于 `git grep` 的在文件中查找（`⇧⌘F`，带预览）。
- 为窄栏设计的文件树（放在侧边栏里，或者作为「变更」旁边的标签；也能列出被 Git 忽略的文件，比如 `.env`，用单独的颜色显示，照样能改；未跟踪的文件或文件夹右键就能添加到 `.gitignore` 或 `.git/info/exclude`，已跟踪的也能一步停止跟踪并加进 `.gitignore`；文件和文件夹可以重命名、拖到别的文件夹里移动、删除，已提交的文件用 `git mv`，都能撤销）、每个项目自己的终端（放在 diff 下方、横跨整个窗口底部，或在右边单独占一整栏）；`⌥⌘T` 把当前文件路径（连同选中的行号）输入终端，直接指给 agent 看。
- 终端标签可以左右、上下随意分屏；常用的命令可以存成脚本，给所有项目用或只给一个项目用，右键项目「运行脚本」点一下就跑。打开脚本文件时，第一行旁边有 ▶，点一下就运行它。还可以打开「终端通知」（「设置 → 工具」，默认关）：不在眼前的终端里，跑得久的命令结束了，或者 agent 停下来等你，就发一条系统通知。
- 窗口布局自己挑：七种布局——终端在 diff 下方、横跨底部或单独占右边一栏，变更列表在 diff 右边或上方，全部收进左边一栏，或者为超宽屏把五块排成一排。顶栏右端的布局按钮里，侧边栏、变更、diff、终端、Git 树每块都有自己的开关；⌥ 单击只看那一块，`⇧⌘F12` 只看 diff。

**分支和历史，需要时都在**
- 点分支名打开 Git 树，想一直看着就把它固定在「变更」和 diff 上方，点一个提交，下面就是它改动的文件和 diff：左边分支、标签、远程（名字带 `/` 的按路径收进文件夹，右键或空格加星标收藏的排在前面），中间提交图（可以按提交信息、作者、哈希筛选），右边是选中提交的说明、包含它的分支和改动的文件；还没推送的提交和分支带 ↑ 标记，托管在 github.com 的仓库显示作者的 GitHub 头像。检出、新建、合并、变基、重命名、推送、删除分支，打开 GitHub、GitLab 或 Bitbucket 上创建拉取请求的网页；新建、推送、删除标签；获取、拉取、推送。双击分支就检出；提交上的分支、标签标签有自己的右键菜单，本地分支和远程上的同名分支在同一个提交时合成一个标签（`main │ origin`）。强制推送用 `--force-with-lease`，main / master 不提供。
- Git 菜单「管理远程仓库…」列出仓库从哪里获取、推送到哪里，可以添加、改名、修改地址或移除远程仓库，HTTPS 和 SSH 地址一键互换；在分组上打开就一次列出组里的每个仓库，通过 SSH 添加的仓库也能用。每次修改都能用提示里的「撤销」恢复，撤销移除时，它的远程分支和原来跟踪它的分支的跟踪关系也一起回来。
- 在任意提交上拣选（Cherry-pick）、还原（Revert）、重置（Reset）、合并、变基到这里或丢弃提交，做完都能撤销。「导出压缩包…」把某个提交、分支或标签的文件存成 .zip 或 .tar.gz。
- 合并冲突有横幅（继续 / 跳过 / 中止）。冲突文件分三栏打开：左边 HEAD，右边合并进来的版本，中间是可以直接编辑的合并结果；每处冲突用两侧的箭头采用一侧或两侧，`F7` 跳到下一处还没处理的，每一步都能撤销。也可以切成两栏，每处冲突上有「保留 HEAD」「采用传入」「两者都要」。
- 子模块换了提交时，diff 里写着换之前和换之后的提交号，也能一步回滚到当前仓库记录的那次提交，不会丢掉里面没提交的改动。
- Stash 列表、逐行追溯（Blame，悬停看提交详情）、文件和选中几行的历史，以及「与分支比较」：一次看完 agent 自分叉以来的全部改动，已提交的和没提交的都在；两边各自独有的提交点一下就能列出来。任意两个分支或提交也能直接比较，不用检出。
- 在用过 Codex 的项目里，右键文件选「Codex 修改记录」：列出 Codex 每一轮对话对这个文件改了什么，连同那一轮的提问，内容来自 Codex 存在本机的记录。其他项目的菜单不变。

**其他**
- 深色 / 浅色 / 跟随系统，在**设置 ▸ 主题**中可为浅色和深色分别选择配色，有 DiffCode 默认、Solarized、Dracula，也可以用[自己的主题](themes/README.zh-CN.md)：导出一份，改好颜色再导入；界面语言 跟随系统 / English / 简体中文；代码和终端的字体可以自选（比如提示符画图标用的 Nerd Font），代码、界面、终端字号分别可调。
- 所有操作都有快捷键，应用内按 `⌘/`（Windows 上是 `Ctrl+/`）查看全部，点一行就能改成自己的，也能导入导出。

## 截图

| | |
|---|---|
| ![README 渲染成页面，光标所在的粗体词显示出两边的星号](docs/images/markdown.png) | ![Markdown 文件左边是源码，右边是渲染好的页面](docs/images/markdown-split.png) |
| **Markdown**——直接在渲染好的页面上写，标记只在光标处显示 | **页面和源码并排**——两边一起滚动 |
| ![Git 树下拉框：分支、标签和提交图](docs/images/git-graph.png) | ![三栏解决合并冲突：左边 HEAD，中间可编辑的结果，右边传入的分支](docs/images/merge-conflict.png) |
| **Git 树**——分支、标签和提交图在下拉框里，不额外占一栏 | **合并冲突**——三栏对照，中间的结果可以直接编辑 |
| ![内置终端运行脚本，上方的 diff 随之更新](docs/images/terminal.png) | ![在文件中查找：结果列表和预览](docs/images/find-in-files.png) |
| **内置终端**——脚本或 agent 一改文件，diff 立刻更新 | **在文件中查找**——`git grep`，可以跨所有项目 |
| ![浅色主题、单栏 diff](docs/images/light-unified.png) | ![英文界面的并排 diff](docs/images/hero.png) |
| **浅色主题、单栏视图** | **English**——跟随系统，或在设置里选 |

截图里的仓库都是为演示虚构的。

## 安装

### Mac

**[下载 DiffCode](https://github.com/ihou/DiffCode/releases/latest/download/DiffCode.pkg)**（经过 Apple 签名和公证，会自动更新），打开安装包按提示安装即可。官网：[ihou.github.io/DiffCode](https://ihou.github.io/DiffCode/zh/)。

也可以用 [Homebrew](https://brew.sh/zh-cn/) 安装，Apple Silicon 和 Intel 的 Mac 都是这一条，还会顺便链接好 `dif` 和 `diffcode` 命令：

```bash
brew install --cask diffcode
```

需要 macOS 14 Sonoma 及以上。上面的安装包适用于 Apple Silicon 的 Mac；Intel 处理器的 Mac 请改下 [`DiffCode-Intel.pkg`](https://github.com/ihou/DiffCode/releases/latest/download/DiffCode-Intel.pkg)（苹果菜单 →「关于本机」可以看到是哪种）。想在终端里打开仓库，先链接一次 `dif` 命令：

```bash
sudo ln -sf /Applications/DiffCode.app/Contents/Resources/dif /usr/local/bin/dif
dif                     # 打开当前目录所在的仓库
dif ~/work/app ~/work/lib
```

`dif` 会把仓库加进项目列表。想让一个文件夹单独开一个窗口（只显示它里面的仓库，不动项目列表），可以在访达里右键这个文件夹，选「服务 → 在 DiffCode 中打开」；也可以在「设置 → 命令行」里安装 `diffcode` 命令：

```bash
diffcode                # 打开当前所在的文件夹
diffcode ~/work/app     # 同一个仓库再次打开，会切回它已有的窗口
diffcode a.conf b.conf  # 比较两个文件，或两个文件夹；文件也可以是 server:/etc/app.conf
```

在访达里右键文本或代码文件，「打开方式」里有 DiffCode。文件在单独的窗口里打开，拖进 DiffCode 的文件、`diffcode 文件名` 也一样：Markdown 显示排好版的样子，可以直接编辑；别的程序改了这个文件，窗口里马上更新。文件在某个仓库里时，点「在项目中查看」，就到主窗口看它的改动和历史。选中两个文件一起打开，就比较这两个文件。

### Windows

**[下载安装包](https://github.com/ihou/DiffCode/releases/latest/download/DiffCode-Setup-x64.exe)** 并运行。安装到当前账户，不需要管理员权限，并且会自己更新：有新版本时点「更新」，下载后按发布页的校验和核对，然后 DiffCode 关闭、安装、重新打开。不想用安装包，也可以解压 [`DiffCode-windows-x64.zip`](https://github.com/ihou/DiffCode/releases/latest/download/DiffCode-windows-x64.zip) 直接运行 `DiffCode.exe`（这样运行的只提示新版本，不会自己更新）。需要 64 位 Windows 10（1809）或 Windows 11，以及 [Git for Windows](https://git-scm.com/download/win)。

安装包没有做代码签名（证书每年都要花钱），所以第一次运行时 SmartScreen 可能提示「Windows 已保护你的电脑」，点「更多信息 → 仍要运行」即可。校验和在[发布页](https://github.com/ihou/DiffCode/releases/latest)的 `SHA256SUMS-windows.txt` 里，每个版本都由 GitHub Actions 从打了标签的源码构建。

Windows 版是用 Rust 写的原生 Win32 应用，代码在 [`windows/`](windows/PORTING.md)。功能和 Mac 版一致；快捷键沿用 IDE 的 Windows 键位（Mac 上的 `⌘` 换成 `Ctrl`），按 `Ctrl+/` 查看全部。内置终端运行 PowerShell 或 cmd。

用安装包安装后，在资源管理器的地址栏里输入 `DiffCode`，会把正在看的文件夹在单独的窗口里打开：只显示它里面的仓库，不动项目列表；同一个仓库再次打开，会切回它已有的窗口。右键文本或代码文件，「打开方式」里有 DiffCode，也在单独的窗口里打开，拖进 DiffCode 的文件也一样。安装时还可以选择在文件夹的右键菜单里加上「在 DiffCode 中打开」（Windows 11 在「显示更多选项」里），以及把 DiffCode 加入 `PATH`，之后在终端里可以用 `DiffCode [文件夹]`，或者用 `DiffCode a.conf b.conf` 比较两个文件或两个文件夹；在终端里不带文件夹运行时，打开终端当前所在的文件夹（在用户主目录下则打开主窗口）。

### Linux

从[发布页](https://github.com/ihou/DiffCode/releases/latest)下载 `DiffCode-linux-x86_64.tar.gz`（64 位 Arm 用 `DiffCode-linux-aarch64.tar.gz`），然后：

```bash
tar -xzf DiffCode-linux-x86_64.tar.gz
DiffCode/install.sh        # 装到当前用户，不需要 root：~/.local/bin 和应用菜单
```

需要带 GTK 3、glibc 2.35 及以上的桌面（Ubuntu 22.04、Debian 12、Fedora 36 或更新），X11 和 Wayland 都可以，另外需要 Git。`install.sh --uninstall` 可以卸载。配置在 `~/.config/DiffCode`，内置终端运行你的登录 shell，快捷键里 Mac 的 `⌘` 换成 `Ctrl`。有新版本时点「更新」，下载并核对后装到 DiffCode 所在的位置（装在 `~/.local/bin` 的通过新版的 `install.sh`），重启 DiffCode 后生效；装在你没有写权限的文件夹里时，改为提供下载。校验和在 `SHA256SUMS-linux.txt` 里。

在终端里运行 `DiffCode [文件夹]`，或者在文件管理器里对文件夹选「打开方式 → DiffCode」，会把这个文件夹在单独的窗口里打开：只显示它里面的仓库，不动项目列表；同一个仓库再次打开，会切回它已有的窗口。对文本或代码文件选它，这个文件也在单独的窗口里打开；选中两个文件一起打开，就比较它们。不带文件夹时打开终端当前所在的文件夹（在用户主目录下则打开主窗口）。`DiffCode a.conf b.conf` 比较两个文件，或两个文件夹。

自己构建：需要 Rust 1.87 及以上、pkg-config 和 GTK 3 开发头文件（Debian/Ubuntu 上：`sudo apt install build-essential pkg-config libgtk-3-dev`），然后在 [`windows/`](windows/PORTING.md) 里运行 `cargo build --release -p diffcode`。

### 从源码构建

大约几分钟：

```bash
git clone https://github.com/ihou/DiffCode.git
cd DiffCode
Scripts/build-app.sh --install   # 构建 DiffCode.app，复制到 /Applications，并链接 dif 命令
```

需要：

- Swift 工具链：Xcode，或者只装命令行工具（`xcode-select --install`）。已在 Swift 6.4 上测试。
- `git`（命令行工具里自带）。

源码构建的应用只给本机签名（ad-hoc），不检查更新。`/usr/local/bin` 不可写时，脚本会打印链接 `dif` 命令要用的 `sudo ln` 命令。

## 隐私与安全

- 没有账号、没有遥测、没有统计。只有你获取、拉取、推送时（通过你自己的 `git`、凭据助手和 SSH agent），连接通过 SSH 添加的仓库所在的电脑时（通过你自己的 `ssh`），以及下载版检查更新、你设置了 AI 接口并点 ✨ 写提交说明时才会联网。
- 所有会写入的操作——编辑、回滚、提交、检出、改写历史——都由你主动触发；危险的操作先确认，做完能撤销。
- 内置终端运行的是你的登录 shell（Windows 上是 PowerShell 或 cmd），权限和你在 Terminal.app 里一样；在里面启动的程序（包括 coding agent）能做你的账号能做的一切。

## 文档

- [使用说明](docs/GUIDE.zh-CN.md)：每个功能的细节、全部快捷键、实测数据和代码结构。
- [Windows / Linux 移植](windows/PORTING.md)：这两个版本怎么构建、测试和发布。
- 发布渠道的构建：[`release/macos`](release/macos/README.md)（公证版，Sparkle 自动更新）和 [`release/appstore`](release/appstore/README.md)（沙盒化的 App Store 版，未上架）。

## 参与

欢迎反馈问题、提建议和提交 PR，见 [CONTRIBUTING.md](CONTRIBUTING.md)。提交改动前请先跑 `swift test`（Windows 版在 `windows/` 里跑 `cargo test --workspace`），测试会在真实的临时仓库上端到端运行。安全问题请按 [SECURITY.md](SECURITY.md) 私下报告。

## 许可证

DiffCode 是自由软件，采用 [GNU 通用公共许可证 v3.0](LICENSE)。Copyright © 2026 the DiffCode authors.

终端用的是 [SwiftTerm](https://github.com/migueldeicaza/SwiftTerm)，下载版的自动更新用的是 [Sparkle](https://sparkle-project.org)，二者都是 MIT 许可证；还用到 [Zstandard](https://github.com/facebook/zstd) 的解压部分（BSD 许可证）。许可声明都随应用分发（「关于 DiffCode」）。Windows 版用到 [alacritty_terminal](https://github.com/alacritty/alacritty)、[windows-rs](https://github.com/microsoft/windows-rs) 等 Rust 库，程序旁的 `THIRD-PARTY-NOTICES.txt` 列出全部组件及其许可证。

GPL 授权的是代码，不包括 DiffCode 这个名字和图标。如果你分发修改后的版本，请换一个名字和图标，方便大家区分。
