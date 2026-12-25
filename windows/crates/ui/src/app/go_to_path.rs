//! ⌘⇧G on the Mac, Ctrl+Shift+G here: a path typed in, taken as inside the project on screen. `~` is the home folder
//! and a relative path starts at the project's own folder; anything outside the project is refused, which is the scope
//! this was asked for.

use std::path::{Path, PathBuf};

use crate::text_field::TextField;

/// The popup's state: what was typed, what the folder holds that matches it, and which row is picked.
#[derive(Default)]
pub struct GoToPath {
    pub field: TextField,
    pub matches: Vec<String>,
    pub picked: usize,
    /// Everything in the project, read once as the field opens: a keystroke filters this, it does not walk the disk.
    entries: Vec<String>,
}

impl GoToPath {
    pub fn open(&mut self, root: &Path) {
        self.field = TextField::with_text("");
        self.picked = 0;
        self.entries = scan(root);
        self.refresh(root);
    }

    /// Reads the folder the typed text names, for what the last part of it matches.
    pub fn refresh(&mut self, root: &Path) {
        if self.entries.is_empty() {
            self.entries = scan(root);
        }
        self.matches = match_entries(&self.entries, &self.field.text);
        self.picked = self.picked.min(self.matches.len().saturating_sub(1));
    }

    /// Tab: the longest beginning every match shares, and into it when only one folder is left.
    pub fn complete(&mut self, root: &Path) {
        self.refresh(root);
        let Some(first) = self.matches.first().cloned() else { return };
        let common = self.matches.iter().fold(first.clone(), |shared, next| common_prefix(&shared, next));
        let chosen = if self.matches.len() == 1 && common.ends_with('/') {
            first
        } else if !common.is_empty() {
            common
        } else {
            return;
        };
        self.field.set_text(&chosen);
        self.picked = 0;
        self.refresh(root);
    }

    pub fn move_pick(&mut self, delta: isize) {
        if self.matches.is_empty() {
            return;
        }
        let last = self.matches.len() as isize - 1;
        self.picked = (self.picked as isize + delta).clamp(0, last) as usize;
    }

    /// What Return takes: the row picked when there is one below the field, otherwise exactly what was typed.
    pub fn target(&self) -> String {
        match self.matches.get(self.picked) {
            Some(m) if self.picked > 0 || self.matches.len() == 1 => m.clone(),
            _ => self.field.text.trim().to_string(),
        }
    }
}

fn common_prefix(a: &str, b: &str) -> String {
    a.chars().zip(b.chars()).take_while(|(x, y)| x == y).map(|(x, _)| x).collect()
}

/// Everything in the project, as relative paths, folders ending with `/`: read once per open, skipping `.git` and
/// stopping at a size no one scrolls through anyway.
pub fn scan(root: &Path) -> Vec<String> {
    const MOST: usize = 20_000;
    const DEPTH: usize = 8;
    let mut out = Vec::new();
    fn walk(dir: &Path, prefix: &str, depth: usize, out: &mut Vec<String>) {
        if out.len() >= MOST || depth > DEPTH {
            return;
        }
        let Ok(entries) = std::fs::read_dir(dir) else { return };
        let mut names: Vec<(String, bool)> = entries
            .flatten()
            .filter_map(|entry| {
                let name = entry.file_name().to_string_lossy().into_owned();
                if name == ".git" {
                    return None;
                }
                let is_dir = entry.file_type().map(|t| t.is_dir()).unwrap_or(false);
                Some((name, is_dir))
            })
            .collect();
        names.sort_by_key(|(name, _)| name.to_lowercase());
        for (name, is_dir) in names {
            if out.len() >= MOST {
                return;
            }
            if is_dir {
                let folder = format!("{prefix}{name}/");
                out.push(folder.clone());
                walk(&dir.join(&name), &folder, depth + 1, out);
            } else {
                out.push(format!("{prefix}{name}"));
            }
        }
    }
    walk(root, "", 0, &mut out);
    out
}

/// The entries the typed text matches: the last part of the text is what an entry's own name is compared with, so a
/// name alone finds it wherever it sits. Folders that only sit inside a match come after it.
pub fn match_entries(entries: &[String], typed: &str) -> Vec<String> {
    let typed = typed.trim().trim_start_matches("./").to_lowercase();
    if typed.is_empty() {
        return entries.iter().take(200).cloned().collect();
    }
    let mut prefix = Vec::new();
    let mut rest = Vec::new();
    for entry in entries {
        let lower = entry.to_lowercase();
        let name = lower.trim_end_matches('/').rsplit('/').next().unwrap_or("");
        if lower.starts_with(&typed) {
            prefix.push(entry.clone());
        } else if name.starts_with(&typed) {
            prefix.push(entry.clone());
        } else if lower.contains(&typed) {
            rest.push(entry.clone());
        }
    }
    // Shallow first: `target/` before `a/b/c/target/`, and the exact path typed before names that merely start so.
    prefix.sort_by_key(|entry| (entry.matches('/').count(), entry.to_lowercase()));
    rest.sort_by_key(|entry| (entry.matches('/').count(), entry.to_lowercase()));
    prefix.into_iter().chain(rest).take(200).collect()
}

/// The paths below `root` that the typed text names: the folder part is every completion's prefix, the last part is
/// what the folder's entries have to start with. Folders end with `/`.
pub fn completions(root: &Path, typed: &str) -> Vec<String> {
    let typed = typed.trim();
    let (folder, part) = match typed.rfind('/') {
        Some(at) => (&typed[..at], &typed[at + 1..]),
        None => ("", typed),
    };
    let folder_path = if folder.is_empty() {
        root.to_path_buf()
    } else if folder.starts_with('/') || folder.starts_with('~') {
        PathBuf::from(expand_home(folder))
    } else {
        root.join(folder)
    };
    let Ok(entries) = std::fs::read_dir(&folder_path) else { return Vec::new() };
    let mut out: Vec<String> = entries
        .flatten()
        .filter_map(|entry| {
            let name = entry.file_name().to_string_lossy().into_owned();
            if !part.is_empty() && !name.to_lowercase().starts_with(&part.to_lowercase()) {
                return None;
            }
            let is_dir = entry.file_type().map(|t| t.is_dir()).unwrap_or(false);
            let prefix = if folder.is_empty() { String::new() } else { format!("{folder}/") };
            Some(format!("{prefix}{name}{}", if is_dir { "/" } else { "" }))
        })
        .collect();
    out.sort_by_key(|name| name.to_lowercase());
    out
}

/// Reads a typed path as this project's: `~` expanded, a relative path taken from `root`, and `None` for anything
/// outside it. Says whether what it names is a folder.
pub fn resolve(root: &Path, typed: &str) -> Option<(String, bool)> {
    let typed = typed.trim().trim_matches(['"', '\'']);
    if typed.is_empty() {
        return None;
    }
    let expanded = expand_home(typed);
    let candidate = if expanded.starts_with('/') || Path::new(&expanded).is_absolute() || expanded.len() > 1 && expanded.as_bytes()[1] == b':' {
        PathBuf::from(&expanded)
    } else {
        root.join(&expanded)
    };
    let root_abs = canonical_or_clean(root);
    let target = canonical_or_clean(&candidate);
    let root_text = root_abs.to_string_lossy().replace('\\', "/");
    let target_text = target.to_string_lossy().replace('\\', "/");
    if target_text != root_text && !target_text.starts_with(&format!("{root_text}/")) {
        return None;
    }
    let relative = if target_text == root_text {
        String::new()
    } else {
        target_text[root_text.len() + 1..].to_string()
    };
    let is_dir = target.is_dir();
    if !target.exists() {
        return None;
    }
    Some((relative, is_dir))
}

/// A path made absolute and with `.` and `..` taken out, without asking the disk (a file that is gone still resolves).
fn canonical_or_clean(path: &Path) -> PathBuf {
    let absolute = if path.is_absolute() {
        path.to_path_buf()
    } else {
        std::env::current_dir().map(|d| d.join(path)).unwrap_or_else(|_| path.to_path_buf())
    };
    let mut out = PathBuf::new();
    for part in absolute.components() {
        match part {
            std::path::Component::ParentDir => {
                out.pop();
            }
            std::path::Component::CurDir => {}
            other => out.push(other),
        }
    }
    out
}

fn expand_home(text: &str) -> String {
    if let Some(rest) = text.strip_prefix('~') {
        if let Ok(home) = std::env::var("HOME").or_else(|_| std::env::var("USERPROFILE")) {
            return format!("{home}{rest}");
        }
    }
    text.to_string()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn project() -> tempfile::TempDir {
        let dir = tempfile::tempdir().unwrap();
        std::fs::create_dir_all(dir.path().join("src/main/java")).unwrap();
        std::fs::write(dir.path().join("src/main/java/A.java"), "x").unwrap();
        std::fs::write(dir.path().join("pom.xml"), "<project/>").unwrap();
        dir
    }

    #[test]
    fn a_path_inside_the_project_is_read_relative_to_it() {
        let dir = project();
        let root = dir.path();
        assert_eq!(resolve(root, "src/main/java/A.java"), Some(("src/main/java/A.java".into(), false)));
        assert_eq!(resolve(root, "./src/main/java/A.java"), Some(("src/main/java/A.java".into(), false)));
        assert_eq!(resolve(root, "src"), Some(("src".into(), true)));
        assert_eq!(resolve(root, "."), Some((String::new(), true)));
    }

    #[test]
    fn a_path_outside_the_project_is_refused() {
        let dir = project();
        let root = dir.path();
        assert_eq!(resolve(root, "/etc/hosts"), None);
        assert_eq!(resolve(root, "../next-door"), None);
        // A sibling whose name merely starts with the project's.
        let sibling = format!("{}-sibling", root.display());
        assert_eq!(resolve(root, &sibling), None);
    }

    #[test]
    fn a_name_alone_finds_it_wherever_it_sits() {
        let dir = project();
        let root = dir.path();
        std::fs::create_dir_all(root.join("linksight-ws-dao/target/classes")).unwrap();
        std::fs::create_dir_all(root.join("linksight-ws-web/target")).unwrap();
        let entries = scan(root);
        let found = match_entries(&entries, "target");
        assert_eq!(found.first().map(String::as_str), Some("linksight-ws-dao/target/"), "{found:?}");
        assert!(found.contains(&"linksight-ws-web/target/".to_string()), "{found:?}");
        // Typed as a path, only that one.
        let one = match_entries(&entries, "linksight-ws-web/target");
        assert_eq!(one.first().map(String::as_str), Some("linksight-ws-web/target/"), "{one:?}");
        // A file found by name too.
        assert_eq!(match_entries(&entries, "A.java").first().map(String::as_str), Some("src/main/java/A.java"));
    }

    #[test]
    fn completions_name_what_the_folder_holds() {
        let dir = project();
        let root = dir.path();
        let all = completions(root, "");
        assert!(all.contains(&"src/".to_string()), "{all:?}");
        assert!(all.contains(&"pom.xml".to_string()), "{all:?}");
        assert_eq!(completions(root, "sr"), vec!["src/".to_string()]);
        assert_eq!(completions(root, "src/main/"), vec!["src/main/java/".to_string()]);
        assert!(completions(root, "zzz").is_empty());
    }
}
