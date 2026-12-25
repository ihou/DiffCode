//! A repository's files as a tree, and the rows of it that are visible.

use std::cell::RefCell;
use std::collections::{HashMap, HashSet};
use std::path::PathBuf;
use std::time::SystemTime;

use crate::core::fuzzy::Ranked;
use crate::core::git::FileChange;
use crate::core::util::natural_cmp;

/// What the tree shows to the right of a file's name while File Details is on: how big the file is, when it was last
/// written, and when git last committed it.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct TreeDetail {
    pub size: u64,
    pub modified: SystemTime,
    /// `None` for a file git does not track, one last committed further back than the walk goes, or one whose commit
    /// times are still being read.
    pub committed: Option<SystemTime>,
}

/// One visible row of the project file tree.
#[derive(Clone, Debug, PartialEq)]
pub struct TreeRow {
    pub id: String,
    pub path: String,
    /// A file's name, or a directory's label ("app/src/main" for a chain of single-child directories).
    pub name: String,
    pub depth: usize,
    pub is_directory: bool,
    pub expanded: bool,
    pub change: Option<FileChange>,
    /// Changed files somewhere below this directory.
    pub changed_below: usize,
    /// Bytes of `path` the filter matched.
    pub positions: Vec<usize>,
    /// Left out by `.gitignore` (shown only with Show Ignored Files on).
    pub ignored: bool,
    /// Size, write time and last commit, shown beside the name while File Details is on.
    pub detail: Option<TreeDetail>,
}

impl TreeRow {
    pub fn file_id(path: &str) -> String {
        format!("f:{path}")
    }

    pub fn directory_id(path: &str) -> String {
        format!("d:{path}")
    }

    /// The path of the row this one hangs under ("" at the top level).
    pub fn parent_path(&self) -> &str {
        if self.path.len() > self.name.len() {
            &self.path[..self.path.len() - self.name.len() - 1]
        } else {
            ""
        }
    }
}

struct Directory {
    name: String,
    path: String,
    directories: Vec<usize>,
    files: Vec<u32>,
    sorted: bool,
    /// Ignored as a whole (and so is everything in it).
    ignored: bool,
    /// An ignored folder whose contents have not been read yet.
    needs_listing: bool,
}

impl Directory {
    fn new(name: &str, path: &str) -> Self {
        Directory { name: name.to_string(), path: path.to_string(), directories: Vec::new(), files: Vec::new(), sorted: false, ignored: false, needs_listing: false }
    }
}

/// Built once per file listing, off the main thread; directories are sorted the first time they are shown.
///
/// With ignored files shown (#24, #34), the ignored ones follow the others in `paths`, and a folder ignored as a whole
/// is one directory whose contents are read from disk the first time it is opened: `node_modules` lists nothing until
/// then.
pub struct FileTreeIndex {
    /// Tracked and untracked files, then the ignored ones (more of them as ignored folders are opened).
    paths: RefCell<Vec<String>>,
    set: RefCell<HashSet<String>>,
    dirs: RefCell<Vec<Directory>>,
    by_path: RefCell<HashMap<String, usize>>,
    /// The ignored files listed so far.
    ignored_files: RefCell<HashSet<String>>,
    /// Where the ignored files start in `paths`.
    ignored_from: usize,
    /// The ignored entries the index was built from, to tell when they change.
    ignored_listing: Vec<String>,
    /// The repository's folder, where ignored folders are read from.
    folder: Option<PathBuf>,
    /// Ignored folders read from disk so far.
    listed_folders: RefCell<Vec<usize>>,
}

fn name_of(path: &str) -> &str {
    path.rsplit_once('/').map_or(path, |(_, n)| n)
}

impl FileTreeIndex {
    /// `paths`: tracked and untracked files, as `git ls-files` lists them; `ignored`: ignored files, and folders ignored
    /// as a whole with a trailing slash (`git::list_ignored`); `folder`: the repository's, where ignored folders are
    /// read from when opened.
    pub fn new(mut paths: Vec<String>, ignored: Vec<String>, folder: Option<PathBuf>) -> Self {
        let mut dirs = vec![Directory::new("", "")];
        let mut by_path: HashMap<String, usize> = HashMap::new();
        by_path.insert(String::new(), 0);
        fn ensure(path: &str, dirs: &mut Vec<Directory>, by_path: &mut HashMap<String, usize>) -> usize {
            if let Some(&i) = by_path.get(path) {
                return i;
            }
            let (parent, name) = match path.rsplit_once('/') {
                Some((p, n)) => (ensure(p, dirs, by_path), n),
                None => (0, path),
            };
            let i = dirs.len();
            dirs.push(Directory::new(name, path));
            dirs[parent].directories.push(i);
            by_path.insert(path.to_string(), i);
            i
        }
        let ignored_from = paths.len();
        let mut ignored_files = HashSet::new();
        for entry in &ignored {
            match entry.strip_suffix('/') {
                Some(dir) => {
                    let i = ensure(dir, &mut dirs, &mut by_path);
                    dirs[i].ignored = true;
                    dirs[i].needs_listing = true;
                }
                None => {
                    ignored_files.insert(entry.clone());
                    paths.push(entry.clone());
                }
            }
        }
        // `git ls-files` lists a directory's files together: remembering the last one skips most lookups.
        let mut last_path = String::new();
        let mut last = 0;
        for (index, path) in paths.iter().enumerate() {
            let dir = path.rsplit_once('/').map_or("", |(d, _)| d);
            if dir != last_path {
                last = ensure(dir, &mut dirs, &mut by_path);
                last_path = dir.to_string();
            }
            dirs[last].files.push(index as u32);
        }
        let set = paths.iter().cloned().collect();
        FileTreeIndex {
            paths: RefCell::new(paths),
            set: RefCell::new(set),
            dirs: RefCell::new(dirs),
            by_path: RefCell::new(by_path),
            ignored_files: RefCell::new(ignored_files),
            ignored_from,
            ignored_listing: ignored,
            folder,
            listed_folders: RefCell::new(Vec::new()),
        }
    }

    fn contents(&self, path: &str) -> Vec<(String, PathBuf)> {
        let Some(folder) = &self.folder else { return Vec::new() };
        // One component at a time: a WSL project's `\\wsl.localhost\…` path is not one to hand a `/` to.
        let dir = path.split('/').filter(|c| !c.is_empty()).fold(folder.clone(), |dir, c| dir.join(c));
        let Ok(entries) = std::fs::read_dir(dir) else { return Vec::new() };
        entries.flatten().map(|e| (e.file_name().to_string_lossy().into_owned(), e.path())).filter(|(name, _)| name != ".git").collect()
    }

    /// Whether an ignored folder read from disk holds something else now: a file made or deleted in `build/` changes
    /// nothing git lists.
    pub fn listed_folders_changed(&self) -> bool {
        let dirs = self.dirs.borrow();
        let paths = self.paths.borrow();
        self.listed_folders.borrow().iter().any(|&i| {
            let mut known: HashSet<&str> = dirs[i].directories.iter().map(|&d| dirs[d].name.as_str()).collect();
            known.extend(dirs[i].files.iter().map(|&f| name_of(&paths[f as usize])));
            let now = self.contents(&dirs[i].path);
            now.len() != known.len() || now.iter().any(|(name, _)| !known.contains(name.as_str()))
        })
    }

    /// Whether the index was built from these listings.
    pub fn is_built_from(&self, paths: &[String], ignored: &[String]) -> bool {
        self.ignored_listing == ignored && self.paths.borrow()[..self.ignored_from] == *paths
    }

    /// Whether `folder` holds files git lists, and every one of them is in `untracked`: a folder "Add to .gitignore"
    /// may leave out as a whole.
    pub fn holds_only(&self, folder: &str, untracked: &std::collections::HashSet<&str>) -> bool {
        let prefix = format!("{folder}/");
        let paths = self.paths.borrow();
        let mut any = false;
        for p in paths[..self.ignored_from].iter().filter(|p| p.starts_with(&prefix)) {
            if !untracked.contains(p.as_str()) {
                return false;
            }
            any = true;
        }
        any
    }

    /// Whether `folder` holds a file git lists that is not in `gone`: one git tracks, for "Stop Tracking".
    pub fn holds_other_than(&self, folder: &str, gone: &std::collections::HashSet<&str>) -> bool {
        let prefix = format!("{folder}/");
        self.paths.borrow()[..self.ignored_from].iter().any(|p| p.starts_with(&prefix) && !gone.contains(p.as_str()))
    }

    /// The tracked and untracked files, without the ignored ones.
    pub fn listed_paths(&self) -> Vec<String> {
        self.paths.borrow()[..self.ignored_from].to_vec()
    }

    /// Every file listed so far, ignored ones included: what the filter searches.
    pub fn all_paths(&self) -> Vec<String> {
        self.paths.borrow().clone()
    }

    /// How many files are listed so far; grows as ignored folders are opened.
    pub fn path_count(&self) -> usize {
        self.paths.borrow().len()
    }

    pub fn contains(&self, path: &str) -> bool {
        self.set.borrow().contains(path)
    }

    /// Whether a listed file is an ignored one.
    /// Whether git ignores this path — itself, or because a folder above it is ignored (git names the folder, not each
    /// file below it: `target/` is ignored, not every `.class` in it).
    pub fn is_ignored_or_inside(&self, path: &str) -> bool {
        if self.ignored_files.borrow().contains(path) {
            return true;
        }
        let ignored = self.ignored_files.borrow();
        let mut candidate = path;
        while let Some(slash) = candidate.rfind('/') {
            candidate = &candidate[..slash];
            if ignored.contains(candidate) {
                return true;
            }
        }
        false
    }

    pub fn is_ignored_file(&self, path: &str) -> bool {
        self.ignored_files.borrow().contains(path)
    }

    fn is_ignored_index(&self, file: u32) -> bool {
        file as usize >= self.ignored_from
    }

    /// Reads an ignored folder's contents from disk, the first time it is opened.
    fn list_if_needed(&self, i: usize) {
        let path = {
            let mut dirs = self.dirs.borrow_mut();
            if !dirs[i].needs_listing {
                return;
            }
            dirs[i].needs_listing = false;
            dirs[i].sorted = false;
            dirs[i].path.clone()
        };
        self.listed_folders.borrow_mut().push(i);
        let entries = self.contents(&path);
        let mut dirs = self.dirs.borrow_mut();
        let mut paths = self.paths.borrow_mut();
        let mut set = self.set.borrow_mut();
        let mut by_path = self.by_path.borrow_mut();
        let mut ignored_files = self.ignored_files.borrow_mut();
        for (name, full) in entries {
            let child = format!("{path}/{name}");
            // A link to a folder opens like one; a broken link is a file that does not open.
            if std::fs::metadata(&full).is_ok_and(|m| m.is_dir()) {
                let d = dirs.len();
                let mut sub = Directory::new(&name, &child);
                sub.ignored = true;
                sub.needs_listing = true;
                dirs.push(sub);
                dirs[i].directories.push(d);
                by_path.insert(child, d);
            } else {
                dirs[i].files.push(paths.len() as u32);
                set.insert(child.clone());
                ignored_files.insert(child.clone());
                paths.push(child);
            }
        }
    }

    fn sort(&self, i: usize) {
        let mut dirs = self.dirs.borrow_mut();
        if dirs[i].sorted {
            return;
        }
        dirs[i].sorted = true;
        let mut subs = std::mem::take(&mut dirs[i].directories);
        subs.sort_by(|a, b| natural_cmp(&dirs[*a].name, &dirs[*b].name));
        dirs[i].directories = subs;
        let paths = self.paths.borrow();
        dirs[i].files.sort_by(|a, b| natural_cmp(name_of(&paths[*a as usize]), name_of(&paths[*b as usize])));
    }

    pub fn has_directory(&self, path: &str) -> bool {
        self.by_path.borrow().contains_key(path)
    }
}

/// `rows_from` the repository's top.
#[cfg(test)]
pub fn rows(index: &FileTreeIndex, expanded: &HashSet<String>, changes: &[FileChange]) -> Vec<TreeRow> {
    rows_from("", index, expanded, changes)
}

/// The rows visible with the `expanded` directories open, of what is in the folder `from` ("" for the repository's top):
/// none when there is no such folder.
pub fn rows_from(from: &str, index: &FileTreeIndex, expanded: &HashSet<String>, changes: &[FileChange]) -> Vec<TreeRow> {
    let Some(top) = index.by_path.borrow().get(from).copied() else { return Vec::new() };
    let mut by_path: HashMap<&str, &FileChange> = HashMap::new();
    let mut below: HashMap<&str, usize> = HashMap::new();
    for c in changes {
        by_path.insert(&c.path, c);
        let mut p = c.path.as_str();
        while let Some((dir, _)) = p.rsplit_once('/') {
            *below.entry(dir).or_default() += 1;
            p = dir;
        }
    }
    let mut out = Vec::new();
    emit(index, top, 0, expanded, &by_path, &below, &mut out);
    out
}

fn emit(
    index: &FileTreeIndex,
    dir: usize,
    depth: usize,
    expanded: &HashSet<String>,
    changes: &HashMap<&str, &FileChange>,
    below: &HashMap<&str, usize>,
    out: &mut Vec<TreeRow>,
) {
    index.list_if_needed(dir);
    index.sort(dir);
    let (subs, files) = {
        let dirs = index.dirs.borrow();
        (dirs[dir].directories.clone(), dirs[dir].files.clone())
    };
    for child in subs {
        // Fold "a" → "b" → "c" into one row when the middle directories hold nothing else. Never through an ignored
        // folder: what it holds is only known once it is opened, and the row must not change under the click.
        let (node, label, path, ignored) = {
            let dirs = index.dirs.borrow();
            let mut node = child;
            let mut label = dirs[child].name.clone();
            while !dirs[node].ignored && dirs[node].files.is_empty() && dirs[node].directories.len() == 1 {
                node = dirs[node].directories[0];
                label = format!("{label}/{}", dirs[node].name);
            }
            (node, label, dirs[node].path.clone(), dirs[node].ignored)
        };
        let open = expanded.contains(&path);
        out.push(TreeRow {
            id: TreeRow::directory_id(&path),
            changed_below: below.get(path.as_str()).copied().unwrap_or(0),
            path,
            name: label,
            depth,
            is_directory: true,
            expanded: open,
            change: None,
            positions: Vec::new(),
            ignored,
            detail: None,
        });
        if open {
            emit(index, node, depth + 1, expanded, changes, below, out);
        }
    }
    let paths = index.paths.borrow();
    for f in files {
        let path = &paths[f as usize];
        out.push(TreeRow {
            id: TreeRow::file_id(path),
            path: path.clone(),
            name: name_of(path).to_string(),
            depth,
            is_directory: false,
            expanded: false,
            change: changes.get(path.as_str()).map(|c| (*c).clone()),
            changed_below: 0,
            positions: Vec::new(),
            ignored: index.is_ignored_index(f),
            detail: None,
        });
    }
}

/// The flat list shown while a filter is typed: best matches first. `ignored` tells the ignored files.
pub fn match_rows(matches: &[Ranked], changes: &[FileChange], ignored: impl Fn(&str) -> bool) -> Vec<TreeRow> {
    let by_path: HashMap<&str, &FileChange> = changes.iter().map(|c| (c.path.as_str(), c)).collect();
    matches
        .iter()
        .map(|m| TreeRow {
            id: TreeRow::file_id(&m.path),
            path: m.path.clone(),
            name: name_of(&m.path).to_string(),
            depth: 0,
            is_directory: false,
            expanded: false,
            change: by_path.get(m.path.as_str()).map(|c| (*c).clone()),
            changed_below: 0,
            positions: m.positions.clone(),
            ignored: ignored(&m.path),
            detail: None,
        })
        .collect()
}

/// Rows of the file tree being dragged inside it, to move into the folder they are let go on (#81, #124).
#[derive(Clone, Debug)]
pub struct TreeDrag {
    pub project: super::project::ProjectId,
    pub rows: Vec<TreeRow>,
}

/// A file or folder of the tree going to another path in the same repository.
#[derive(Clone, Debug, PartialEq)]
pub struct TreeMove {
    pub path: String,
    pub destination: String,
    pub is_directory: bool,
}

/// What a right-click on `row`, a drag of it or a key acts on: every picked row when it is one of several (#124), in the
/// order they are shown, else that row alone. A picked row that is not shown now (its folder was closed, the filter leaves
/// it out) is not acted on.
pub fn targets(row: &TreeRow, picked: &HashSet<String>, rows: &[TreeRow]) -> Vec<TreeRow> {
    if picked.len() < 2 || !picked.contains(&row.id) {
        return vec![row.clone()];
    }
    rows.iter().filter(|r| picked.contains(&r.id)).cloned().collect()
}

/// `rows` without those inside a folder that is also among them: moving or deleting the folder takes them along.
pub fn outermost(rows: &[TreeRow]) -> Vec<TreeRow> {
    let folders: HashSet<&str> = rows.iter().filter(|r| r.is_directory).map(|r| r.path.as_str()).collect();
    rows.iter().filter(|r| !ancestors(&r.path).iter().any(|a| folders.contains(a.as_str()))).cloned().collect()
}

/// Where the dragged rows go when let go on `row`, those that would move.
pub fn drop_moves(dragged: &[TreeRow], row: &TreeRow) -> Vec<TreeMove> {
    let moves = dragged.iter().filter_map(|d| {
        drop_destination(&d.path, row).map(|destination| TreeMove { path: d.path.clone(), destination, is_directory: d.is_directory })
    });
    moves.collect()
}

/// Where `dragged` goes when let go on `row`: into it when it is a folder, else into the folder it is in. None where
/// it is already there, or for a folder dragged into itself.
pub fn drop_destination(dragged: &str, row: &TreeRow) -> Option<String> {
    let folder = if row.is_directory { row.path.as_str() } else { row.parent_path() };
    let name = dragged.rsplit('/').next().unwrap_or(dragged);
    let destination = if folder.is_empty() { name.to_string() } else { format!("{folder}/{name}") };
    let into_itself = folder == dragged || folder.starts_with(&format!("{dragged}/"));
    (destination != dragged && !into_itself).then_some(destination)
}

/// Every directory that must be open for `path` to show: "a", "a/b" for "a/b/File.kt".
pub fn ancestors(path: &str) -> Vec<String> {
    let mut out = Vec::new();
    let mut rest = path;
    while let Some((dir, _)) = rest.rsplit_once('/') {
        out.push(dir.to_string());
        rest = dir;
    }
    out.reverse();
    out
}

/// The directory rows above `index` that enclose it, outermost first.
pub fn enclosing(rows: &[TreeRow], index: usize) -> Vec<TreeRow> {
    if index >= rows.len() {
        return Vec::new();
    }
    let mut chain = Vec::new();
    let mut depth = rows[index].depth;
    let mut cursor = index as isize - 1;
    while depth > 0 && cursor >= 0 {
        let r = &rows[cursor as usize];
        if r.depth < depth {
            chain.push(r.clone());
            depth = r.depth;
        }
        cursor -= 1;
    }
    chain.reverse();
    chain
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn folds_single_child_directories() {
        let index = FileTreeIndex::new(vec!["a/b/c/File.kt".into(), "a/b/c/Other.kt".into(), "README.md".into(), "z/x.txt".into()], Vec::new(), None);
        let rows = rows(&index, &HashSet::new(), &[]);
        let names: Vec<&str> = rows.iter().map(|r| r.name.as_str()).collect();
        assert_eq!(names, ["a/b/c", "z", "README.md"]);
        let open: HashSet<String> = ["a/b/c".to_string()].into_iter().collect();
        let rows2 = super::rows(&index, &open, &[]);
        assert_eq!(rows2.len(), 5);
        assert_eq!(rows2[1].parent_path(), "a/b/c");
        assert_eq!(ancestors("a/b/File.kt"), ["a", "a/b"]);
    }

    /// Show Ignored Files (#24, #34): what git leaves out, dimmed in the tree, and ignored folders read when opened.
    #[test]
    fn ignored_files_show_and_ignored_folders_list_when_opened() {
        use crate::core::git;
        if !git::is_available() {
            return;
        }
        let dir = tempfile::tempdir().unwrap();
        let repo = dir.path();
        let write = |path: &str, text: &str| {
            let file = repo.join(path);
            std::fs::create_dir_all(file.parent().unwrap()).unwrap();
            std::fs::write(file, text).unwrap();
        };
        let run = |args: &[&str]| {
            let mut all = vec!["-c", "user.name=Test Author", "-c", "user.email=test@example.com", "-c", "commit.gpgsign=false"];
            all.extend_from_slice(args);
            git::cmd(repo, all).run().unwrap();
        };
        run(&["init", "-q", "-b", "main"]);
        write(".gitignore", ".env\nnode_modules/\n*.log\nbuild/\n");
        write("a.txt", "a\n");
        write("src/main.kt", "fun main() {}\n");
        run(&["add", "-A"]);
        run(&["commit", "-q", "-m", "Start"]);
        write("new.txt", "untracked\n");
        write(".env", "SECRET=1\n");
        write("node_modules/pkg/index.js", "module.exports = 1\n");
        write("node_modules/pkg/lib/util.js", "\n");
        write("logs/app.log", "log\n");
        write("src/debug.log", "log\n");
        write("build/out/Main.class", "\n");
        write("mixed/a.log", "log\n");
        write("mixed/b.txt", "untracked\n");
        std::fs::create_dir_all(repo.join("empty-build/build")).unwrap();

        let listed = git::list_files(repo);
        let ignored = git::list_ignored(repo);
        let mut sorted = ignored.clone();
        sorted.sort();
        // A folder an ignore pattern matches is one entry however much it holds, an empty one too. A folder that only
        // holds ignored files (logs) is not ignored itself: its files are listed, as is one in an untracked folder.
        assert_eq!(sorted, [".env", "build/", "empty-build/build/", "logs/app.log", "mixed/a.log", "node_modules/", "src/debug.log"]);

        // "~" marks an ignored row.
        let names = |rows: &[TreeRow]| -> Vec<String> {
            rows.iter().map(|r| format!("{}{}{}", "  ".repeat(r.depth), if r.ignored { "~" } else { "" }, r.name)).collect()
        };
        let index = FileTreeIndex::new(listed.clone(), ignored.clone(), Some(repo.to_path_buf()));
        assert_eq!(names(&rows(&index, &HashSet::new(), &[])), ["~build", "~empty-build/build", "logs", "mixed", "~node_modules", "src", "~.env", ".gitignore", "a.txt", "new.txt"]);
        assert!(index.is_built_from(&listed, &ignored));
        assert!(!index.is_built_from(&listed, &[".env".to_string()]));
        assert_eq!(index.listed_paths(), listed);

        // Opened, an ignored folder is read from disk; it keeps its own row (no "node_modules/pkg" chain), and what it
        // holds is ignored too. Files ignored next to others are in folders that are not.
        let open: HashSet<String> = ["node_modules", "node_modules/pkg", "src", "mixed", "logs"].iter().map(|s| s.to_string()).collect();
        let opened = rows(&index, &open, &[]);
        assert_eq!(
            names(&opened),
            ["~build", "~empty-build/build", "logs", "  ~app.log", "mixed", "  ~a.log", "  b.txt", "~node_modules", "  ~pkg", "    ~lib", "    ~index.js", "src", "  ~debug.log", "  main.kt", "~.env", ".gitignore", "a.txt", "new.txt"]
        );
        assert_eq!(opened[10].path, "node_modules/pkg/index.js");
        assert!(index.contains("node_modules/pkg/index.js"));
        assert!(index.is_ignored_file("node_modules/pkg/index.js"));
        assert_eq!(index.path_count(), index.all_paths().len());
        assert!(index.all_paths().contains(&"node_modules/pkg/index.js".to_string()));

        // A file made in an opened ignored folder changes nothing git lists; the folder is read again to notice.
        assert!(!index.listed_folders_changed());
        write("node_modules/pkg/added.js", "\n");
        assert!(index.listed_folders_changed());

        // Without them the tree is as it was.
        let plain = FileTreeIndex::new(listed, Vec::new(), None);
        assert_eq!(names(&rows(&plain, &HashSet::new(), &[])), ["mixed", "src", ".gitignore", "a.txt", "new.txt"]);
    }
}
