//! The colour scheme in use (#26): one DiffCode comes with, or a theme file the user imported into the themes folder
//! (`themes` beside settings.ini). Customising one is exporting it, editing the file and importing it again; a file in
//! use that is edited in place shows its new colours when DiffCode is next brought forward.

use std::path::{Path, PathBuf};
#[cfg(test)]
use std::time::SystemTime;

use super::{App, PlatformRequest};
use crate::core::lang::l;
use crate::core::lf;
use crate::platform::FileKind;
use crate::theme_file::{self, ThemeFile, ThemeSpec};

/// Settings' scheme key for a theme file: this and the file's name without `.json`.
pub const CUSTOM_PREFIX: &str = "custom:";

/// Each file is parsed once per refresh, shared by both strips and the active palette.
pub struct Themes {
    dir: Option<PathBuf>,
    pub custom: Vec<CustomTheme>,
    light_key: String,
    dark_key: String,
    spec: ThemeSpec,
}

impl Themes {
    pub fn load(light: &str, dark: &str, dir: Option<&Path>) -> Self {
        let mut themes = Self {
            dir: dir.map(Path::to_path_buf),
            custom: vec![],
            light_key: String::new(),
            dark_key: String::new(),
            spec: theme_file::standard().clone(),
        };
        themes.refresh();
        themes.select(light, dark);
        themes
    }

    pub fn spec(&self) -> &ThemeSpec {
        &self.spec
    }

    pub fn preview(&self, key: &str) -> Option<&ThemeSpec> {
        theme_file::builtin(key).or_else(|| self.custom.iter().find(|t| t.key == key).map(|t| &t.spec))
    }

    fn select(&mut self, light: &str, dark: &str) {
        let name = |key: &str| {
            self.preview(key)
                .map(|s| s.name.clone())
                .unwrap_or_else(|| key.strip_prefix(CUSTOM_PREFIX).unwrap_or(&theme_file::standard().name).to_owned())
        };
        let name = if light == dark { name(light) } else { format!("{} Light + {} Dark", name(light), name(dark)) };
        // A missing file keeps its last good colours until it returns, or the selection changes.
        let side = |key: &str, is_dark: bool, previous: &str| {
            let fallback = if key == previous { &self.spec } else { theme_file::standard() };
            self.preview(key).unwrap_or(fallback).side(is_dark).clone()
        };
        self.spec = ThemeSpec { name, light: side(light, false, &self.light_key), dark: side(dark, true, &self.dark_key) };
        light.clone_into(&mut self.light_key);
        dark.clone_into(&mut self.dark_key);
    }

    fn refresh(&mut self) {
        self.custom = self.dir.as_deref().map(custom_themes).unwrap_or_default();
    }

    pub fn reload_if_changed(&mut self) -> bool {
        self.refresh();
        let before = self.spec.clone();
        self.select(&self.light_key.clone(), &self.dark_key.clone());
        before != self.spec
    }
}

/// A theme file, its colours filled in; named after the file when it has no name of its own.
fn read(path: &Path) -> Result<ThemeSpec, String> {
    let text = std::fs::read_to_string(path).map_err(|e| e.to_string())?;
    let stem = path.file_stem().map(|s| s.to_string_lossy().into_owned()).unwrap_or_default();
    Ok(ThemeFile::read(&text)?.resolve(&stem))
}

/// A theme file in the themes folder.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct CustomTheme {
    /// What Settings keeps: `custom:` and the file's name.
    pub key: String,
    pub spec: ThemeSpec,
}

/// The theme files in `dir` that read, by name.
pub fn custom_themes(dir: &Path) -> Vec<CustomTheme> {
    let Ok(entries) = std::fs::read_dir(dir) else { return Vec::new() };
    let mut themes: Vec<CustomTheme> = entries
        .flatten()
        .map(|e| e.path())
        .filter(|p| p.extension().is_some_and(|e| e.eq_ignore_ascii_case("json")))
        .filter_map(|p| {
            let stem = p.file_stem()?.to_string_lossy().into_owned();
            let spec = read(&p).ok()?;
            Some(CustomTheme { key: format!("{CUSTOM_PREFIX}{stem}"), spec })
        })
        .collect();
    themes.sort_by_key(|t| (t.spec.name.to_lowercase(), t.key.clone()));
    themes
}

fn theme_kind() -> FileKind {
    FileKind { name: l("DiffCode theme", "DiffCode 主题"), extension: "json".into() }
}

impl App {
    pub fn choose_scheme(&mut self, key: String, dark: bool) {
        if dark {
            self.settings.dark_scheme = key;
        } else {
            self.settings.light_scheme = key;
        }
        self.themes.select(&self.settings.light_scheme, &self.settings.dark_scheme);
        self.settings.save();
    }

    pub fn present_import_theme(&mut self) {
        self.requests.push(PlatformRequest::PickFile {
            title: l("Import Theme", "导入主题"),
            kind: theme_kind(),
            then: Box::new(|app, path| app.import_theme(&path)),
        });
    }

    /// Copies a theme file into the themes folder, without changing either selection. A file of the same name there is
    /// replaced: importing a theme again after editing it is how a change gets in.
    pub fn import_theme(&mut self, source: &Path) {
        match self.copy_theme(source) {
            Ok((_, name, replaced)) => {
                self.themes.reload_if_changed();
                self.show_toast(if replaced {
                    lf!("Updated the theme “{name}”", "已更新主题“{name}”")
                } else {
                    lf!("Imported the theme “{name}”", "已导入主题“{name}”")
                });
            }
            Err(message) => self.show_failure_text(l("Couldn't import the theme", "无法导入主题"), message),
        }
    }

    /// The key, name and whether a theme of that name was replaced.
    fn copy_theme(&self, source: &Path) -> Result<(String, String, bool), String> {
        let text = std::fs::read_to_string(source).map_err(|e| lf!("Couldn't read the file: {e}", "无法读取文件：{e}"))?;
        let file = ThemeFile::read(&text)?;
        let source_stem = source.file_stem().map(|s| s.to_string_lossy().into_owned()).unwrap_or_default();
        let name = file.name.clone().unwrap_or_else(|| source_stem.clone());
        let dir = self.settings.themes_dir().ok_or_else(|| l("There is no folder for themes.", "没有存放主题的文件夹。"))?;
        std::fs::create_dir_all(&dir).map_err(|e| e.to_string())?;
        let stem = theme_file::file_stem(&name);
        let target = dir.join(format!("{stem}.json"));
        let same = std::fs::canonicalize(source).ok().is_some_and(|s| std::fs::canonicalize(&target).ok() == Some(s));
        let replaced = target.exists() && !same;
        if !same {
            std::fs::write(&target, text.as_bytes()).map_err(|e| e.to_string())?;
        }
        Ok((format!("{CUSTOM_PREFIX}{stem}"), name, replaced))
    }

    pub fn present_export_theme(&mut self) {
        let name = format!("{}.json", theme_file::file_stem(&self.themes.spec().name));
        self.requests.push(PlatformRequest::SaveFile {
            title: l("Export Current Theme", "导出当前主题"),
            name,
            kind: theme_kind(),
            then: Box::new(|app, path| app.export_theme(&path)),
        });
    }

    /// Writes the scheme in use with every colour, light and dark: a starting point for one's own.
    pub fn export_theme(&mut self, path: &Path) {
        let path = if path.extension().is_none() { path.with_extension("json") } else { path.to_path_buf() };
        match std::fs::write(&path, theme_file::write(self.themes.spec())) {
            Ok(()) => {
                let file = path.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
                self.show_toast(lf!("Exported the theme to {file}", "已把主题导出到 {file}"));
            }
            Err(e) => self.show_failure(l("Couldn't export the theme", "无法导出主题"), &e, None),
        }
    }

    pub fn show_themes_folder(&mut self) {
        let Some(dir) = self.settings.themes_dir() else { return };
        let _ = std::fs::create_dir_all(&dir);
        self.requests.push(PlatformRequest::OpenFolder(dir));
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::app::settings::Settings;
    use crate::theme_file::{builtin, standard, Slot};

    fn app_in(dir: &Path) -> App {
        App::new(Settings::load(&dir.join("settings.ini")))
    }

    #[test]
    fn a_built_in_scheme_is_picked_by_its_key() {
        let dir = tempfile::tempdir().unwrap();
        let mut app = app_in(dir.path());
        assert_eq!(app.themes.spec(), standard());
        app.choose_scheme("dracula".into(), true);
        app.choose_scheme("dracula".into(), false);
        assert_eq!(app.themes.spec(), builtin("dracula").unwrap());
        assert_eq!(Settings::load(&dir.path().join("settings.ini")).light_scheme, "dracula");
        // Unknown, or a theme file that is gone: the default colours, the choice kept.
        let unknown = Themes::load("monokai", "monokai", Some(dir.path()));
        assert_eq!((unknown.light_key.as_str(), unknown.spec()), ("monokai", standard()));
        let gone = Themes::load("custom:Gone", "custom:Gone", Some(dir.path()));
        assert_eq!((gone.light_key.as_str(), gone.spec().name.as_str()), ("custom:Gone", "Gone"));
        assert_eq!((&gone.spec().light, &gone.spec().dark), (&standard().light, &standard().dark));
    }

    #[test]
    fn an_imported_theme_is_copied_into_the_themes_folder_and_used() {
        let dir = tempfile::tempdir().unwrap();
        let mut app = app_in(dir.path());
        let source = dir.path().join("download.json");
        std::fs::write(&source, "{\"name\": \"Night: Owl\", \"base\": \"dracula\", \"dark\": {\"ui.accent\": \"#82AAFF\"}}").unwrap();
        app.import_theme(&source);
        assert_eq!(app.themes.spec(), standard());
        app.choose_scheme("custom:Night- Owl".into(), true);
        app.choose_scheme("custom:Night- Owl".into(), false);
        assert_eq!(app.settings.light_scheme, "custom:Night- Owl");
        assert_eq!(app.themes.spec().name, "Night: Owl");
        assert_eq!(app.themes.spec().dark[Slot::Accent], 0x82AAFFFF);
        assert_eq!(app.themes.spec().dark[Slot::Window], builtin("dracula").unwrap().dark[Slot::Window]);
        let copied = dir.path().join("themes/Night- Owl.json");
        assert_eq!(std::fs::read_to_string(&copied).unwrap(), std::fs::read_to_string(&source).unwrap(), "copied as it is");
        assert!(app.dialog.is_none());
        let listed = custom_themes(&dir.path().join("themes"));
        assert_eq!(listed.len(), 1);
        assert_eq!(listed[0].key, "custom:Night- Owl");
        assert_eq!(listed[0].spec.name, "Night: Owl");
        // Importing the file that is already there changes nothing.
        app.import_theme(&copied);
        assert_eq!(app.settings.light_scheme, "custom:Night- Owl");
    }

    #[test]
    fn a_broken_file_is_refused_with_the_reason() {
        let dir = tempfile::tempdir().unwrap();
        let mut app = app_in(dir.path());
        let source = dir.path().join("vscode.json");
        std::fs::write(&source, "{\"colors\": {\"editor.background\": \"#282A36\"}}").unwrap();
        app.import_theme(&source);
        assert_eq!(app.settings.light_scheme, "default");
        let dialog = app.dialog.as_ref().expect("the failure is reported");
        assert!(dialog.message.contains("DiffCode"), "{}", dialog.message);
        assert!(!dir.path().join("themes/vscode.json").exists());
    }

    #[test]
    fn an_export_reads_back_as_the_same_scheme() {
        let dir = tempfile::tempdir().unwrap();
        let mut app = app_in(dir.path());
        app.choose_scheme("solarized".into(), false);
        app.choose_scheme("dracula".into(), true);
        assert_eq!(app.themes.spec().light, builtin("solarized").unwrap().light);
        assert_eq!(app.themes.spec().dark, builtin("dracula").unwrap().dark);
        assert_eq!(app_in(dir.path()).themes.spec(), app.themes.spec());
        let out = dir.path().join("Mine");
        app.export_theme(&out);
        let text = std::fs::read_to_string(dir.path().join("Mine.json")).unwrap();
        assert_eq!(ThemeFile::read(&text).unwrap().resolve("x"), *app.themes.spec());
    }

    #[test]
    fn changing_appearance_preserves_both_choices() {
        use crate::app::settings::Appearance;
        use crate::geom::Color;
        use crate::platform::Program;
        let dir = tempfile::tempdir().unwrap();
        let mut app = app_in(dir.path());
        app.settings.appearance = Appearance::System;
        app.choose_scheme("solarized".into(), false);
        let light = Color::rgba(builtin("solarized").unwrap().light[Slot::Window]);
        let dark = Color::rgba(builtin("dracula").unwrap().dark[Slot::Window]);
        assert_eq!(app.theme(false).window, light);
        app.choose_scheme("dracula".into(), true);
        assert_eq!(app.theme(false).window, light);
        assert_eq!(app.theme(true).window, dark);
        app.settings.appearance = Appearance::Light;
        assert_eq!(app.theme(true).window, light);
        app.settings.appearance = Appearance::Dark;
        assert_eq!(app.theme(false).window, dark);
    }

    #[test]
    fn an_edited_theme_file_shows_its_new_colours() {
        let dir = tempfile::tempdir().unwrap();
        let themes = dir.path().join("themes");
        std::fs::create_dir_all(&themes).unwrap();
        let file = themes.join("Mine.json");
        std::fs::write(&file, "{\"dark\": {\"ui.window\": \"#101010\"}}").unwrap();
        let mut current = Themes::load("custom:Mine", "custom:Mine", Some(&themes));
        assert_eq!((current.spec().name.as_str(), current.spec().dark[Slot::Window]), ("Mine", 0x101010FF));
        assert!(!current.reload_if_changed(), "nothing changed");
        std::fs::write(&file, "{\"dark\": {\"ui.window\": \"#202020\"}}").unwrap();
        // A file system that keeps whole seconds: make the change visible.
        let later = SystemTime::now() + std::time::Duration::from_secs(5);
        std::fs::File::options().write(true).open(&file).unwrap().set_modified(later).unwrap();
        assert!(current.reload_if_changed());
        assert_eq!(current.spec().dark[Slot::Window], 0x202020FF);
        // Broken while being edited: the colours stay.
        std::fs::write(&file, "{\"dark\": {").unwrap();
        std::fs::File::options().write(true).open(&file).unwrap().set_modified(later + std::time::Duration::from_secs(5)).unwrap();
        assert!(!current.reload_if_changed());
        assert_eq!(current.spec().dark[Slot::Window], 0x202020FF);
    }
}
