# Themes

English · [简体中文](README.zh-CN.md)

DiffCode takes every color it draws from a theme. Three are built in — DiffCode's own (`default.json`), Solarized (`solarized.json`) and Dracula (`dracula.json`, with Dracula's light variant Alucard on the light side) — and you can add your own.

In **Settings ▸ Themes**, pick a preview card for each mode. For example, use Solarized in Light Mode and Dracula in Dark Mode. The **Active** label marks the palette currently in use. Set **Settings ▸ General ▸ Appearance** to **System** to switch automatically. Both choices survive appearance changes and restarts.

The same theme file works on Mac, Windows and Linux.

## Making your own

1. In **Settings ▸ Themes**, choose both palettes and click **Export Current Theme…**. The JSON file combines all the colors from your selected light and dark palettes.
2. Open it in any text editor and change the name and the colors you want.
3. Choose **Import Theme…** and pick the file. DiffCode copies it into its themes folder. Select its card under **Custom** in either mode to apply it there.

Importing a file with the same name again replaces the copy: that is how a change gets in. You can also edit the copy in the themes folder (**Show Themes Folder** on the same page); DiffCode reads it again when you switch back to the app.

| | Themes folder |
|---|---|
| Mac | `~/Library/Application Support/DiffCode/Themes` |
| Windows | `%APPDATA%\DiffCode\themes` |
| Linux | `~/.config/DiffCode/themes` (or `$XDG_CONFIG_HOME/DiffCode/themes`) |

## The format

A theme is a JSON file. It may give only some colors; the rest come from its `base`.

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

- `name`: what Settings lists. Without one, the file's name.
- `base`: `default`, `solarized` or `dracula`, where the colors the file leaves out come from. Without one, DiffCode's own.
- `light` and `dark`: colors by key (see below). A theme may give only one side; the other is then its base's.
- Colors are `#RRGGBB`, or `#RRGGBBAA` with an alpha (`#RGB` and `#RGBA` work too). Colors drawn over others, like highlights, selections and hover, usually need some transparency.
- Comments (`//` and `/* */`) and trailing commas are fine. Keys DiffCode doesn't know are skipped, so a theme written for a newer version still works.

If a file has a mistake, the import says what and where (`"dark" › "ui.accent" isn't a color…`, or the line and column of a JSON error).

## Keys

| Key | What it colors |
|---|---|
| `ui.window` | The window, and the background of code |
| `ui.sidebar` | The sidebar with the projects and the file tree |
| `ui.panel` | Fields and panels set off from the window |
| `ui.elevated` | Menus, popups and dialogs |
| `ui.border` | The lines between the main areas |
| `ui.hairline` | Thin dividers and outlines |
| `ui.text` | Text |
| `ui.textSecondary` | Less important text |
| `ui.textTertiary` | Hints, placeholders and counts |
| `ui.accent` | Buttons, checkboxes, links and marks of the current choice |
| `ui.onAccent` | Text and icons on the accent color |
| `ui.hover` | What is under the pointer (usually translucent) |
| `ui.pressed` | A button held down (Windows and Linux) |
| `ui.selection` | Selected rows (usually translucent) |
| `ui.chip` | Badges and small buttons (usually translucent) |
| `ui.warning` | The caution icon of a question |
| `git.added`, `git.removed` | Added files, and the +/− line counts |
| `git.modified`, `git.deleted`, `git.renamed`, `git.untracked`, `git.conflicted` | File names by their change |
| `git.ignored` | Files Git ignores, in the file tree |
| `graph.lane1` … `graph.lane8` | The commit graph's lanes |
| `editor.text` | Code |
| `editor.lineNumber` | Line numbers |
| `editor.gutterIcon` | The gutter's tick boxes and buttons |
| `editor.selection` | Selected text |
| `editor.searchMatch`, `editor.searchCurrent` | Search matches, and the current one |
| `editor.currentLine` | The line with the caret |
| `editor.separator` | The line between the two sides |
| `editor.rulerThumb` | The visible part, on the change overview bar |
| `diff.modifiedLine`, `diff.modifiedWord`, `diff.modifiedMark` | Changed lines: their background, the changed words, and their mark in the gutter and on the overview bar |
| `diff.addedLine`, `diff.addedWord`, `diff.addedMark` | Added lines, the same three |
| `diff.deletedLine`, `diff.deletedWord`, `diff.deletedMark` | Deleted lines in the side-by-side view |
| `diff.removedLine`, `diff.removedWord`, `diff.removedMark` | Removed lines in the unified view |
| `syntax.keyword`, `syntax.string`, `syntax.comment`, `syntax.number`, `syntax.annotation`, `syntax.function`, `syntax.constant`, `syntax.tag`, `syntax.attribute` | Code by kind (tags and attributes are XML's and HTML's) |
| `terminal.background`, `terminal.foreground`, `terminal.cursor`, `terminal.selection` | The terminal |
| `terminal.ansiBlack` … `terminal.ansiWhite`, `terminal.ansiBrightBlack` … `terminal.ansiBrightWhite` | The terminal's 16 colors, under the names VS Code themes give them |

## The built-in files

The files in this folder are the built-in schemes, written exactly as **Export Current Theme…** writes them. The Windows and Linux builds read them when they are compiled; the Mac app carries them in `Sources/Dif/UI/BuiltinThemeFiles.swift`, which `Scripts/embed-themes.sh` makes from them. After changing one, run that script; the tests fail until the two agree.

Dracula's colors follow the [Dracula Theme](https://draculatheme.com) specification.
