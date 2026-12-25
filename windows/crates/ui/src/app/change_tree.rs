//! The flattened, collapsible tree of the Changes list and a commit's file list.

use std::collections::{BTreeMap, HashSet};

use super::one_folder::is_under;
use crate::core::git::{ChangeKind, FileChange};
use crate::core::lang::l;
use crate::core::util::natural_cmp;

#[derive(Clone, Debug, PartialEq)]
pub enum RowKind {
    /// A repository of a group, with its changes under it (#32).
    Repository { title: String, branch: Option<String>, count: usize },
    Group { title: String, count: usize },
    Directory { name: String, count: usize },
    File(FileChange),
}

/// One visible row: a repository or group header, a directory, or a file.
#[derive(Clone, Debug, PartialEq)]
pub struct ChangeRow {
    pub id: String,
    pub depth: usize,
    pub kind: RowKind,
    pub expanded: bool,
}

impl ChangeRow {
    pub fn file(&self) -> Option<&FileChange> {
        match &self.kind {
            RowKind::File(f) => Some(f),
            _ => None,
        }
    }

    /// A folder's row: its path, from the repository's top wherever the rows start.
    pub fn folder(&self) -> Option<&str> {
        match self.kind {
            RowKind::Directory { .. } => self.id.strip_prefix("d:").and_then(|rest| rest.split_once(':')).map(|(_, path)| path),
            _ => None,
        }
    }

    pub fn file_id(path: &str) -> String {
        format!("f:{path}")
    }

    /// A file's row: in the staging-area mode a file can be both staged and not (#35), a row in each list, so the
    /// staged one is told apart by a mark no path starts with.
    pub fn change_id(change: &FileChange) -> String {
        if change.is_staged() {
            format!("f:{STAGED_MARK}{}", change.path)
        } else {
            Self::file_id(&change.path)
        }
    }

    /// Whether `id` is `change`'s own row, as `change_id` names it.
    pub fn is_for(id: &str, change: &FileChange) -> bool {
        let Some(rest) = id.strip_prefix("f:") else { return false };
        match rest.strip_prefix(STAGED_MARK) {
            Some(path) => change.is_staged() && path == change.path,
            None => !change.is_staged() && rest == change.path,
        }
    }

    /// The path of a file row's id.
    pub fn path_of(id: &str) -> &str {
        let rest = id.strip_prefix("f:").unwrap_or(id);
        rest.strip_prefix(STAGED_MARK).unwrap_or(rest)
    }
}

const STAGED_MARK: char = '\u{1}';

/// Which group of the list a change is under: "staged" (#35), "unversioned" or "changes".
pub fn group_of(change: &FileChange) -> &'static str {
    if change.is_staged() {
        "staged"
    } else if change.kind == ChangeKind::Untracked {
        "unversioned"
    } else {
        "changes"
    }
}

#[derive(Default)]
struct Node {
    children: BTreeMap<String, Node>,
    files: Vec<FileChange>,
    total: usize,
}

/// `path` from the folder `from` on ("" for the repository's top), or the whole of it when it is elsewhere.
pub fn path_from<'a>(path: &'a str, from: &str) -> &'a str {
    if !from.is_empty() && is_under(from, path) {
        &path[from.len() + 1..]
    } else {
        path
    }
}

/// Whether a filter typed over a list keeps a file (`needle`: trimmed and in lower case). It is looked for in the path as
/// the list has it, from the folder `from` on.
pub fn passes(change: &FileChange, needle: &str, from: &str) -> bool {
    needle.is_empty() || path_from(&change.path, from).to_lowercase().contains(needle)
}

/// `rows_from` the repository's top.
pub fn rows(changes: &[FileChange], flat: bool, collapsed: &HashSet<String>, filter: &str, split_unversioned: bool) -> Vec<ChangeRow> {
    rows_from("", changes, flat, collapsed, filter, split_unversioned)
}

/// The rows of a list of changes, whose tree starts at the folder `from`: the way there, the same for every file, is not
/// drawn. What is elsewhere follows by its whole path.
/// `split_unversioned`: untracked files under their own "Unversioned Files" header.
pub fn rows_from(from: &str, changes: &[FileChange], flat: bool, collapsed: &HashSet<String>, filter: &str, split_unversioned: bool) -> Vec<ChangeRow> {
    let needle = filter.trim().to_lowercase();
    let visible: Vec<&FileChange> = changes.iter().filter(|c| passes(c, &needle, from)).collect();
    if !split_unversioned {
        return build(&visible, "c", 0, flat, collapsed, from);
    }
    // The staging-area mode (#35) lists what is staged first, then what is not.
    let groups = if changes.iter().any(|c| c.stage.is_some()) {
        vec![("staged", l("Staged", "已暂存")), ("changes", l("Unstaged", "未暂存")), ("unversioned", l("Unversioned Files", "未跟踪文件"))]
    } else {
        vec![("changes", l("Changes", "变更")), ("unversioned", l("Unversioned Files", "未跟踪文件"))]
    };
    grouped(&visible, groups, flat, collapsed, from, group_of)
}

/// The rows of two folders compared (#146): what differs, then what only one of them has.
pub fn side_rows(changes: &[FileChange], flat: bool, collapsed: &HashSet<String>, filter: &str) -> Vec<ChangeRow> {
    let visible = passing(changes, filter);
    let groups = vec![("differ", l("Different", "内容不同")), ("left", l("Only on the Left", "只在左侧")), ("right", l("Only on the Right", "只在右侧"))];
    grouped(&visible, groups, flat, collapsed, "", side_of)
}

fn passing<'a>(changes: &'a [FileChange], filter: &str) -> Vec<&'a FileChange> {
    let needle = filter.trim().to_lowercase();
    changes.iter().filter(|c| needle.is_empty() || c.path.to_lowercase().contains(&needle)).collect()
}

fn side_of(change: &FileChange) -> &'static str {
    match change.kind {
        ChangeKind::Deleted => "left",
        ChangeKind::Added => "right",
        _ => "differ",
    }
}

/// `files_for`, of the rows of `side_rows`: what the filter leaves out is not under them.
pub fn side_files_for(ids: &HashSet<String>, changes: &[FileChange], filter: &str) -> Vec<FileChange> {
    let rows = RowSet::new(ids);
    passing(changes, filter).into_iter().filter(|c| rows.holds_in(c, side_of(c))).cloned().collect()
}

fn grouped(
    visible: &[&FileChange],
    groups: Vec<(&str, String)>,
    flat: bool,
    collapsed: &HashSet<String>,
    from: &str,
    group: impl Fn(&FileChange) -> &'static str,
) -> Vec<ChangeRow> {
    let mut out = Vec::new();
    for (key, title) in groups {
        let list: Vec<&FileChange> = visible.iter().copied().filter(|c| group(c) == key).collect();
        if list.is_empty() {
            continue;
        }
        let id = format!("g:{key}");
        let expanded = !collapsed.contains(&id);
        out.push(ChangeRow { id, depth: 0, kind: RowKind::Group { title, count: list.len() }, expanded });
        if expanded {
            out.extend(build(&list, key, 1, flat, collapsed, from));
        }
    }
    out
}

fn by_name(a: &FileChange, b: &FileChange) -> std::cmp::Ordering {
    natural_cmp(a.name(), b.name())
}

fn build(changes: &[&FileChange], group: &str, depth: usize, flat: bool, collapsed: &HashSet<String>, from: &str) -> Vec<ChangeRow> {
    if flat {
        let mut sorted: Vec<&FileChange> = changes.to_vec();
        sorted.sort_by(|a, b| by_name(a, b));
        return sorted
            .into_iter()
            .map(|c| ChangeRow { id: ChangeRow::change_id(c), depth, kind: RowKind::File(c.clone()), expanded: true })
            .collect();
    }
    let mut out = Vec::new();
    let (inside, elsewhere): (Vec<&FileChange>, Vec<&FileChange>) = changes.iter().copied().partition(|c| from.is_empty() || is_under(from, &c.path));
    for (top, files) in [(from, inside), ("", elsewhere)] {
        let mut root = Node::default();
        for change in files {
            let mut node = &mut root;
            node.total += 1;
            let parts: Vec<&str> = path_from(&change.path, top).split('/').filter(|p| !p.is_empty()).collect();
            for part in &parts[..parts.len().saturating_sub(1)] {
                node = node.children.entry(part.to_string()).or_default();
                node.total += 1;
            }
            node.files.push(change.clone());
        }
        emit(&root, top, group, depth, collapsed, &mut out);
    }
    out
}

fn emit(node: &Node, path: &str, group: &str, depth: usize, collapsed: &HashSet<String>, out: &mut Vec<ChangeRow>) {
    let mut names: Vec<&String> = node.children.keys().collect();
    names.sort_by(|a, b| natural_cmp(a, b));
    for name in names {
        let mut child = &node.children[name];
        // Chains of single-child directories share one row ("app/src/main").
        let mut label = name.clone();
        let mut child_path = if path.is_empty() { name.clone() } else { format!("{path}/{name}") };
        while child.files.is_empty() && child.children.len() == 1 {
            let (only_name, only) = child.children.iter().next().unwrap();
            label = format!("{label}/{only_name}");
            child_path = format!("{child_path}/{only_name}");
            child = only;
        }
        let id = format!("d:{group}:{child_path}");
        let expanded = !collapsed.contains(&id);
        out.push(ChangeRow { id, depth, kind: RowKind::Directory { name: label, count: child.total }, expanded });
        if expanded {
            emit(child, &child_path, group, depth + 1, collapsed, out);
        }
    }
    let mut files: Vec<&FileChange> = node.files.iter().collect();
    files.sort_by(|a, b| by_name(a, b));
    for f in files {
        out.push(ChangeRow { id: ChangeRow::change_id(f), depth, kind: RowKind::File(f.clone()), expanded: true });
    }
}

/// Files in display order, ignoring what is collapsed.
pub fn ordered_files(changes: &[FileChange], flat: bool, filter: &str, split_unversioned: bool) -> Vec<FileChange> {
    ordered_files_from("", changes, flat, filter, split_unversioned)
}

/// The same, of a list that starts at the folder `from`.
pub fn ordered_files_from(from: &str, changes: &[FileChange], flat: bool, filter: &str, split_unversioned: bool) -> Vec<FileChange> {
    rows_from(from, changes, flat, &HashSet::new(), filter, split_unversioned).into_iter().filter_map(|r| r.file().cloned()).collect()
}

/// The files a set of rows stands for (file rows, and everything under folder and group rows), in the order of
/// `changes`, each once.
pub fn files_for<'a>(ids: &HashSet<String>, changes: impl IntoIterator<Item = &'a FileChange>) -> Vec<FileChange> {
    let rows = RowSet::new(ids);
    changes.into_iter().filter(|c| rows.holds(c)).cloned().collect()
}

/// A set of rows, to ask of each file whether it is one of them or under one.
pub struct RowSet<'a> {
    /// Staged or not (#35), and the path.
    files: HashSet<(bool, &'a str)>,
    groups: HashSet<&'a str>,
    folders: Vec<(&'a str, String)>,
}

impl<'a> RowSet<'a> {
    pub fn new(ids: impl IntoIterator<Item = &'a String>) -> Self {
        let mut set = RowSet { files: HashSet::new(), groups: HashSet::new(), folders: Vec::new() };
        for id in ids {
            if let Some(rest) = id.strip_prefix("f:") {
                set.files.insert((rest.starts_with(STAGED_MARK), ChangeRow::path_of(id)));
            } else if let Some(group) = id.strip_prefix("g:") {
                set.groups.insert(group);
            } else if let Some((group, dir)) = directory_id(id) {
                set.folders.push((group, format!("{dir}/")));
            }
        }
        set
    }

    pub fn holds(&self, change: &FileChange) -> bool {
        self.holds_in(change, group_of(change))
    }

    /// `holds`, in a list that has the change under `group`.
    fn holds_in(&self, change: &FileChange, group: &str) -> bool {
        if self.files.contains(&(change.is_staged(), change.path.as_str())) {
            return true;
        }
        // "c" is the single group of a commit's file list.
        self.groups.contains(group) || self.folders.iter().any(|(g, prefix)| (*g == group || *g == "c") && change.path.starts_with(prefix.as_str()))
    }
}

/// "d:<group>:<dir>" → (group, dir).
pub(super) fn directory_id(id: &str) -> Option<(&str, &str)> {
    let rest = id.strip_prefix("d:")?;
    rest.split_once(':')
}

/// Collapsed rows that hide `path`, so it can be revealed.
pub fn ancestors(path: &str, collapsed: &HashSet<String>) -> Vec<String> {
    collapsed
        .iter()
        .filter(|id| {
            if id.starts_with("g:") {
                return true;
            }
            directory_id(id).is_some_and(|(_, dir)| path.starts_with(&format!("{dir}/")))
        })
        .cloned()
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn fc(path: &str, kind: ChangeKind) -> FileChange {
        FileChange::new(path, None, kind)
    }

    #[test]
    fn compacts_and_groups() {
        let changes = vec![
            fc("app/src/main/A.kt", ChangeKind::Modified),
            fc("app/src/main/B.kt", ChangeKind::Added),
            fc("README.md", ChangeKind::Modified),
            fc("new.txt", ChangeKind::Untracked),
        ];
        let rows = rows(&changes, false, &HashSet::new(), "", true);
        let ids: Vec<&str> = rows.iter().map(|r| r.id.as_str()).collect();
        assert_eq!(ids, ["g:changes", "d:changes:app/src/main", "f:app/src/main/A.kt", "f:app/src/main/B.kt", "f:README.md", "g:unversioned", "f:new.txt"]);
        match &rows[1].kind {
            RowKind::Directory { name, count } => {
                assert_eq!(name, "app/src/main");
                assert_eq!(*count, 2);
            }
            _ => panic!(),
        }
        let picked = files_for(&["d:changes:app/src/main".to_string()].into_iter().collect(), &changes);
        assert_eq!(picked.len(), 2);
        let hidden = ancestors("app/src/main/A.kt", &["d:changes:app/src/main".to_string()].into_iter().collect());
        assert_eq!(hidden.len(), 1);
    }

    #[test]
    fn staging_mode_lists_staged_then_unstaged_with_rows_of_their_own() {
        use crate::core::git::Stage;
        let half = |path: &str, kind: ChangeKind, stage: Stage| {
            let mut c = fc(path, kind);
            c.stage = Some(stage);
            c
        };
        let changes = vec![
            half("a.txt", ChangeKind::Modified, Stage::Staged),
            half("a.txt", ChangeKind::Modified, Stage::Unstaged),
            half("new.txt", ChangeKind::Untracked, Stage::Unstaged),
        ];
        let ids: Vec<String> = rows(&changes, true, &HashSet::new(), "", true).into_iter().map(|r| r.id).collect();
        let staged_id = ChangeRow::change_id(&changes[0]);
        assert_eq!(ids, ["g:staged", staged_id.as_str(), "g:changes", "f:a.txt", "g:unversioned", "f:new.txt"]);
        assert_ne!(staged_id, "f:a.txt");
        assert_eq!(ChangeRow::path_of(&staged_id), "a.txt");
        let only = |id: &str| files_for(&HashSet::from([id.to_string()]), &changes).into_iter().map(|c| c.stage).collect::<Vec<_>>();
        assert_eq!(only("g:staged"), [Some(Stage::Staged)]);
        assert_eq!(only("f:a.txt"), [Some(Stage::Unstaged)]);
    }

}
