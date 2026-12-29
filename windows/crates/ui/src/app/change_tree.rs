//! The flattened, collapsible tree of the Changes list and a commit's file list.

use std::collections::{BTreeMap, HashSet};

use super::file_filter::{FileFilter, Finder};
use super::one_folder::is_under;
use crate::core::apart_kind::ApartKind;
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

/// How a list of changed files is laid out: one row each, a tree of folders, or under the repository's modules.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Grouping {
    Directory,
    Flat,
    Module,
}

impl Grouping {
    pub fn is_flat(self) -> bool {
        matches!(self, Grouping::Flat)
    }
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

/// `group_of`, in a list that may set files apart: "tests", or in the staging-area mode "staged.tests" and the like.
pub fn group_in(change: &FileChange, files_apart: bool) -> &'static str {
    let group = group_of(change);
    match files_apart.then(|| ApartKind::of(change)).flatten() {
        Some(kind) => apart_group(if change.stage.is_some() { group } else { "" }, kind),
        None => group,
    }
}

/// The group of what is set apart in one of the staging-area mode's lists, or in the whole list ("").
fn apart_group(list: &str, kind: ApartKind) -> &'static str {
    match (list, kind) {
        ("staged", ApartKind::Tests) => "staged.tests",
        ("staged", ApartKind::Images) => "staged.images",
        ("changes", ApartKind::Tests) => "changes.tests",
        ("changes", ApartKind::Images) => "changes.images",
        ("unversioned", ApartKind::Tests) => "unversioned.tests",
        ("unversioned", ApartKind::Images) => "unversioned.images",
        (_, ApartKind::Tests) => "tests",
        (_, ApartKind::Images) => "images",
    }
}

fn title_of(kind: ApartKind) -> String {
    match kind {
        ApartKind::Tests => l("Tests", "测试代码"),
        ApartKind::Images => l("Images", "图片资源"),
    }
}

/// The headers of the files set apart, folded until they are opened: in the usual lists, and at the end of each of the
/// staging-area mode's.
pub fn apart_headers() -> HashSet<String> {
    let lists = ["", "staged", "changes", "unversioned"];
    lists.iter().flat_map(|list| ApartKind::ALL.map(|kind| format!("g:{}", apart_group(list, kind)))).collect()
}

/// What the header "g:<group>" is over, if it is one of `apart_headers`.
pub fn apart_kind(group: &str) -> Option<ApartKind> {
    match group.rsplit('.').next() {
        Some("tests") => Some(ApartKind::Tests),
        Some("images") => Some(ApartKind::Images),
        _ => None,
    }
}

/// `apart_kind`, of a row's id.
pub fn header_kind(row: &str) -> Option<ApartKind> {
    row.strip_prefix("g:").and_then(apart_kind)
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

/// Whether a filter typed over a list keeps a file. It goes by the path as the list has it, from the folder `from` on.
pub fn passes(change: &FileChange, filter: &Finder, from: &str) -> bool {
    filter.keeps(path_from(&change.path, from))
}

/// `rows_from` the repository's top.
pub fn rows(changes: &[FileChange], flat: bool, collapsed: &HashSet<String>, filter: &FileFilter, split_unversioned: bool) -> Vec<ChangeRow> {
    rows_from("", changes, of_flat(flat), collapsed, filter, split_unversioned, false)
}

/// The rows of a list of changes, whose tree starts at the folder `from`: the way there, the same for every file, is not
/// drawn. What is elsewhere follows by its whole path.
/// `split_unversioned`: untracked files under their own "Unversioned Files" header.
/// `files_apart`: the tests and the images come last, each under a header of their own (`FilesApart`). In the staging-area
/// mode each of its lists has them at its own end, as what a commit takes is what is under "Staged".
pub fn rows_from(
    from: &str,
    changes: &[FileChange],
    grouping: Grouping,
    collapsed: &HashSet<String>,
    filter: &FileFilter,
    split_unversioned: bool,
    files_apart: bool,
) -> Vec<ChangeRow> {
    let visible = passing(changes, filter, from);
    // The files of a list that stay in it, then those set apart.
    let divided = |files: &[&FileChange], key: &str, list: &str, depth: usize| {
        let (others, apart): (Vec<_>, Vec<_>) =
            files.iter().map(|c| (*c, files_apart.then(|| ApartKind::of(c)).flatten())).partition(|(_, kind)| kind.is_none());
        let others: Vec<&FileChange> = others.into_iter().map(|(c, _)| c).collect();
        let mut rows = build(&others, key, depth, grouping, collapsed, from);
        for kind in ApartKind::ALL {
            let (key, files) = (apart_group(list, kind), apart.iter().filter(|(_, k)| *k == Some(kind)).map(|(c, _)| *c).collect::<Vec<_>>());
            rows.extend(section(key, title_of(kind), &files, depth, collapsed, || build(&files, key, depth + 1, grouping, collapsed, from)));
        }
        rows
    };
    if !split_unversioned {
        return divided(&visible, "c", "", 0);
    }
    // The staging-area mode (#35) lists what is staged first, then what is not.
    let staging = changes.iter().any(|c| c.stage.is_some());
    let mut groups = if staging {
        vec![("staged", l("Staged", "已暂存")), ("changes", l("Unstaged", "未暂存")), ("unversioned", l("Unversioned Files", "未跟踪文件"))]
    } else {
        vec![("changes", l("Changes", "变更")), ("unversioned", l("Unversioned Files", "未跟踪文件"))]
    };
    if !files_apart || !staging {
        if files_apart {
            groups.extend(ApartKind::ALL.map(|kind| (apart_group("", kind), title_of(kind))));
        }
        return grouped(&visible, groups, grouping, collapsed, from, |c| group_in(c, files_apart));
    }
    let mut out = Vec::new();
    for (key, title) in groups {
        let list: Vec<&FileChange> = visible.iter().copied().filter(|c| group_of(c) == key).collect();
        out.extend(section(key, title, &list, 0, collapsed, || divided(&list, key, key, 1)));
    }
    out
}

/// The rows of two folders compared (#146): what differs, then what only one of them has.
pub fn of_flat(flat: bool) -> Grouping {
    if flat { Grouping::Flat } else { Grouping::Directory }
}

pub fn side_rows(changes: &[FileChange], flat: bool, collapsed: &HashSet<String>, filter: &FileFilter) -> Vec<ChangeRow> {
    let visible = passing(changes, filter, "");
    let groups = vec![("differ", l("Different", "内容不同")), ("left", l("Only on the Left", "只在左侧")), ("right", l("Only on the Right", "只在右侧"))];
    grouped(&visible, groups, of_flat(flat), collapsed, "", side_of)
}

/// The files a filter typed over their list keeps.
pub fn passing<'a>(changes: &'a [FileChange], filter: &FileFilter, from: &str) -> Vec<&'a FileChange> {
    let finder = filter.finder();
    changes.iter().filter(|c| passes(c, &finder, from)).collect()
}

fn side_of(change: &FileChange) -> &'static str {
    match change.kind {
        ChangeKind::Deleted => "left",
        ChangeKind::Added => "right",
        _ => "differ",
    }
}

/// `files_for`, of the rows of `side_rows`: what the filter leaves out is not under them.
pub fn side_files_for(ids: &HashSet<String>, changes: &[FileChange], filter: &FileFilter) -> Vec<FileChange> {
    let rows = RowSet::new(ids, false);
    passing(changes, filter, "").into_iter().filter(|c| rows.holds_in(c, side_of(c))).cloned().collect()
}

fn grouped(
    visible: &[&FileChange],
    groups: Vec<(&str, String)>,
    grouping: Grouping,
    collapsed: &HashSet<String>,
    from: &str,
    group: impl Fn(&FileChange) -> &'static str,
) -> Vec<ChangeRow> {
    let mut out = Vec::new();
    for (key, title) in groups {
        let list: Vec<&FileChange> = visible.iter().copied().filter(|c| group(c) == key).collect();
        out.extend(section(key, title, &list, 0, collapsed, || build(&list, key, 1, grouping, collapsed, from)));
    }
    out
}

/// The header of some files, with `rows` under it unless it is folded; nothing for no files.
fn section(
    key: &str,
    title: String,
    files: &[&FileChange],
    depth: usize,
    collapsed: &HashSet<String>,
    rows: impl FnOnce() -> Vec<ChangeRow>,
) -> Vec<ChangeRow> {
    if files.is_empty() {
        return Vec::new();
    }
    let id = format!("g:{key}");
    let expanded = !collapsed.contains(&id);
    let mut out = vec![ChangeRow { id, depth, kind: RowKind::Group { title, count: files.len() }, expanded }];
    if expanded {
        out.extend(rows());
    }
    out
}

fn by_name(a: &FileChange, b: &FileChange) -> std::cmp::Ordering {
    natural_cmp(a.name(), b.name())
}

fn build(changes: &[&FileChange], group: &str, depth: usize, grouping: Grouping, collapsed: &HashSet<String>, from: &str) -> Vec<ChangeRow> {
    if grouping == Grouping::Module {
        return build_modules(changes, group, depth, collapsed);
    }
    let flat = grouping.is_flat();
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

/// The files under the repository's modules: the first folder of a path is the module, a file at the root sits under the
/// repository itself. Inside a module the files are listed one by one — what was done to a module, not where.
fn build_modules(changes: &[&FileChange], group: &str, depth: usize, collapsed: &HashSet<String>) -> Vec<ChangeRow> {
    let mut groups: Vec<(String, Vec<&FileChange>)> = Vec::new();
    for change in changes {
        let module = if change.path.contains('/') { change.path.split('/').next().unwrap_or("").to_string() } else { String::new() };
        match groups.iter_mut().find(|(name, _)| *name == module) {
            Some((_, files)) => files.push(change),
            None => groups.push((module, vec![change])),
        }
    }
    groups.sort_by(|a, b| natural_cmp(&a.0, &b.0));
    let mut out = Vec::new();
    for (module, mut files) in groups {
        files.sort_by(|a, b| by_name(a, b));
        // The section a module sits in is part of its id: "changes" and "unversioned" both hold such a header.
        let id = format!("{group}.m:{module}");
        let expanded = !collapsed.contains(&id);
        let title = if module.is_empty() { l("Repository root", "仓库根目录").to_string() } else { module.clone() };
        out.push(ChangeRow { id: id.clone(), depth, kind: RowKind::Group { title, count: files.len() }, expanded });
        if expanded {
            for change in files {
                out.push(ChangeRow { id: ChangeRow::change_id(change), depth: depth + 1, kind: RowKind::File(change.clone()), expanded: true });
            }
        }
    }
    out
}

/// The keys of every group a list of files would have, so that a caller can close them all without laying the list out.
pub fn group_keys(changes: &[FileChange], grouping: Grouping) -> Vec<String> {
    let mut keys = Vec::new();
    match grouping {
        Grouping::Flat => {}
        Grouping::Module => {
            for change in changes {
                let module = if change.path.contains('/') { change.path.split('/').next().unwrap_or("").to_string() } else { String::new() };
                let key = format!("m:{module}");
                if !keys.contains(&key) {
                    keys.push(key);
                }
            }
        }
        Grouping::Directory => {
            for change in changes {
                let mut path = String::new();
                let parts: Vec<&str> = change.path.split('/').collect();
                for part in &parts[..parts.len().saturating_sub(1)] {
                    if !path.is_empty() {
                        path.push('/');
                    }
                    path.push_str(part);
                    if !keys.contains(&path) {
                        keys.push(path.clone());
                    }
                }
            }
        }
    }
    keys
}

/// Every row of a list that can be folded, so that a caller can open or close them all.
pub fn foldable_ids(rows: &[ChangeRow]) -> Vec<String> {
    rows.iter().filter(|row| matches!(row.kind, RowKind::Directory { .. } | RowKind::Group { .. })).map(|row| row.id.clone()).collect()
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
pub fn ordered_files(changes: &[FileChange], flat: bool, filter: &FileFilter, split_unversioned: bool) -> Vec<FileChange> {
    ordered_files_from("", changes, flat, filter, split_unversioned, false)
}

/// The same, of a list that starts at the folder `from`.
pub fn ordered_files_from(from: &str, changes: &[FileChange], flat: bool, filter: &FileFilter, split_unversioned: bool, files_apart: bool) -> Vec<FileChange> {
    rows_from(from, changes, of_flat(flat), &HashSet::new(), filter, split_unversioned, files_apart).into_iter().filter_map(|r| r.file().cloned()).collect()
}

/// The files a set of rows stands for (file rows, and everything under folder and group rows), in the order of
/// `changes`, each once.
pub fn files_for<'a>(ids: &HashSet<String>, changes: impl IntoIterator<Item = &'a FileChange>, files_apart: bool) -> Vec<FileChange> {
    let rows = RowSet::new(ids, files_apart);
    changes.into_iter().filter(|c| rows.holds(c)).cloned().collect()
}

/// A set of rows, to ask of each file whether it is one of them or under one.
pub struct RowSet<'a> {
    /// Staged or not (#35), and the path.
    files: HashSet<(bool, &'a str)>,
    groups: HashSet<&'a str>,
    folders: Vec<(&'a str, String)>,
    /// A module's header: the section it is in, and the module (its first folder, "" for a file at the root).
    modules: Vec<(&'a str, &'a str)>,
    files_apart: bool,
}

impl<'a> RowSet<'a> {
    pub fn new(ids: impl IntoIterator<Item = &'a String>, files_apart: bool) -> Self {
        let mut set = RowSet { files: HashSet::new(), groups: HashSet::new(), folders: Vec::new(), modules: Vec::new(), files_apart };
        for id in ids {
            if let Some(rest) = id.strip_prefix("f:") {
                set.files.insert((rest.starts_with(STAGED_MARK), ChangeRow::path_of(id)));
            } else if let Some(group) = id.strip_prefix("g:") {
                set.groups.insert(group);
            } else if let Some((group, module)) = module_id(id) {
                set.modules.push((group, module));
            } else if let Some((group, dir)) = directory_id(id) {
                set.folders.push((group, format!("{dir}/")));
            }
        }
        set
    }

    pub fn holds(&self, change: &FileChange) -> bool {
        // Files alone are asked for most, of every change at every frame: no need to know their groups then.
        if self.groups.is_empty() && self.folders.is_empty() && self.modules.is_empty() {
            return self.is_picked(change);
        }
        self.holds_in(change, group_in(change, self.files_apart))
    }

    fn is_picked(&self, change: &FileChange) -> bool {
        self.files.contains(&(change.is_staged(), change.path.as_str()))
    }

    /// `holds`, in a list that has the change under `group`.
    fn holds_in(&self, change: &FileChange, group: &str) -> bool {
        if self.is_picked(change) || self.groups.contains(group) {
            return true;
        }
        let is_apart = self.files_apart && apart_kind(group).is_some();
        // The staging-area mode's lists hold what is set apart at their ends too.
        let in_list = || is_apart && group.split_once('.').is_some_and(|(list, _)| self.groups.contains(list));
        // "c" is the single group of a commit's file list.
        let in_folder = |(g, prefix): &(&str, String)| (*g == group || *g == "c" && !is_apart) && change.path.starts_with(prefix.as_str());
        let in_module = |(g, module): &(&str, &str)| {
            *g == group
                && if module.is_empty() {
                    !change.path.contains('/')
                } else {
                    change.path.starts_with(&format!("{module}/"))
                }
        };
        in_list() || self.folders.iter().any(in_folder) || self.modules.iter().any(in_module)
    }
}

/// "d:<group>:<dir>" → (group, dir).
/// A module's header id: "<section>.m:<module>".
pub fn module_id(id: &str) -> Option<(&str, &str)> {
    id.split_once(".m:")
}

pub(super) fn directory_id(id: &str) -> Option<(&str, &str)> {
    let rest = id.strip_prefix("d:")?;
    rest.split_once(':')
}

/// Collapsed rows that hide `path`, so it can be revealed. The header of a kind set apart hides that kind alone.
pub fn ancestors(path: &str, collapsed: &HashSet<String>, kind: Option<ApartKind>) -> Vec<String> {
    collapsed
        .iter()
        .filter(|id| {
            if id.starts_with("g:") {
                return header_kind(id).is_none_or(|of| kind == Some(of));
            }
            directory_id(id).is_some_and(|(_, dir)| path.starts_with(&format!("{dir}/")))
        })
        .cloned()
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A module's header stands for the files under it — the tick beside it needs them.
    #[test]
    fn a_modules_header_holds_its_own_files() {
        let changes = vec![
            fc("linksight-ws-sql/A.java", ChangeKind::Modified),
            fc("linksight-ws-sql/B.java", ChangeKind::Modified),
            fc("linksight-ws-web/A.java", ChangeKind::Modified),
            fc("root.md", ChangeKind::Modified),
        ];
        let ids: HashSet<String> = ["changes.m:linksight-ws-sql".to_string()].into_iter().collect();
        let files: Vec<String> = files_for(&ids, &changes, false).into_iter().map(|c| c.path).collect();
        assert_eq!(files, ["linksight-ws-sql/A.java", "linksight-ws-sql/B.java"]);
        let root: HashSet<String> = ["changes.m:".to_string()].into_iter().collect();
        assert_eq!(files_for(&root, &changes, false).len(), 1);
    }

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
        let rows = rows(&changes, false, &HashSet::new(), &"".into(), true);
        let ids: Vec<&str> = rows.iter().map(|r| r.id.as_str()).collect();
        assert_eq!(ids, ["g:changes", "d:changes:app/src/main", "f:app/src/main/A.kt", "f:app/src/main/B.kt", "f:README.md", "g:unversioned", "f:new.txt"]);
        match &rows[1].kind {
            RowKind::Directory { name, count } => {
                assert_eq!(name, "app/src/main");
                assert_eq!(*count, 2);
            }
            _ => panic!(),
        }
        let picked = files_for(&["d:changes:app/src/main".to_string()].into_iter().collect(), &changes, false);
        assert_eq!(picked.len(), 2);
        let hidden = ancestors("app/src/main/A.kt", &["d:changes:app/src/main".to_string()].into_iter().collect(), None);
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
        let ids: Vec<String> = rows(&changes, true, &HashSet::new(), &"".into(), true).into_iter().map(|r| r.id).collect();
        let staged_id = ChangeRow::change_id(&changes[0]);
        assert_eq!(ids, ["g:staged", staged_id.as_str(), "g:changes", "f:a.txt", "g:unversioned", "f:new.txt"]);
        assert_ne!(staged_id, "f:a.txt");
        assert_eq!(ChangeRow::path_of(&staged_id), "a.txt");
        let only = |id: &str| files_for(&HashSet::from([id.to_string()]), &changes, false).into_iter().map(|c| c.stage).collect::<Vec<_>>();
        assert_eq!(only("g:staged"), [Some(Stage::Staged)]);
        assert_eq!(only("f:a.txt"), [Some(Stage::Unstaged)]);
    }

}
