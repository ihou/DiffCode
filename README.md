<p align="center">
  <img src="docs/images/icon.png" width="128" height="128" alt="DiffCode icon">
</p>

<h1 align="center">DiffCode</h1>

<p align="center">
  <b>An IDE-grade Git diff, without the IDE.</b><br>
  A lightweight native app for Mac, Windows and Linux for reviewing what changed — yours, your teammates' or your coding agent's — and committing exactly what you mean.
</p>

<p align="center">
  <a href="LICENSE"><img alt="License: GPL v3" src="https://img.shields.io/badge/license-GPLv3-blue.svg"></a>
  <img alt="macOS 14 or later" src="https://img.shields.io/badge/macOS-14%2B-lightgrey.svg">
  <img alt="Windows 10 or later" src="https://img.shields.io/badge/Windows-10%2B-lightgrey.svg">
  <img alt="Linux (GTK 3)" src="https://img.shields.io/badge/Linux-GTK%203-lightgrey.svg">
  <img alt="Swift" src="https://img.shields.io/badge/Swift-AppKit-orange.svg">
  <img alt="Rust" src="https://img.shields.io/badge/Rust-Win32-orange.svg">
</p>

<p align="center">
  <a href="https://ihou.github.io/DiffCode/"><b>Website</b></a> · Download for <a href="https://github.com/ihou/DiffCode/releases/latest/download/DiffCode.pkg"><b>Mac</b></a>, <a href="https://github.com/ihou/DiffCode/releases/latest/download/DiffCode-Intel.pkg"><b>Intel Mac</b></a> or <a href="https://github.com/ihou/DiffCode/releases/latest/download/DiffCode-Setup-x64.exe"><b>Windows</b></a> (5–6 MB)<br>
  English · <a href="README.zh-CN.md">简体中文</a>
</p>

![DiffCode showing a side-by-side diff of a Kotlin file, with one line left out of the commit](docs/images/hero.png)

Coding agents write more of the code now, and teammates keep pushing theirs, so more of the day goes to reading diffs. An IDE shows them well, but it brings code completion, builds, indexing and plugins along with it: a long wait and gigabytes of memory, just to see what changed. DiffCode keeps only what that job needs — a clear side-by-side diff, the Git history, precise commits and a terminal for your agent — in a native app that typically uses **30–50 MB of memory**.

- **Read-only until you act.** Refreshing, diffing and searching never write to your repository or take `index.lock`, so DiffCode can stay open next to your IDE, your terminal and your agents.
- **Fast on big files.** A 30,000-line diff with 800 changes opens in about 40 ms and scrolls at a fraction of a frame.
- **Made for the agent era.** Run Claude Code, Codex or any other CLI agent in the built-in terminal and watch its changes show up in the diff as it works. Fix a line in place, roll back one hunk, or commit only what you approve.

## Features

**A diff that is easy to read**
- Side-by-side diff with clear colours (blue changed, green added, grey deleted), curved connectors between the sides, word-level highlights and a change overview bar. Drag the strip between the sides to give either one more room; double-click it to put it back in the middle. `⌥⌘V` switches to a unified view.
- `F7` / `⇧F7` jump between changes and carry on into the next file.
- *Collapse Unchanged Lines* in the diff's top bar folds the code between changes into one row ("⋯ 128 unchanged lines") and keeps three lines on each side of every change; click the row to unfold it. Settings has the number of lines to keep.
- Edit the working-tree side directly. Changes save after a second of idle, keep the file's encoding and line endings byte for byte, and never silently overwrite an agent that is editing the same file.
- Syntax highlighting for Kotlin, Java, Swift, JavaScript/TypeScript, Python, Go, Rust, C/C++, C#, Dart, Groovy, XML, JSON, YAML, Markdown and more. Image diffs, ignore whitespace, find in file.

**Markdown, written the way it reads**
- A `.md` file opens as the page it makes, and that page is where you write: headings, lists, tasks you tick with a click, quotes, tables you type straight into, footnotes, pictures from the repository, and code blocks in the same syntax colours as the diff. The marks behind a thing (`**`, `#`, a link's address) show only while the caret is in it.
- Formulas and diagrams are drawn too: TeX math in `$…$`, `$$…$$` or a `math` block (fractions, roots, sums, matrices, numbered equations), and Mermaid flowcharts, sequence, class, state, entity–relationship, pie and Gantt diagrams. Put the caret in one and its source opens above the drawing, which follows as you type.
- It is still the file, edited like any other: what is on disk is exactly what you typed, never reformatted, saved after a second of idle and never written over an agent's change. `↩` carries on a list, a quote or a task, `⇥` / `⇧⇥` move an item in and out, `⌘B` / `⌘I` make bold and italic, and a web address pasted over selected words makes them a link. `⌘`-click follows a link, to the browser or to the file in the repository. Paste a screenshot and it is saved in `assets/` beside the file and linked.
- `⇧⌘M`, or the three buttons in the top bar, switches between the page, the page next to its source, and the source alone. A changed file still opens as a diff; switch it to the page and what was added or changed is marked at its edge in the diff's colours — so when an agent rewrites the README in the terminal, you watch the page change. `⌘F12` lists the headings to jump to, and *Export as HTML…* or *Export as PDF…* in the File menu writes a copy that stands on its own, formulas and diagrams included.
- No browser engine and no network behind the page: a badge is drawn from its address, and a picture on the web shows its name until you let DiffCode load such pictures in Settings.

**Precise commits**
- Tick files, write a message, `⌘↩`. Untick single hunks — or select lines and choose *Exclude Selected Lines from Commit* — to commit only part of a file. The rest stays in your working tree.
- Prefer git's staging area? Set *Settings → Commit takes* to *Staging area*: the list splits into Staged and Unstaged, a tick runs `git add` (or takes the file back out of the index), the ticks in the diff stage single changes or selected lines, and *Commit* takes exactly what is staged — the same index you use on the command line. Every step can be undone with `⌘Z`.
- The top of the Changes list says when your branch is ahead of or behind its upstream (`↑2 to push  ↓1 to pull`, as of the last fetch), with *Pull* and *Push* right there.
- Amend the last commit, undo a commit you just made, *Commit and Push* with `⌥⌘K` or the ▾ beside *Commit* (it lists the commits first, or pushes at once if you pick that in Settings). Git hooks run as usual, and their output is shown when they fail.
- Roll back a file or a single hunk, delete new files to the Trash — everything can be undone with `⌘Z`.
- Let an AI tool of your own write the message: the ✨ button by *Commit* hands it what you are about to commit, a large change as a digest made on your computer, and puts its answer in the box. *Review with …* in a commit's menu opens a terminal where the same tool reviews the commit. Any command that reads a prompt and prints an answer works — `claude -p`, `codex exec -`, `dsh headless -` (DeepSeek), `gemini`, `llm`; pick it in Settings. Or give DiffCode the address, model and key of a service with an OpenAI-compatible API (DeepSeek, Kimi, Qwen, OpenRouter, Ollama on your own computer…) for the messages: what you are about to commit goes there only when you click ✨, and the key is kept in the Keychain, Credential Manager or your Linux keyring, not in the settings. Messages follow your recent commits, Conventional Commits, or requirements you write yourself.

**All your repositories in one window**
- A sidebar with every project, its branch, ahead/behind counts and number of changes. Drag folders in, or run `dif ~/work/app ~/work/lib`. A folder that holds several repositories stays in the list as a group of them, with their changes counted together. Click the group to see the changes of all of them in one list, each repository under its own header: view the diffs, roll back, and commit them with one message (a commit in each repository). Its arrow folds them away. Make groups of your own for other projects (right-click, *Move to New Group…*), and drag projects in and out of them. Drag projects to reorder them, and drag the ones you rarely open below the *Less Used* line, which folds them away. Or set *Show projects as* to *Tabs at the Top* in Settings: one tab per project or group along the top of the window, with its changes, ahead/behind counts and a close button; `⌥⌘→` / `⌥⌘←` (`Ctrl+PgDn` / `Ctrl+PgUp` on Windows and Linux) move between them, as in Chrome.
- A large repository, and your work in one folder of it? Add that folder, or right-click it and choose *Show Only This Folder*: the file tree, the changes, the history and your commits are then that folder's alone, and a line under the list says how much changed elsewhere, a click away.
- Repositories on other computers: right-click the **+** above the projects (or run *Add Repository over SSH…*) and type `me@server:/srv/app` (on a Windows computer with Git for Windows, `me@pc:D:/code/app`; a folder holding several repositories adds them all). DiffCode logs in with your own `ssh`, keys, agent and `~/.ssh/config` — it stores no passwords — and runs git there: changes, diffs, the file tree, the Log and branches work as for a local repository, and so do commit, pull and push; the terminal opens a shell in that folder. You can edit in the diff, roll back files and changes, delete new files and *Add to .gitignore* there too, each undone with Ctrl+Z / ⌘Z; a save never overwrites a file someone changed there meanwhile.
- Search across projects: *Search Everywhere* (`⇧⇧`), *Go to File* with camel-case matching (`⇧⌘O`, `cvm` → `CartViewModel.kt`), which also takes a pasted path or a folder’s name, and *Find in Files* (`⇧⌘F`) powered by `git grep`, with a live preview.
- A file tree designed for a narrow sidebar, or a tab beside *Changes* if you prefer (it can also show git-ignored files such as `.env`, in a color of their own, and you can edit them; right-click a file or folder git does not track to add it to `.gitignore` or `.git/info/exclude`, or one it tracks to stop tracking it and add it to `.gitignore`; rename, move (drag onto a folder) or delete files and folders, with `git mv` for tracked files and undo), a built-in terminal with tabs (under the diff, across the bottom of the window, or in a full-height column of its own on the right): the tabs of the current project, and tabs in your home folder, are listed down its left side; `⇧⌘'` lets the terminal fill the window, with the tabs of every project in the list, and puts it back. `⌥⌘T` to type the current file path — with the selected line range — into the terminal for your agent.
- Split a terminal tab side by side or one above the other, as deep as you like, and keep the commands you run often as scripts, for all projects or for one: right-click a project, *Run Script*. A script file open in the viewer has a ▶ beside its first line. If you like, a system notification tells you when a long command has finished in a terminal you are not looking at, or an agent there has stopped and waits for you (*Settings ▸ Tools*, off by default).
- Lay the window out your way: seven layouts — the terminal under the diff, across the bottom or in a column on the right, the changes beside or above the diff, everything on the left in one column, or all parts side by side for an ultra-wide screen. The layout button at the right of the top bar also holds a switch for each part (sidebar, changes, diff, terminal, Git graph); ⌥-click one to see that part alone, and `⇧⌘F12` shows only the diff.

**Branches and history, when you need them**
- Click the branch name to open the Git graph, or pin it above the changes and the diff to keep it in view, a click on a commit then showing its files and diff right below: branches, tags and remotes on the left (names with slashes fold into folders, and favorites, starred with a right-click or Space, come first), a commit graph in the middle that you can search by message, author or hash, and the selected commit's message, the branches that hold it and its files on the right; commits and branches not pushed yet carry an ↑, and repositories on github.com show their authors' GitHub pictures. Check out, create, merge, rebase, rename, push or delete branches, and open the page that starts a pull request on GitHub, GitLab or Bitbucket; create, push and delete tags; fetch, pull and push. Double-click a branch to check it out; a branch or tag label on a commit has its own right-click menu, and a branch and its copy on the remote at the same commit share one label (`main │ origin`). Force-push uses `--force-with-lease` and is never offered for `main` or `master`.
- *Manage Remotes…* in the Git menu lists where a repository fetches from and pushes to, and adds, renames, repoints or removes a remote, or switches its address between HTTPS and SSH — for every repository of a folder group at once, and over SSH too. Each change can be undone from its toast; undoing a removal brings back the remote's branches and the tracking of the branches that followed it.
- Cherry-pick, revert, reset, merge, rebase onto or drop a commit from any commit's menu. Every one of these offers *Undo* afterwards. *Export Archive…* saves the files of a commit, branch or tag as a .zip or .tar.gz.
- Merge conflicts get a banner with *Continue*, *Skip* and *Abort*. A file in conflict opens in three panes: HEAD's version on the left, the incoming one on the right, and between them the result, which you can edit. The arrows beside a conflict take one side or both, `F7` goes to the next one still open, and every step can be undone. Two panes, with *Keep HEAD*, *Take Incoming* or *Both* on every conflict, are a click away.
- When a submodule is at another commit, its diff names the commit before and after, and *Rollback…* takes it back to the one the repository records, never touching changes inside that are not committed.
- Stashes, blame (annotate) with commit details on hover, history of a file or of the selected lines, and *Compare with Branch* to review everything an agent did since it branched off — committed and uncommitted together, with the commits only on each side a click away. Any two branches or commits can be compared as well, without checking them out.
- Where Codex has worked on a project, right-click a file and choose *Codex Edit History*: every turn of Codex's that changed the file, with your prompt and that turn's diff, read from the records Codex keeps on your computer. In other projects the menus stay as they are.

**Everything else**
- Dark, light or system appearance. In **Settings ▸ Themes**, choose separate light and dark palettes from DiffCode's own colors, Solarized, Dracula or [a theme of your own](themes/README.md). English or Simplified Chinese interface. Your choice of font for code and for the terminal (say, the Nerd Font your prompt draws its icons with), and separate font sizes for code, interface and terminal.
- A shortcut for everything. Press `⌘/` in the app to see them all; click one to change it to your own, and carry them to another computer in a file.

## Screenshots

| | |
|---|---|
| ![A README rendered as a page, with the caret in a bold word showing its asterisks](docs/images/markdown.png) | ![A Markdown file with its source on the left and the rendered page on the right](docs/images/markdown-split.png) |
| **Markdown** — write in the page itself; the marks show only where the caret is | **Page and source side by side** — the two scroll together |
| ![The Git graph dropdown with branches, tags and a commit graph](docs/images/git-graph.png) | ![A merge conflict in three panes: HEAD, the editable result, and the incoming branch](docs/images/merge-conflict.png) |
| **Git graph** — branches, tags and lanes in a dropdown that does not take a column | **Merge conflicts** — three panes, with the result in the middle to edit |
| ![The built-in terminal running a script while the diff above updates](docs/images/terminal.png) | ![Find in Files with results and a preview](docs/images/find-in-files.png) |
| **Built-in terminal** — the diff updates as soon as a script or an agent touches a file | **Find in Files** — `git grep` across one project or all of them |
| ![The light theme with a unified diff](docs/images/light-unified.png) | ![The interface in Simplified Chinese](docs/images/chinese.png) |
| **Light theme, unified view** | **简体中文** — follows the system, or pick it in Settings |

The repositories in the screenshots are made up for the purpose.

## Install

### Mac

**[Download DiffCode](https://github.com/ihou/DiffCode/releases/latest/download/DiffCode.pkg)** (signed and notarized by Apple, updates itself) and open the installer. The website is at [ihou.github.io/DiffCode](https://ihou.github.io/DiffCode/).

Or install it with [Homebrew](https://brew.sh), on Apple Silicon and Intel alike; this links the `dif` and `diffcode` commands too:

```bash
brew install --cask diffcode
```

It needs macOS 14 Sonoma or later. The download above is for Macs with Apple Silicon; on an Intel Mac, download [`DiffCode-Intel.pkg`](https://github.com/ihou/DiffCode/releases/latest/download/DiffCode-Intel.pkg) instead (Apple menu → About This Mac shows which you have). To open repositories from the terminal, link the `dif` command once:

```bash
sudo ln -sf /Applications/DiffCode.app/Contents/Resources/dif /usr/local/bin/dif
dif                     # open the repository you are in
dif ~/work/app ~/work/lib
```

`dif` adds repositories to your project list. To open a folder in a window of its own instead — its repositories alone, your project list untouched — right-click it in Finder and choose **Services → Open in DiffCode**, or install the `diffcode` command from **Settings → Command line**:

```bash
diffcode                # the folder you are in
diffcode ~/work/app     # the same repository again brings its window forward
diffcode a.conf b.conf  # compare two files, or two folders; a file can be server:/etc/app.conf
```

A text or code file has DiffCode under **Open With** in Finder. It opens in a window of its own, as does a file dropped on DiffCode or named after `diffcode`: Markdown reads as a page and can be edited, and what another program writes to the file shows at once. For a file in a repository, *Show in Project* takes you to its changes and history in the main window. Two files opened together are compared.

### Windows

**[Download the installer](https://github.com/ihou/DiffCode/releases/latest/download/DiffCode-Setup-x64.exe)** and run it. It installs for your account without administrator rights and updates itself: when a new version is out, *Update* downloads it, checks it against the release's checksums, and DiffCode closes, installs it and opens again. Prefer no installer? Unzip [`DiffCode-windows-x64.zip`](https://github.com/ihou/DiffCode/releases/latest/download/DiffCode-windows-x64.zip) and run `DiffCode.exe` (that copy tells you about new versions but does not update itself). It needs 64-bit Windows 10 (1809) or Windows 11, and [Git for Windows](https://git-scm.com/download/win).

The installer is not code-signed — certificates cost money every year — so the first time you run it, SmartScreen may say *Windows protected your PC*. Choose **More info → Run anyway**. Checksums are in `SHA256SUMS-windows.txt` on the [release page](https://github.com/ihou/DiffCode/releases/latest), and GitHub Actions builds every release from the tagged source.

The Windows version is a native Win32 app written in Rust, in [`windows/`](windows/PORTING.md). It has the same features; shortcuts follow the IDE's Windows keymap (`Ctrl` where the Mac uses `⌘`), and `Ctrl+/` lists them all. The built-in terminal runs PowerShell or cmd.

With the installer, typing `DiffCode` in Explorer's address bar opens the folder you are looking at in a window of its own: its repositories alone, your project list untouched. Opening the same repository again brings its window forward. A text or code file has DiffCode under **Open with** in its right-click menu, and opens in a window of its own too, as does a file dropped on DiffCode. The installer also offers to add **Open in DiffCode** to the right-click menu of folders (on Windows 11 under *Show more options*) and to put DiffCode on your `PATH`, so `DiffCode [folder]` works in a terminal, and `DiffCode a.conf b.conf` compares two files or two folders; started there without a folder, it opens the one the terminal is in (the main window from your home folder).

### Linux

Download `DiffCode-linux-x86_64.tar.gz` (or `DiffCode-linux-aarch64.tar.gz` for 64-bit Arm) from the [release page](https://github.com/ihou/DiffCode/releases/latest), then:

```bash
tar -xzf DiffCode-linux-x86_64.tar.gz
DiffCode/install.sh        # for your account, no root: ~/.local/bin and the applications menu
```

It runs on a desktop with GTK 3 and glibc 2.35 or later (Ubuntu 22.04, Debian 12, Fedora 36 or newer), on X11 or Wayland, and needs Git. `install.sh --uninstall` removes it again. Settings live in `~/.config/DiffCode`, the built-in terminal runs your login shell, and shortcuts use `Ctrl` where the Mac uses `⌘`. When a new version is out, *Update* downloads it, checks it and installs it where DiffCode is (through the new `install.sh` for `~/.local/bin`); it is used once DiffCode restarts. A copy in a folder you cannot write to offers the download instead. Checksums are in `SHA256SUMS-linux.txt`.

`DiffCode [folder]` in a terminal, or **Open With → DiffCode** on a folder in your file manager, opens that folder in a window of its own: its repositories alone, your project list untouched. Opening the same repository again brings its window forward. A text or code file opens in a window of its own too, and two opened together are compared. Without a folder, `DiffCode` opens the one the terminal is in (the main window from your home folder). `DiffCode a.conf b.conf` compares two files, or two folders.

To build it yourself: Rust 1.87 or later, pkg-config and the GTK 3 development headers (on Debian/Ubuntu, `sudo apt install build-essential pkg-config libgtk-3-dev`), then `cargo build --release -p diffcode` in [`windows/`](windows/PORTING.md).

### Build from source

It takes a couple of minutes:

```bash
git clone https://github.com/ihou/DiffCode.git
cd DiffCode
Scripts/build-app.sh --install   # builds DiffCode.app, copies it to /Applications, links the `dif` command
```

You need:

- A Swift toolchain: Xcode, or just the Command Line Tools (`xcode-select --install`). Tested with Swift 6.4.
- `git`, which the Command Line Tools include.

Builds from source are signed for your Mac only (ad hoc) and do not check for updates. If `/usr/local/bin` is not writable, the script prints the `sudo ln` command for the `dif` command instead.

## Keyboard shortcuts

Everything has a shortcut. A few to start with (on the Mac; on Windows press `Ctrl+/` to see them):

| Action | Shortcut | | Action | Shortcut |
|---|---|---|---|---|
| Search Everywhere | `⇧⇧` | | Next / previous change | `F7` / `⇧F7` |
| Go to File | `⇧⌘O` | | Next / previous file | `⇧⌘]` / `⇧⌘[` |
| Find in Files | `⇧⌘F` | | Side-by-side ⇄ unified | `⌥⌘V` |
| Find Action | `⇧⌘A` | | Roll back file or hunk | `⌥⌘Z` |
| Project files / Changes / Log | `⌘1` / `⌘0` / `⌘9` | | Undo roll back or delete | `⌘Z` |
| Git graph | `⌥⌘B` | | Commit message / commit | `⌘K` / `⌘↩` |
| Terminal | `⌥F12` | | Commit and push / push | `⌥⌘K` / `⇧⌘K` |
| New terminal tab | `⌘T` | | Type file path into terminal | `⌥⌘T` |
| Terminal tab 1–9 / next / previous | `⌘1`–`⌘9` / `⌃⇥` / `⌃⇧⇥` | | Maximize terminal | `⇧⌘'` |

On a Mac keyboard, `F1`–`F12` need `Fn` unless you turn on *Use F1, F2, etc. keys as standard function keys* in System Settings; `⌃⌥⇧↓` / `⌃⌥⇧↑` also step through changes.

## Privacy and safety

- No account, no telemetry, no analytics. DiffCode talks to the network only when you fetch, pull or push (through your own `git`, credential helper and SSH agent), to the computers of the repositories you added over SSH (through your own `ssh`), and, in the downloadable editions, to check for updates and, if you set up an AI service for commit messages, to ask it for one when you click ✨.
- Everything that writes — editing, rolling back, committing, checking out, history changes — happens because you asked for it. Destructive steps ask first and offer *Undo*.
- The built-in terminal runs your login shell (PowerShell or cmd on Windows) with your own privileges, exactly like Terminal.app. Programs you start there, including coding agents, can do whatever your account can.

## How it stays light

There is no index, no background process and no language server. Git does the heavy lifting (`git diff --no-index --diff-algorithm=patience`, `git grep`, `git ls-files`). The diff is rasterized once into small tiles that Core Animation moves around while you scroll, so a frame costs a few layer moves rather than a redraw. The terminal reads into one reused buffer and slows down a program that floods it instead of piling output up in memory. Measurements are in the [user guide](docs/GUIDE.zh-CN.md#实测) (Chinese).

## Not planned

Editing is in place — plain text for code, the rendered page for Markdown — with no code completion, multiple cursors or find-and-replace. Interactive rebase and adding or updating submodules are left to `git` in the built-in terminal.

## Documentation

- [User guide (简体中文)](docs/GUIDE.zh-CN.md) — every feature in detail, plus measurements and the code layout.
- [Windows and Linux ports](windows/PORTING.md) — how those versions are built, tested and released.
- Building the release editions: [`release/macos`](release/macos/README.md) (notarized download with Sparkle) and [`release/appstore`](release/appstore/README.md) (sandboxed Mac App Store edition, not published).

## Contributing

Bug reports, ideas and pull requests are welcome — see [CONTRIBUTING.md](CONTRIBUTING.md). Run `swift test` (or `cargo test --workspace` in `windows/`) before sending a change; the suite drives real temporary repositories end to end. Please report security issues privately as described in [SECURITY.md](SECURITY.md).

## License

DiffCode is free software under the [GNU General Public License v3.0](LICENSE). Copyright © 2026 the DiffCode authors.

It uses [SwiftTerm](https://github.com/migueldeicaza/SwiftTerm) for the terminal and, in the downloadable edition, [Sparkle](https://sparkle-project.org) for updates, both under the MIT license, and the decoder of [Zstandard](https://github.com/facebook/zstd) under the BSD license; their notices ship inside the app (*About DiffCode*). The Windows version builds on Rust crates such as [alacritty_terminal](https://github.com/alacritty/alacritty) and [windows-rs](https://github.com/microsoft/windows-rs); `THIRD-PARTY-NOTICES.txt` beside the program lists them all with their licenses.

The GPL covers the code, not the DiffCode name or icon. If you distribute a modified version, please give it a different name and icon so people can tell the two apart.
