//! What a launch asks for (#27): the usual window, or a folder's repositories in a window of their own.

use crate::core::git::{self, FolderSelection};
use std::path::{Component, Path, PathBuf};

/// What a launch opens.
#[derive(Clone, Debug, PartialEq)]
pub enum Launch {
    /// The usual window; with a folder that holds no repository, which it says so of, or a file, which it opens as one
    /// dropped on it.
    Main(Option<PathBuf>),
    /// A folder's repositories in a window of their own.
    Single(SingleRepository),
    /// Two texts to compare, in a window of their own (#135); the files named to read them from, if any were (#174).
    Texts(Vec<PathBuf>),
    /// Two folders to compare, in a window of their own (#146); the ones named, if any were.
    Folders(Vec<PathBuf>),
}

/// What a launch with these arguments, in that working directory, opens (see `requested_path`). Looks for the
/// folder's repositories before there is a window: the one it is in, or those in it, `depth` levels down; the ones
/// inside those come once the window is up, as looking for them takes git a while. A file goes to the usual window,
/// which opens it as one dropped on it: with the repository it is in, or on its own, never with the repositories
/// beside it.
pub fn decide(args: &[String], cwd: Option<&Path>, home: Option<&Path>, inside: &[PathBuf], depth: usize) -> Launch {
    // The two that may be named after either argument.
    let named = |argument: &str| -> Option<Vec<PathBuf>> {
        let at = args.iter().position(|a| a == argument)?;
        let paths = args[at + 1..].iter().filter(|a| !a.starts_with('-')).map(|a| cwd.map_or_else(|| PathBuf::from(a), |cwd| cwd.join(a)));
        Some(paths.take(2).collect())
    };
    if let Some(files) = named(super::text_comparison::ARGUMENT) {
        return Launch::Texts(files);
    }
    if let Some(folders) = named(super::folder_comparison::ARGUMENT) {
        return Launch::Folders(folders);
    }
    let Some(folder) = requested_path(args, cwd, home, inside) else { return Launch::Main(None) };
    if folder.is_file() {
        return Launch::Main(Some(folder));
    }
    match SingleRepository::find(folder.clone(), depth) {
        Some(single) => Launch::Single(single),
        None => Launch::Main(Some(folder)),
    }
}

/// A window of one folder's repositories, opened from a terminal, the file manager or Open Folder in New Window. It
/// lists them alone, and leaves the project list, the main window's place and update checks to the main window.
#[derive(Clone, Debug, PartialEq)]
pub struct SingleRepository {
    /// The folder asked for.
    pub folder: PathBuf,
    pub selection: FolderSelection,
}

impl SingleRepository {
    pub fn find(folder: PathBuf, depth: usize) -> Option<SingleRepository> {
        let selection = git::select_folder(&folder, depth);
        let single = SingleRepository { folder, selection };
        (!single.roots().is_empty()).then_some(single)
    }

    fn roots(&self) -> &[PathBuf] {
        match &self.selection {
            FolderSelection::Repository(root) => std::slice::from_ref(root),
            FolderSelection::Group(roots) | FolderSelection::Worktrees(roots) => roots,
        }
    }

    /// The repositories the window lists: no more than a folder adds to the project list (#113), and whether some
    /// were left out (the search goes one past, to tell).
    pub fn listed(&self) -> (Vec<PathBuf>, bool) {
        let most = git::DISCOVERY_LIMIT;
        (self.roots().iter().take(most).cloned().collect(), self.roots().len() > most)
    }

    /// What tells this window from another folder's: the repository the folder is in (as git names it, whichever of
    /// its folders the launch was in, and whatever link led there), or the folder itself.
    pub fn identity(&self) -> &Path {
        match &self.selection {
            FolderSelection::Repository(root) => root,
            _ => &self.folder,
        }
    }

    /// The identity as a number, the same in every process that asks (a lock's and a window's name).
    pub fn key(&self) -> u64 {
        // FNV-1a.
        let mut hash: u64 = 0xcbf2_9ce4_8422_2325;
        for byte in norm(self.identity()).bytes() {
            hash ^= u64::from(byte);
            hash = hash.wrapping_mul(0x0100_0000_01b3);
        }
        hash
    }
}

/// A window's title: the file shown and its project, then, in a window of a folder holding several repositories, that
/// folder, so that the taskbar tells it from the window of one of them; a folder window with nothing selected names
/// what it opened.
pub fn window_title(file: Option<&str>, project: Option<&str>, single: Option<&SingleRepository>) -> String {
    let mut parts: Vec<String> = Vec::new();
    if let Some(project) = project {
        parts.extend(file.map(str::to_string));
        parts.push(project.to_string());
    }
    if let Some(single) = single {
        if !matches!(single.selection, FolderSelection::Repository(_)) || parts.is_empty() {
            parts.extend(single.identity().file_name().map(|name| name.to_string_lossy().into_owned()));
        }
    }
    parts.push("DiffCode".to_string());
    parts.join(" — ")
}

/// The folder a launch asks to open in a window of its own, or the file it asks to open: the first argument that is
/// not a flag, or else the working directory. Not a working directory a plain launch starts in: the home folder (where
/// the Run box and a new terminal start), a drive's root, or anywhere in `inside` (DiffCode's own folder; on Windows
/// also the system's and the desktop). A restart (`--relaunch`) comes back from its arguments alone.
pub fn requested_path(args: &[String], cwd: Option<&Path>, home: Option<&Path>, inside: &[PathBuf]) -> Option<PathBuf> {
    if let Some(arg) = args.iter().find(|a| !a.starts_with('-')) {
        let path = PathBuf::from(arg);
        let path = clean(&match cwd {
            Some(cwd) if path.is_relative() => cwd.join(path),
            _ => path,
        });
        return path.exists().then_some(path);
    }
    if args.iter().any(|a| a == "--relaunch") {
        return None;
    }
    let cwd = cwd?;
    if cwd.parent().is_none() || home.is_some_and(|h| norm(cwd) == norm(h)) || inside.iter().any(|p| is_within(cwd, p)) {
        return None;
    }
    Some(cwd.to_path_buf())
}

/// The path without its `.` parts, and with each `..` taking the part before it away.
fn clean(path: &Path) -> PathBuf {
    let mut out = PathBuf::new();
    for part in path.components() {
        match part {
            Component::CurDir => {}
            Component::ParentDir => {
                out.pop();
            }
            other => out.push(other),
        }
    }
    out
}

/// A path as compared here: forward slashes, no slash at the end, and on Windows in any case.
fn norm(path: &Path) -> String {
    let text = path.to_string_lossy().replace('\\', "/");
    let text = text.trim_end_matches('/');
    if cfg!(windows) { text.to_lowercase() } else { text.to_string() }
}

/// Whether `path` is `folder` or inside it.
fn is_within(path: &Path, folder: &Path) -> bool {
    let (path, folder) = (norm(path), norm(folder));
    !folder.is_empty() && (path == folder || path.starts_with(&format!("{folder}/")))
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A window of a folder holding more repositories than a folder adds lists that many, and says some were left out
    /// (#113).
    #[test]
    fn a_folders_window_lists_no_more_than_a_folder_adds() {
        let most = git::DISCOVERY_LIMIT;
        let base = PathBuf::from("/work");
        let many = SingleRepository { folder: base.clone(), selection: FolderSelection::Group((0..=most).map(|i| base.join(format!("svc-{i}"))).collect()) };
        let (listed, cut) = many.listed();
        assert_eq!((listed.len(), cut), (most, true));
        assert_eq!(listed[0], base.join("svc-0"));
        let few = SingleRepository { folder: base.clone(), selection: FolderSelection::Group(vec![base.join("app"), base.join("site")]) };
        assert_eq!(few.listed(), (vec![base.join("app"), base.join("site")], false));
    }

    /// The main window and a repository's window are titled by what is shown; a window of a folder holding several
    /// repositories adds the folder, and one with nothing selected names what it opened, by its last component alone.
    #[test]
    fn titles_tell_folder_windows_apart() {
        let base = PathBuf::from("/home/me/work");
        let holding = SingleRepository { folder: base.clone(), selection: FolderSelection::Group(vec![base.join("app"), base.join("site")]) };
        let inside = SingleRepository { folder: base.join("app/src"), selection: FolderSelection::Repository(base.join("app")) };
        assert_eq!(window_title(Some("README.md"), Some("app"), None), "README.md — app — DiffCode");
        assert_eq!(window_title(None, None, None), "DiffCode");
        assert_eq!(window_title(Some("README.md"), Some("app"), Some(&inside)), "README.md — app — DiffCode");
        assert_eq!(window_title(Some("README.md"), Some("app"), Some(&holding)), "README.md — app — work — DiffCode");
        assert_eq!(window_title(None, Some("site"), Some(&holding)), "site — work — DiffCode");
        assert_eq!(window_title(None, None, Some(&holding)), "work — DiffCode");
        // The repository, not the folder in it the launch was in.
        assert_eq!(window_title(None, None, Some(&inside)), "app — DiffCode");
        // A file is shown only with its project.
        assert_eq!(window_title(Some("README.md"), None, Some(&holding)), "work — DiffCode");
    }

    fn args(list: &[&str]) -> Vec<String> {
        list.iter().map(|s| s.to_string()).collect()
    }

    /// Asked to compare two texts (#135), it does, whatever folder it is started in.
    #[test]
    fn a_launch_can_ask_for_two_texts_to_compare() {
        let dir = tempfile::tempdir().unwrap();
        let ask = |a: &[&str]| decide(&args(a), Some(dir.path()), None, &[], 3);
        assert_eq!(ask(&[super::super::text_comparison::ARGUMENT]), Launch::Texts(vec![]));
        assert_eq!(ask(&[dir.path().to_str().unwrap(), "--compare-text"]), Launch::Texts(vec![]));
        assert!(!matches!(ask(&[]), Launch::Texts(_)));
        // Two files (#174), named from where the terminal is.
        let (old, new) = (dir.path().join("old.yml"), dir.path().join("new.yml"));
        assert_eq!(ask(&["--compare-text", old.to_str().unwrap(), "new.yml", "more"]), Launch::Texts(vec![old, new]));
    }

    #[test]
    fn a_launch_can_ask_for_two_folders_to_compare() {
        let dir = tempfile::tempdir().unwrap();
        let named = |a: &[&str]| match decide(&args(a), Some(dir.path()), None, &[], 3) {
            Launch::Folders(named) => named,
            _ => panic!("not asked for"),
        };
        let argument = super::super::folder_comparison::ARGUMENT;
        assert!(named(&[argument]).is_empty(), "both are picked in the window");
        // Named from where the terminal is.
        assert_eq!(named(&[argument, "old", "new"]), [dir.path().join("old"), dir.path().join("new")]);
    }

    /// A folder named on the command line, or the folder a terminal is in; not where a plain launch starts.
    #[test]
    fn a_launch_asks_for_the_folder_it_names_or_is_in() {
        let dir = tempfile::tempdir().unwrap();
        let home = dir.path().join("home");
        let repo = home.join("work").join("app");
        let own = dir.path().join("Programs").join("DiffCode");
        let desktop = home.join("Desktop");
        std::fs::create_dir_all(repo.join("src")).unwrap();
        std::fs::create_dir_all(own.join("bin")).unwrap();
        std::fs::create_dir_all(&desktop).unwrap();
        std::fs::write(repo.join("README.md"), "hi").unwrap();
        let inside = [own.clone(), desktop.clone()];
        let ask = |a: &[&str], cwd: &Path| requested_path(&args(a), Some(cwd), Some(&home), &inside);
        // Named: as given, relative to the working directory, a file too.
        assert_eq!(ask(&[repo.to_str().unwrap()], &home), Some(repo.clone()));
        assert_eq!(ask(&["app"], &home.join("work")), Some(home.join("work").join("app")));
        assert_eq!(ask(&["."], &repo), Some(repo.clone()));
        assert_eq!(ask(&[".."], &repo.join("src")), Some(repo.clone()));
        assert_eq!(ask(&["README.md"], &repo), Some(repo.join("README.md")));
        assert_eq!(ask(&["--relaunch", repo.to_str().unwrap()], &own), Some(repo.clone()));
        assert_eq!(ask(&["missing"], &home), None);
        // The folder a terminal or the file manager's address bar is in.
        assert_eq!(ask(&[], &repo.join("src")), Some(repo.join("src")));
        // Where a plain launch starts: the usual window.
        assert_eq!(ask(&[], &home), None);
        assert_eq!(ask(&[], &own), None);
        assert_eq!(ask(&[], &own.join("bin")), None);
        assert_eq!(ask(&[], &desktop), None);
        assert_eq!(ask(&[], Path::new("/")), None);
        assert_eq!(ask(&["--relaunch"], &repo), None);
        assert_eq!(requested_path(&[], None, Some(&home), &inside), None);
    }

    /// A window is known by the repository its folder is in, wherever in it the launch was; a plain folder by itself.
    #[test]
    fn a_window_is_known_by_its_repository() {
        let root = PathBuf::from("/work/app");
        let at_root = SingleRepository { folder: root.clone(), selection: FolderSelection::Repository(root.clone()) };
        let in_src = SingleRepository { folder: root.join("src"), selection: FolderSelection::Repository(root.clone()) };
        assert_eq!(at_root.identity(), root.as_path());
        assert_eq!(in_src.identity(), root.as_path());
        assert_eq!(at_root.key(), in_src.key());
        let plain = SingleRepository { folder: PathBuf::from("/work"), selection: FolderSelection::Group(vec![root.clone(), PathBuf::from("/work/site")]) };
        assert_eq!(plain.identity(), Path::new("/work"));
        assert_ne!(plain.key(), at_root.key());
    }

    /// A folder in a repository opens that repository; one holding repositories opens them; one with none, the
    /// usual window, which says so.
    #[test]
    fn a_launch_opens_the_repositories_the_folder_stands_for() {
        let dir = tempfile::tempdir().unwrap();
        let home = dir.path().join("home");
        let work = home.join("work");
        let app = work.join("app");
        let site = work.join("site");
        let empty = home.join("empty");
        for repo in [&app, &site] {
            std::fs::create_dir_all(repo.join("src")).unwrap();
            let status = std::process::Command::new(git::executable()).arg("init").arg("-q").current_dir(repo).status().unwrap();
            assert!(status.success());
        }
        std::fs::create_dir_all(&empty).unwrap();
        let open = |cwd: &Path| decide(&[], Some(cwd), Some(&home), &[], 3);
        let Launch::Single(single) = open(&app.join("src")) else { panic!("not a window of its own") };
        assert_eq!(single.roots().len(), 1);
        assert!(same(&single.roots()[0], &app), "{:?}", single.roots());
        assert!(same(single.identity(), &app));
        let Launch::Single(at_root) = open(&app) else { panic!("not a window of its own") };
        assert_eq!(at_root.key(), single.key());
        let Launch::Single(both) = open(&work) else { panic!("not a window of its own") };
        assert_eq!(both.roots(), vec![app.clone(), site.clone()]);
        assert_eq!(both.identity(), work.as_path());
        assert_eq!(open(&empty), Launch::Main(Some(empty.clone())));
        assert_eq!(open(&home.clone()), Launch::Main(None));
        // A file, in a repository or not, goes to the usual window, which opens it: not the repositories beside it.
        let notes = work.join("notes.md");
        std::fs::write(&notes, "# Notes\n").unwrap();
        std::fs::write(app.join("src").join("main.rs"), "fn main() {}\n").unwrap();
        let named = |file: &Path| decide(&args(&[file.to_str().unwrap()]), Some(&home), Some(&home), &[], 3);
        assert_eq!(named(&notes), Launch::Main(Some(notes.clone())));
        assert_eq!(named(&app.join("src").join("main.rs")), Launch::Main(Some(app.join("src").join("main.rs"))));
        // A folder inside a repository that holds repositories of its own opens them, as a plain folder does (#111).
        let outer = home.join("outer");
        let inner = outer.join("tools");
        for repo in [&outer, &inner.join("one"), &inner.join("two")] {
            std::fs::create_dir_all(repo).unwrap();
            let status = std::process::Command::new(git::executable()).arg("init").arg("-q").current_dir(repo).status().unwrap();
            assert!(status.success());
        }
        let Launch::Single(tools) = open(&inner) else { panic!("not a window of its own") };
        assert!(matches!(tools.selection, FolderSelection::Group(_)));
        assert_eq!(tools.roots(), vec![inner.join("one"), inner.join("two")]);
        let Launch::Single(plain) = open(&outer) else { panic!("not a window of its own") };
        assert!(matches!(plain.selection, FolderSelection::Repository(_)) && same(&plain.roots()[0], &outer));

        // A worktree group has its own window even if it contains just one worktree (#121).
        let group = outer.join("group");
        let linked = group.join("linked");
        git::run(&outer, ["-c", "user.name=t", "-c", "user.email=t@example.invalid", "commit", "--no-gpg-sign", "--allow-empty", "-m", "Initial"]).unwrap();
        git::run(&outer, ["worktree", "add", "--detach", "group/linked"]).unwrap();
        let Launch::Single(chosen) = open(&group) else { panic!("not a window of its own") };
        assert_eq!(chosen.identity(), group);
        assert!(!chosen.selection.looks_inside());
        let Launch::Single(alone) = open(&linked) else { panic!("not a window of its own") };
        assert!(!alone.selection.looks_inside());
        assert!(same(alone.identity(), &linked));
        assert_eq!(chosen.selection, FolderSelection::Worktrees(vec![linked]));
        assert_ne!(chosen.key(), plain.key());
    }

    /// Git names a temporary folder by its real path (macOS: /private/var for /var).
    fn same(a: &Path, b: &Path) -> bool {
        a.canonicalize().ok() == b.canonicalize().ok()
    }
}
