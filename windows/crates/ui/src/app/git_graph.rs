//! The Git graph: the repository's branches and tags, and the commit graph of whichever is picked. It drops down from a
//! branch, or is docked over the list and the viewer (#165).
//!
//! Read when it opens; docked, also when git's state has changed.

use std::collections::{HashMap, HashSet};
use std::path::PathBuf;
use std::sync::atomic::{AtomicU64, Ordering};
use std::rc::Rc;
use std::sync::Arc;
use std::time::{Duration, Instant};

use super::change_tree::ChangeRow;
use super::listing::Versioned;
use super::patch_actions::PatchSource;
use super::project::{ProjectId, ProjectTab};
use super::settings::{BranchDoubleClick, BranchFolds};
use super::{App, MenuItem, Popup};
use crate::core::git::{self, Commit, FileChange, LogAuthor};
use crate::core::history::{self, GitRef, GraphRow, RefKind, RefLabel};
use crate::core::apart_kind::ApartMix;
use crate::core::{commit_places, ref_edits};
use crate::core::lang::l;
use crate::core::lf;
use crate::geom::Point;
use crate::icons::Icon;
use crate::layout::Region;
use crate::text_field::TextField;
use crate::widgets::Scroll;

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum GraphScope {
    All,
    /// HEAD, for a detached checkout that no branch row stands for.
    Head,
    /// Full ref names: one branch or tag picked, or several, Ctrl+clicked in the branch list (#73).
    Refs(Vec<String>),
}

#[derive(Clone, Debug, PartialEq)]
pub enum BranchRowKind {
    Section { key: &'static str, title: String, count: usize, expanded: bool },
    Group { key: String, title: String, count: usize, expanded: bool },
    Scope { scope: GraphScope, title: String, icon: Icon },
    Ref(GitRef),
}

#[derive(Clone, Debug, PartialEq)]
pub struct BranchRow {
    pub id: String,
    pub kind: BranchRowKind,
    pub depth: usize,
    pub full_name: bool,
}

/// The branch list's rows and their ids, kept from one frame to the next while what they were made from is the same: a
/// repository can have thousands of branches, and a docked graph is drawn with everything else in the window.
pub struct BranchListing {
    pub rows: Vec<BranchRow>,
    pub ids: Vec<String>,
}

#[derive(PartialEq)]
struct BranchListingKey {
    refs: u64,
    recent_checkouts: Vec<String>,
    filter: String,
    collapsed_sections: HashSet<&'static str>,
    expanded_paths: HashSet<String>,
    favorite_overrides: HashMap<String, bool>,
    chinese: bool,
}

/// Disambiguated short names may include "heads/" or "tags/"; those are not user path segments.
fn ref_path(r: &GitRef) -> &str {
    let prefix = match r.kind {
        RefKind::Local => "refs/heads/",
        RefKind::Remote => "refs/remotes/",
        RefKind::Tag => "refs/tags/",
    };
    r.name.strip_prefix(prefix).unwrap_or(&r.short_name)
}

impl BranchRow {
    pub fn is_selectable(&self) -> bool {
        !matches!(self.kind, BranchRowKind::Section { .. } | BranchRowKind::Group { .. })
    }
}

pub const PAGE_SIZE: usize = 400;
/// The most commits the graph loads; the Log, with its search, is the place for older history.
pub const MAX_COMMITS: usize = 1200;
/// How many of the scope's newest commits the search looks through, whole messages and all (#78).
pub const SEARCH_LIMIT: usize = 20_000;
/// How many recently checked-out local branches the Recent section lists.
pub const MAX_RECENT_BRANCHES: usize = 5;

/// What the pane on the right shows of the selected commit (#77): its whole message and the files it changed.
pub struct GraphDetails {
    pub hash: String,
    pub message: String,
    pub files: Versioned<Vec<FileChange>>,
    /// The branches that hold it (#82), local ones first; None while they are read.
    pub branches: Option<Vec<String>>,
    /// Whether there are files to set apart among others (`FilesApart`).
    pub is_mixed: bool,
}

/// What was read of a project's branches when its graph was last open: shown at once when it opens again, until they
/// have been read anew (#162).
#[derive(Default)]
pub struct ReadBranches {
    refs: Versioned<Vec<GitRef>>,
    recent_checkouts: Vec<String>,
    checked_out: HashSet<String>,
    remote_urls: HashMap<String, String>,
    unpushed: HashSet<String>,
    on_github: bool,
}

/// Of how many projects the branches are kept, those looked at last.
const KEPT_BRANCHES: usize = 10;

pub struct GitGraph {
    pub project: Option<ProjectId>,
    pub scope: GraphScope,
    pub refs: Versioned<Vec<GitRef>>,
    /// Local branch names checked out most recently (newest first), from HEAD's reflog.
    pub recent_checkouts: Vec<String>,
    /// The branches checked out in the repository's work trees ("refs/heads/x"), read with `refs`.
    pub checked_out: HashSet<String>,
    /// The repository's remotes and where each is ("origin" → its URL), read with `refs`, for the branches' menus.
    pub remote_urls: HashMap<String, String>,
    /// The commits on no remote yet (#82), read with `refs`.
    pub unpushed: HashSet<String>,
    /// A remote is on github.com, which has the authors' pictures (#82).
    pub on_github: bool,
    pub rows: Vec<GraphRow>,
    /// Lanes the graph needs: as many as its widest row touches. How many show depends on the room (`shown_lanes`
    /// in the view).
    pub lane_count: usize,
    pub has_more: bool,
    /// There is more history than `MAX_COMMITS`, and the graph stops there.
    pub is_capped: bool,
    pub is_loading: bool,
    /// Since when, while it is.
    pub loading_since: Option<Instant>,
    /// Git's state changed while the commits were being read, maybe from before: they are read once more.
    read_again: bool,
    pub error: Option<String>,
    pub selected_commit_id: Option<String>,
    /// Every selected commit (Ctrl+click), for comparing two. Includes `selected_commit_id`.
    pub selected_commit_ids: HashSet<String>,
    pub selected_branch_id: Option<String>,
    /// Every branch row Ctrl+clicked (#73), whose branches the graph shows together. Includes `selected_branch_id`.
    pub selected_branch_ids: HashSet<String>,
    pub branch_filter: TextField,
    pub collapsed_sections: HashSet<&'static str>,
    /// The folders folded among a commit's files, and the headers of those set apart.
    pub folded: HashSet<String>,
    /// The row picked among them where that shows no diff: a folder's, or any row while a file would lead to the Log.
    pub picked_row: Option<String>,
    /// The file whose diff was on screen beside the commits when they were drawn last.
    pub(super) file_on_screen: Option<String>,
    pub favorite_overrides: HashMap<String, bool>,
    pub expanded_paths: HashSet<String>,
    listing: Option<(BranchListingKey, Rc<BranchListing>)>,
    revealed_head: Option<String>,
    /// The folds were the user's own, kept from before (#131): the branch first seen checked out does not open its
    /// folder; only a later checkout does.
    keep_folds: bool,
    /// Where the dropdown hangs from (the branch label); None for the top left corner.
    pub anchor: Option<Point>,
    pub graph_scroll: Scroll,
    pub branch_scroll: Scroll,
    /// Scroll the selected commit into view at the next draw.
    pub reveal: bool,
    /// Other commits were asked for, by a branch or a search: the first of them is picked, unless the one picked is
    /// among them.
    asked_anew: bool,
    /// The commit picked was clicked, or reached with the arrow keys, since the graph opened.
    pub picked_by_hand: bool,
    /// The search box over the commits (#78): words of a message, an author, or the start of a hash.
    pub query: TextField,
    /// Whose commits alone the graph shows, picked in the author menu (#78).
    pub author: Option<LogAuthor>,
    /// Who wrote the commits of the scope, most first, for the author menu.
    pub authors: Vec<LogAuthor>,
    authors_scope: Option<GraphScope>,
    /// Whom commits here are made as, read with the authors, for the menu's Me.
    me: Option<LogAuthor>,
    /// The search looked through only the scope's newest `SEARCH_LIMIT` commits.
    pub searched_part: bool,
    /// What the search looks through: the scope's newest commits, read once a filter is on and let go with it, and
    /// what of each it looks in.
    searched: Option<Vec<Commit>>,
    search_texts: Vec<String>,
    searched_scope: Option<GraphScope>,
    /// The scope whose commits are being read for the search.
    searching_scope: Option<GraphScope>,
    /// The commits shown while searching, with their parents joined up through those left out: what the right-click
    /// menu tells the branch's commits by. The rows keep each commit's own parents.
    linked: Option<Vec<Commit>>,
    /// The commit details on the right (#77), and the read-only field their message is drawn by, to select from.
    pub details: Option<GraphDetails>,
    pub details_view: TextField,
    /// The commit whose details are read or being read; each new one stops the reading of the one before.
    details_for: Option<String>,
    details_wanted: Arc<AtomicU64>,
    root: Option<PathBuf>,
    commits: Vec<Commit>,
    generation: u64,
    refs_generation: u64,
}

impl Default for GitGraph {
    fn default() -> Self {
        GitGraph {
            project: None,
            scope: GraphScope::All,
            refs: Default::default(),
            recent_checkouts: Vec::new(),
            checked_out: HashSet::new(),
            remote_urls: HashMap::new(),
            unpushed: HashSet::new(),
            on_github: false,
            rows: Vec::new(),
            lane_count: 1,
            has_more: false,
            is_capped: false,
            is_loading: false,
            loading_since: None,
            read_again: false,
            error: None,
            selected_commit_id: None,
            selected_commit_ids: HashSet::new(),
            selected_branch_id: Some("scope:all".into()),
            selected_branch_ids: HashSet::new(),
            branch_filter: TextField::new(),
            collapsed_sections: ["tags"].into_iter().collect(),
            folded: super::change_tree::apart_headers(),
            picked_row: None,
            file_on_screen: None,
            favorite_overrides: HashMap::new(),
            expanded_paths: ["remote:origin".to_string()].into_iter().collect(),
            listing: None,
            revealed_head: None,
            keep_folds: false,
            anchor: None,
            graph_scroll: Scroll::default(),
            branch_scroll: Scroll::default(),
            reveal: false,
            asked_anew: false,
            picked_by_hand: false,
            query: TextField::new(),
            author: None,
            authors: Vec::new(),
            authors_scope: None,
            me: None,
            searched_part: false,
            searched: None,
            search_texts: Vec::new(),
            searched_scope: None,
            searching_scope: None,
            linked: None,
            details: None,
            details_view: TextField::new(),
            details_for: None,
            details_wanted: Arc::new(AtomicU64::new(0)),
            root: None,
            commits: Vec::new(),
            generation: 0,
            refs_generation: 0,
        }
    }
}

/// The branch list's sections, by the keys their folds are kept by.
const SECTION_KEYS: [&str; 4] = ["recent", "local", "remote", "tags"];

impl GitGraph {
    pub fn scope_title(&self) -> String {
        match &self.scope {
            GraphScope::All => l("All branches", "全部分支"),
            GraphScope::Head => "HEAD".into(),
            GraphScope::Refs(names) => {
                let short = |name: &String| self.refs.iter().find(|r| &r.name == name).map(|r| r.short_name.clone()).unwrap_or(name.clone());
                match names.as_slice() {
                    [one] => short(one),
                    [a, b] => format!("{}, {}", short(a), short(b)),
                    [a, b, rest @ ..] => format!("{}, {} +{}", short(a), short(b), rest.len()),
                    [] => "HEAD".into(),
                }
            }
        }
    }

    pub fn is_favorite(&self, r: &GitRef) -> bool {
        if let Some(choice) = self.favorite_overrides.get(&r.name) { return *choice; }
        let path = ref_path(r);
        let branch = if r.kind == RefKind::Remote { path.split_once('/').map(|(_, name)| name).unwrap_or(path) } else { path };
        r.kind != RefKind::Tag && matches!(branch, "main" | "master")
    }

    /// Lets go of what was read of the branches, to keep it for the next time.
    fn take_branches(&mut self) -> ReadBranches {
        ReadBranches {
            refs: std::mem::take(&mut self.refs),
            recent_checkouts: std::mem::take(&mut self.recent_checkouts),
            checked_out: std::mem::take(&mut self.checked_out),
            remote_urls: std::mem::take(&mut self.remote_urls),
            unpushed: std::mem::take(&mut self.unpushed),
            on_github: self.on_github,
        }
    }

    fn show_branches(&mut self, kept: ReadBranches) {
        self.refs = kept.refs;
        self.recent_checkouts = kept.recent_checkouts;
        self.checked_out = kept.checked_out;
        self.remote_urls = kept.remote_urls;
        self.unpushed = kept.unpushed;
        self.on_github = kept.on_github;
        self.reveal_head_path();
    }

    fn reveal_head_path(&mut self) {
        let head = self.refs.iter().find(|r| r.kind == RefKind::Local && r.is_head);
        let name = head.map(|r| r.name.clone());
        // The first branches read with kept folds (#131): whatever is checked out, a branch or none, leaves them be.
        if self.keep_folds && !self.refs.is_empty() {
            self.keep_folds = false;
            self.revealed_head = name;
            return;
        }
        if name == self.revealed_head { return; }
        self.revealed_head = name;
        if let Some(head) = head {
            let parts: Vec<_> = ref_path(head).split('/').collect();
            for depth in 1..parts.len() {
                self.expanded_paths.insert(format!("local:{}", parts[..depth].join("/")));
            }
        }
    }

    /// How the branch list is folded now, to keep for this repository (#131).
    pub fn folds(&self) -> BranchFolds {
        BranchFolds {
            closed_sections: self.collapsed_sections.iter().map(|k| k.to_string()).collect(),
            open_folders: self.expanded_paths.iter().cloned().collect(),
        }
    }

    /// Folds the branch list as it was kept for the repository (#131), instead of the usual first look.
    pub fn restore_folds(&mut self, folds: &BranchFolds) {
        self.collapsed_sections =
            folds.closed_sections.iter().filter_map(|k| SECTION_KEYS.into_iter().find(|known| known == k)).collect();
        self.expanded_paths = folds.open_folders.iter().cloned().collect();
        self.keep_folds = true;
    }

    fn path_rows(&self, refs: &[&GitRef], section: &str, depth: usize, filtering: bool, rows: &mut Vec<BranchRow>) {
        let mut order = Vec::new();
        let mut groups: HashMap<String, Vec<&GitRef>> = HashMap::new();
        for r in refs {
            let path = ref_path(r).split('/').take(depth + 1).collect::<Vec<_>>().join("/");
            if !groups.contains_key(&path) { order.push(path.clone()); }
            groups.entry(path).or_default().push(r);
        }
        let rank = |path: &String| {
            let r = groups[path][0];
            if ref_path(r).split('/').count() > depth + 1 { 2 }
            else if r.kind == RefKind::Local && r.is_head { 0 }
            else if self.is_favorite(r) { 1 }
            else { 3 }
        };
        order.sort_by(|a, b| rank(a).cmp(&rank(b)).then_with(|| crate::core::util::natural_cmp(a, b)));
        // Remote names sit one level inside their category, independently of path indices.
        let row_depth = depth + usize::from(section == "remote");
        for path in order {
            let children = &groups[&path];
            let first = children[0];
            let parts: Vec<_> = ref_path(first).split('/').collect();
            if parts.len() == depth + 1 {
                rows.push(BranchRow { id: format!("ref:{}", first.name), kind: BranchRowKind::Ref(first.clone()), depth: row_depth, full_name: false });
            } else {
                let key = format!("{section}:{path}");
                let expanded = filtering || self.expanded_paths.contains(&key);
                rows.push(BranchRow { id: format!("group:{key}"), kind: BranchRowKind::Group {
                    key, title: parts[depth].into(), count: children.len(), expanded,
                }, depth: row_depth, full_name: false });
                if expanded { self.path_rows(children, section, depth + 1, filtering, rows); }
            }
        }
    }

    fn recent_local_refs(&self) -> Vec<&GitRef> {
        if self.recent_checkouts.is_empty() {
            return Vec::new();
        }
        let mut locals: HashMap<&str, &GitRef> = HashMap::new();
        for r in self.refs.iter().filter(|r| r.kind == RefKind::Local) {
            locals.entry(ref_path(r)).or_insert(r);
        }
        if locals.len() <= MAX_RECENT_BRANCHES {
            return Vec::new();
        }
        let mut result = Vec::with_capacity(MAX_RECENT_BRANCHES);
        for name in &self.recent_checkouts {
            if let Some(r) = locals.get(name.as_str()) {
                result.push(*r);
                if result.len() == MAX_RECENT_BRANCHES {
                    break;
                }
            }
        }
        result
    }

    /// The rows of `branch_rows`, those of the last frame while nothing they are made from has changed.
    pub fn branch_listing(&mut self) -> Rc<BranchListing> {
        let kept = self.listing.as_ref().filter(|(key, _)| {
            key.refs == self.refs.version()
                && key.filter == self.branch_filter.text
                && key.collapsed_sections == self.collapsed_sections
                && key.expanded_paths == self.expanded_paths
                && key.favorite_overrides == self.favorite_overrides
                && key.recent_checkouts == self.recent_checkouts
                && key.chinese == crate::core::lang::is_chinese()
        });
        if let Some((_, listing)) = kept {
            return listing.clone();
        }
        let rows = self.branch_rows();
        let listing = Rc::new(BranchListing { ids: rows.iter().map(|r| r.id.clone()).collect(), rows });
        let key = BranchListingKey {
            refs: self.refs.version(),
            recent_checkouts: self.recent_checkouts.clone(),
            filter: self.branch_filter.text.clone(),
            collapsed_sections: self.collapsed_sections.clone(),
            expanded_paths: self.expanded_paths.clone(),
            favorite_overrides: self.favorite_overrides.clone(),
            chinese: crate::core::lang::is_chinese(),
        };
        self.listing = Some((key, listing.clone()));
        listing
    }

    pub fn branch_rows(&self) -> Vec<BranchRow> {
        let needle = self.branch_filter.text.trim().to_lowercase();
        let matching: Vec<&GitRef> =
            if needle.is_empty() { self.refs.iter().collect() } else { self.refs.iter().filter(|r| r.short_name.to_lowercase().contains(&needle)).collect() };
        let mut rows = vec![BranchRow {
            id: "scope:all".into(),
            depth: 0,
            full_name: false,
            kind: BranchRowKind::Scope { scope: GraphScope::All, title: l("All branches", "全部分支"), icon: Icon::BranchFork },
        }];
        if !self.refs.is_empty() && !self.refs.iter().any(|r| r.kind == RefKind::Local && r.is_head) {
            rows.push(BranchRow {
                id: "scope:head".into(),
                depth: 0,
                full_name: false,
                kind: BranchRowKind::Scope { scope: GraphScope::Head, title: l("HEAD (detached)", "HEAD（游离）"), icon: Icon::Circle },
            });
        }
        let recent: Vec<&GitRef> = self
            .recent_local_refs()
            .into_iter()
            .filter(|r| needle.is_empty() || r.short_name.to_lowercase().contains(&needle) || ref_path(r).to_lowercase().contains(&needle))
            .collect();
        if !recent.is_empty() {
            let expanded = !needle.is_empty() || !self.collapsed_sections.contains("recent");
            rows.push(BranchRow {
                id: "section:recent".into(),
                depth: 0,
                full_name: false,
                kind: BranchRowKind::Section { key: "recent", title: l("Recent", "最近分支"), count: recent.len(), expanded },
            });
            if expanded {
                for r in recent {
                    rows.push(BranchRow {
                        id: format!("recent:ref:{}", r.name),
                        depth: 0,
                        full_name: true,
                        kind: BranchRowKind::Ref(r.clone()),
                    });
                }
            }
        }
        let sections = [("local", l("Local", "本地分支"), RefKind::Local), ("remote", l("Remote", "远程分支"), RefKind::Remote), ("tags", l("Tags", "标签"), RefKind::Tag)];
        for (key, title, kind) in sections {
            let list: Vec<&GitRef> = matching.iter().copied().filter(|r| r.kind == kind).collect();
            if list.is_empty() {
                continue;
            }
            // While filtering, every section with a match is open.
            let expanded = !needle.is_empty() || !self.collapsed_sections.contains(key);
            rows.push(BranchRow { id: format!("section:{key}"), depth: 0, full_name: false, kind: BranchRowKind::Section { key, title, count: list.len(), expanded } });
            if expanded {
                self.path_rows(&list, key, 0, !needle.is_empty(), &mut rows);
            }
        }
        rows
    }

    pub fn is_filtering(&self) -> bool {
        !self.query.text.trim().is_empty() || self.author.is_some()
    }

    /// While searching, the commits a row's lines lead to, joined up through those left out; None otherwise.
    pub fn linked_parents(&self, hash: &str) -> Option<&[String]> {
        self.linked.as_ref()?.iter().find(|c| c.hash == hash).map(|c| c.parents.as_slice())
    }

    /// The commits are being read from now on, or are in.
    fn set_loading(&mut self, loading: bool) {
        self.is_loading = loading;
        self.loading_since = loading.then(Instant::now);
    }

    fn drop_search(&mut self) {
        if self.searching_scope.take().is_some() {
            self.generation += 1;
        }
        self.searched = None;
        self.search_texts = Vec::new();
        self.searched_scope = None;
        self.linked = None;
        self.searched_part = false;
    }

    /// Shows what the search finds among the commits read for it. Returns the rows it showed until now.
    fn apply_search(&mut self) -> Vec<GraphRow> {
        let Some(all) = &self.searched else { return Vec::new() };
        let needle = self.query.text.trim().to_lowercase();
        let texts: HashMap<&str, &str> = all.iter().zip(&self.search_texts).map(|(c, t)| (c.hash.as_str(), t.as_str())).collect();
        let author = self.author.as_ref();
        let (found, truncated) =
            history::graph_filtered(all, MAX_COMMITS, |c| history::graph_matches(c, texts.get(c.hash.as_str()).copied().unwrap_or(""), &needle, author));
        let own: HashMap<&str, &Commit> = all.iter().map(|c| (c.hash.as_str(), c)).collect();
        // Laid out with the parents joined up, shown with their own.
        let mut rows = history::graph_layout(found.clone());
        for row in &mut rows {
            if let Some(commit) = own.get(row.commit.hash.as_str()) {
                row.commit = (*commit).clone();
            }
        }
        self.searched_part = all.len() >= SEARCH_LIMIT;
        let before = std::mem::replace(&mut self.rows, rows);
        self.linked = Some(found);
        self.lane_count = self.rows.iter().map(|r| r.width as usize).max().unwrap_or(1).max(1);
        self.has_more = false;
        self.is_capped = truncated;
        before
    }

    fn lists(&self, hash: &str) -> bool {
        self.rows.iter().any(|r| r.commit.hash == hash)
    }

    /// Whether `hash`, one of the rows `before`, is gone from the commits, as one amended is, rather than further down
    /// than they were read this time: all of them were, or one from below it is still there.
    fn is_gone(&self, hash: &str, before: &[GraphRow]) -> bool {
        let Some(at) = before.iter().position(|r| r.commit.hash == hash) else { return false };
        let listed: HashSet<&str> = self.rows.iter().map(|r| r.commit.hash.as_str()).collect();
        let whole = !self.has_more && !self.is_capped;
        !listed.contains(hash) && (whole || before[at + 1..].iter().any(|r| listed.contains(r.commit.hash.as_str())))
    }

    /// The picked branch's tip, or the commit HEAD is on.
    fn initial_selection(&self) -> Option<String> {
        if let GraphScope::Refs(names) = &self.scope {
            if let Some(target) = names.first().and_then(|name| self.refs.iter().find(|r| &r.name == name)).map(|r| r.target.clone()) {
                if self.rows.iter().any(|r| r.commit.hash == target) {
                    return Some(target);
                }
            }
        }
        self.head_row().or(self.rows.first()).map(|r| r.commit.hash.clone())
    }

    /// The commit the rows show HEAD at.
    fn head_row(&self) -> Option<&GraphRow> {
        self.rows.iter().find(|r| r.commit.refs.iter().any(|x| x == "HEAD" || x.starts_with("HEAD -> ")))
    }

    /// HEAD is at another commit than the one the rows show it at. A checkout of a commit rather than a branch moves
    /// nothing else.
    fn head_moved_to(&self, head: &str) -> bool {
        let shown = self.head_row().map(|r| r.commit.hash.as_str());
        shown != Some(head) && (shown.is_some() || self.rows.iter().any(|r| r.commit.hash == head))
    }
}

/// What `git log` lists for `scope`.
pub fn scope_arguments(scope: &GraphScope) -> Vec<String> {
    match scope {
        GraphScope::All => git::all_branches_scope(),
        GraphScope::Head => Vec::new(),
        GraphScope::Refs(names) => names.clone(),
    }
}

/// The upstream a local branch can be brought up to without a checkout (`git fetch <remote> x:x`): one it follows
/// that still exists, while no work tree has the branch checked out. Git refuses those; the one checked out here pulls.
pub fn updatable_upstream<'a>(r: &'a GitRef, checked_out: &HashSet<String>) -> Option<&'a str> {
    if r.kind != RefKind::Local || r.is_head || r.upstream_gone || checked_out.contains(&r.name) {
        return None;
    }
    r.upstream.as_deref()
}

fn row_ref_name(row_id: &str) -> Option<&str> {
    row_id.strip_prefix("ref:").or_else(|| row_id.strip_prefix("recent:ref:"))
}

impl App {
    /// The branch the graph's Pull brings up to date (#84): the local branch picked in its list when it is not the one
    /// checked out and can follow its upstream without a checkout; None pulls the current branch.
    pub fn graph_pull_target(&self) -> Option<GitRef> {
        let g = &self.git_graph;
        if g.selected_branch_ids.len() > 1 {
            return None;
        }
        let name = row_ref_name(g.selected_branch_id.as_deref()?)?;
        let r = g.refs.iter().find(|r| r.name == name)?;
        updatable_upstream(r, &g.checked_out)?;
        Some(r.clone())
    }

    /// Called as the graph opens: reloads, since commits and branches may have moved since last time. Docked (#165), it
    /// follows the project on screen and leaves the keyboard where it is.
    pub(super) fn prepare_git_graph(&mut self, id: ProjectId, takes_keyboard: bool) {
        let Some(url) = self.project(id).map(|p| p.url.clone()) else { return };
        let key = url.to_string_lossy().into_owned();
        let favorites = self.settings.branch_favorites.get(&key).cloned().unwrap_or_default();
        let folds = self.settings.branch_folds.get(&key).cloned();
        if self.git_graph.project != Some(id) {
            let g = &mut self.git_graph;
            // The counts go on: what is still being read for the other project must not pass for this one's.
            let fresh = GitGraph { anchor: g.anchor, generation: g.generation, refs_generation: g.refs_generation, ..GitGraph::default() };
            let mut left = std::mem::replace(g, fresh);
            g.project = Some(id);
            g.root = Some(url);
            if let Some(folds) = folds {
                g.restore_folds(&folds);
            }
            if let Some(other) = left.project {
                self.read_branches.push((other, left.take_branches()));
            }
            let mut kept = std::mem::take(&mut self.read_branches);
            if let Some(at) = kept.iter().position(|(project, _)| *project == id) {
                self.git_graph.show_branches(kept.remove(at).1);
            }
            kept.retain(|(project, _)| self.project(*project).is_some());
            let over = kept.len().saturating_sub(KEPT_BRANCHES);
            self.read_branches = kept.split_off(over);
        }
        let g = &mut self.git_graph;
        g.favorite_overrides = favorites;
        g.drop_search();
        g.authors_scope = None;
        g.graph_scroll = Scroll::default();
        g.reveal = true;
        g.picked_by_hand = false;
        self.reload_graph_refs(false);
        self.load_git_graph(true, 0);
        if takes_keyboard {
            self.focus_request = Some(super::ids::graph());
        }
    }

    /// Reads the branches and the graph again, keeping what is picked (after a checkout, a fetch or a push).
    pub fn reload_git_graph(&mut self) {
        self.reload_graph_refs(false);
        self.reload_graph_commits();
    }

    /// Reads the commits again, as many as there were.
    fn reload_graph_commits(&mut self) {
        self.git_graph.drop_search();
        self.git_graph.authors_scope = None;
        self.load_git_graph(true, self.git_graph.commits.len());
    }

    /// Git's state may have changed while the graph is docked (#165): reads the branches again, and the commits too once
    /// a branch, a tag or HEAD is at another one. What is picked stays, and so does the place in the list.
    pub(super) fn refresh_graph_if_moved(&mut self) {
        if self.git_graph.is_loading {
            self.git_graph.read_again = true;
        } else {
            self.reload_graph_refs(true);
        }
    }

    /// The commits are in. Git's state changed meanwhile: once more, with the branches.
    fn read_graph_once_more(&mut self) {
        if std::mem::take(&mut self.git_graph.read_again) {
            self.reload_git_graph();
        }
    }

    /// `commits_if_moved`: reads the commits again as well when a branch, a tag or HEAD is at another one than before.
    fn reload_graph_refs(&mut self, commits_if_moved: bool) {
        let Some(root) = self.git_graph.root.clone() else { return };
        self.git_graph.refs_generation += 1;
        let generation = self.git_graph.refs_generation;
        let dir = root.clone();
        self.jobs.spawn(
            // Side by side: one after the other they took several times as long as the commits beside them (#162).
            move || {
                std::thread::scope(|s| {
                    let checked_out = s.spawn(|| git::checked_out_branches(&dir));
                    let remote_urls = s.spawn(|| ref_edits::remote_urls(&dir));
                    let recent = s.spawn(|| history::recent_branches(&dir));
                    let refs = history::refs(&dir).unwrap_or_default();
                    (refs, checked_out.join().unwrap_or_default(), remote_urls.join().unwrap_or_default(), recent.join().unwrap_or_default())
                })
            },
            move |app: &mut App, (refs, checked_out, remote_urls, recent): (Vec<GitRef>, HashSet<String>, HashMap<String, String>, Vec<String>)| {
                if app.git_graph.refs_generation != generation {
                    return;
                }
                app.git_graph.checked_out = checked_out;
                app.git_graph.on_github = commit_places::is_on_github(&remote_urls);
                app.git_graph.remote_urls = remote_urls.clone();
                let moved = refs != *app.git_graph.refs;
                if moved {
                    app.git_graph.refs = refs.into();
                    app.git_graph.reveal_head_path();
                }
                if recent != app.git_graph.recent_checkouts {
                    app.git_graph.recent_checkouts = recent;
                }
                if commits_if_moved && (moved || app.graph_head_moved()) {
                    app.reload_graph_commits();
                }
                // What is not pushed yet only marks commits: the branches do not wait for it.
                app.jobs.spawn(
                    move || commit_places::unpushed_commits(&root, &remote_urls),
                    move |app: &mut App, unpushed: HashSet<String>| {
                        if app.git_graph.refs_generation == generation {
                            app.git_graph.unpushed = unpushed;
                        }
                    },
                );
            },
        );
    }

    fn graph_head_moved(&self) -> bool {
        let head = self.git_graph.project.and_then(|id| self.project(id)).and_then(|p| p.status.head_oid.as_deref());
        head.is_some_and(|head| self.git_graph.head_moved_to(head))
    }

    /// `at_least`: how many commits a `reset` reads when that is more than a page, those that were there.
    pub fn load_git_graph(&mut self, reset: bool, at_least: usize) {
        let Some(root) = self.git_graph.root.clone() else { return };
        if self.git_graph.is_filtering() {
            self.graph_search();
            return;
        }
        let g = &mut self.git_graph;
        if g.is_loading && !reset {
            return;
        }
        g.generation += 1;
        let generation = g.generation;
        g.set_loading(true);
        let (skip, limit) = if reset { (0, PAGE_SIZE.max(at_least)) } else { (g.commits.len(), PAGE_SIZE) };
        let scope = g.scope.clone();
        self.jobs.spawn(
            move || match &scope {
                GraphScope::All => git::log(&root, skip, limit, "", true, None),
                GraphScope::Head => git::log(&root, skip, limit, "", false, None),
                GraphScope::Refs(names) => git::log_scope(&root, skip, limit, "", names, None),
            },
            move |app: &mut App, result: git::Result<Vec<Commit>>| {
                let g = &mut app.git_graph;
                if g.generation != generation {
                    return;
                }
                let (page, failure) = match result {
                    Ok(p) => (p, None),
                    Err(e) => (Vec::new(), Some(e.message())),
                };
                if reset {
                    g.commits = page.clone();
                } else {
                    let known: HashSet<String> = g.commits.iter().map(|c| c.hash.clone()).collect();
                    g.commits.extend(page.iter().filter(|c| !known.contains(&c.hash)).cloned());
                }
                let before = std::mem::replace(&mut g.rows, history::graph_layout(g.commits.clone()));
                g.linked = None;
                g.lane_count = g.rows.iter().map(|r| r.width as usize).max().unwrap_or(1).max(1);
                let full = page.len() >= limit;
                g.has_more = full && g.commits.len() < MAX_COMMITS;
                g.is_capped = full && !g.has_more;
                g.error = failure;
                g.set_loading(false);
                app.settle_graph_pick(&before);
                app.read_graph_once_more();
            },
        );
    }

    /// Other rows took the place of those `before`: the commit picked stays picked where they list it, and otherwise
    /// makes way for the first of a search, for the tip of the branch, or for HEAD.
    fn settle_graph_pick(&mut self, before: &[GraphRow]) {
        let asked = std::mem::take(&mut self.git_graph.asked_anew);
        let g = &self.git_graph;
        let picked = g.selected_commit_id.clone();
        if picked.as_ref().is_some_and(|hash| g.lists(hash)) {
            return;
        }
        // The docked graph picks what the Log shows below it (#179), and leaves that be when it does not list it. Only
        // a commit that is gone makes way for another.
        if let Some(shown) = g.project.filter(|_| !asked).and_then(|id| self.commit_in_log(id)) {
            if before.is_empty() {
                self.mark_in_docked_graph(&shown);
                self.git_graph.reveal = true;
                return;
            }
            if picked.is_none_or(|hash| !self.git_graph.is_gone(&hash, before)) {
                self.git_graph.selected_commit_id = None;
                self.git_graph.selected_commit_ids.clear();
                return;
            }
        }
        let g = &mut self.git_graph;
        g.selected_commit_id = if g.is_filtering() { g.rows.first().map(|r| r.commit.hash.clone()) } else { g.initial_selection() };
        g.selected_commit_ids = g.selected_commit_id.iter().cloned().collect();
        g.reveal = true;
    }

    // MARK: Search (#78)

    /// The search box's text or the author picked changed; `was`: whether a filter was on before.
    pub fn graph_filter_changed(&mut self, was: bool) {
        if !was && !self.git_graph.is_filtering() {
            return;
        }
        self.git_graph.asked_anew = true;
        if self.git_graph.is_filtering() {
            self.graph_search();
        } else {
            // Back to the whole graph, paged as before.
            self.git_graph.drop_search();
            self.git_graph.graph_scroll = Scroll::default();
            self.load_git_graph(true, 0);
        }
    }

    /// Someone picked in the author menu, or All Authors (None).
    pub fn filter_graph_by(&mut self, author: Option<LogAuthor>) {
        let was = self.git_graph.is_filtering();
        self.git_graph.author = author;
        self.graph_filter_changed(was);
    }

    /// Shows what the search finds, reading the scope's commits first when they are not at hand.
    fn graph_search(&mut self) {
        let Some(root) = self.git_graph.root.clone() else { return };
        let g = &mut self.git_graph;
        if g.searched.is_some() && g.searched_scope.as_ref() == Some(&g.scope) {
            let before = g.apply_search();
            self.settle_graph_pick(&before);
            return;
        }
        // Typing on while they are read: the search runs on what the box holds once they are in.
        if g.searching_scope.as_ref() == Some(&g.scope) {
            return;
        }
        g.generation += 1;
        let generation = g.generation;
        g.set_loading(true);
        g.searching_scope = Some(g.scope.clone());
        let scope = g.scope.clone();
        self.jobs.spawn(
            move || {
                let all = git::graph_history(&root, &scope_arguments(&scope), SEARCH_LIMIT);
                let texts: Vec<String> = all.as_ref().map(|list| list.iter().map(history::search_text).collect()).unwrap_or_default();
                (scope, all, texts)
            },
            move |app: &mut App, (scope, result, texts): (GraphScope, git::Result<Vec<Commit>>, Vec<String>)| {
                let g = &mut app.git_graph;
                if g.generation != generation {
                    return;
                }
                g.searching_scope = None;
                g.set_loading(false);
                let all = match result {
                    Ok(all) => {
                        g.error = None;
                        all
                    }
                    Err(e) => {
                        g.error = Some(e.message());
                        Vec::new()
                    }
                };
                if !g.is_filtering() {
                    return;
                }
                g.searched = Some(all);
                g.search_texts = texts;
                g.searched_scope = Some(scope);
                let before = g.apply_search();
                app.settle_graph_pick(&before);
                app.read_graph_once_more();
            },
        );
    }

    /// Reads who wrote the scope's commits for the author menu, unless that is done, then runs `then`.
    pub fn with_graph_authors(&mut self, then: impl FnOnce(&mut App) + 'static) {
        let g = &self.git_graph;
        let (Some(root), scope) = (g.root.clone(), g.scope.clone()) else { return };
        if g.authors_scope.as_ref() == Some(&scope) {
            then(self);
            return;
        }
        self.jobs.spawn(
            {
                let scope = scope.clone();
                move || (git::log_authors(&root, &scope_arguments(&scope)), git::identity(&root))
            },
            move |app: &mut App, (authors, me): (Vec<LogAuthor>, Option<LogAuthor>)| {
                if app.git_graph.scope != scope {
                    return;
                }
                app.git_graph.authors = authors;
                app.git_graph.me = me;
                app.git_graph.authors_scope = Some(scope);
                then(app);
            },
        );
    }

    /// Whom commits here are made as, for the author menu's Me.
    pub fn graph_me(&self) -> Option<LogAuthor> {
        self.git_graph.me.clone().or_else(|| self.git_graph.project.and_then(|id| self.project(id)).and_then(|p| p.me.clone()))
    }

    // MARK: Details (#77)

    /// Reads the selected commit's message and files for the pane on the right, unless they are there.
    pub fn load_graph_details(&mut self) {
        let g = &mut self.git_graph;
        let Some(root) = g.root.clone() else { return };
        let commit = g.selected_commit_id.as_ref().and_then(|id| g.rows.iter().find(|r| &r.commit.hash == id)).map(|r| r.commit.clone());
        let Some(commit) = commit else {
            g.details = None;
            g.picked_row = None;
            return;
        };
        // Drawn each frame: asks once for each commit picked.
        if g.details_for.as_deref() == Some(commit.hash.as_str()) {
            return;
        }
        g.details_for = Some(commit.hash.clone());
        g.picked_row = None;
        let wanted = g.details_wanted.fetch_add(1, Ordering::Relaxed) + 1;
        let latest = g.details_wanted.clone();
        self.jobs.spawn(
            move || {
                // Going through the list with the arrows reads only the commit it stops on.
                std::thread::sleep(Duration::from_millis(120));
                if latest.load(Ordering::Relaxed) != wanted {
                    return None;
                }
                let files = git::commit_files(&commit, &root).unwrap_or_default();
                let body = git::commit_body(&commit.hash, &root);
                let message = if body.is_empty() { commit.subject.clone() } else { body };
                let is_mixed = ApartMix::of(&files).is_mixed();
                Some(GraphDetails { hash: commit.hash.clone(), message, files: files.into(), branches: None, is_mixed })
            },
            move |app: &mut App, details: Option<GraphDetails>| {
                let g = &mut app.git_graph;
                let Some(details) = details else { return };
                if g.details_wanted.load(Ordering::Relaxed) != wanted || g.selected_commit_id.as_deref() != Some(details.hash.as_str()) {
                    return;
                }
                // Slower in a long history, so they come after the message and files.
                let Some(root) = g.root.clone() else { return };
                let hash = details.hash.clone();
                g.details = Some(details);
                app.jobs.spawn(
                    {
                        let hash = hash.clone();
                        move || commit_places::branches_containing(&root, &hash)
                    },
                    move |app: &mut App, branches: Vec<String>| {
                        if let Some(details) = app.git_graph.details.as_mut().filter(|d| d.hash == hash) {
                            details.branches = Some(branches);
                        }
                    },
                );
            },
        );
    }

    /// A local branch with no upstream whose tip no remote has (#82): one with an upstream says ↑ and how many.
    pub fn is_never_pushed(&self, row: &BranchRow) -> bool {
        let BranchRowKind::Ref(r) = &row.kind else { return false };
        r.kind == RefKind::Local && r.upstream.is_none() && self.git_graph.unpushed.contains(&r.target)
    }

    pub fn pick_branch_row(&mut self, row: &BranchRow) {
        match &row.kind {
            BranchRowKind::Section { key, .. } => {
                let c = &mut self.git_graph.collapsed_sections;
                if !c.remove(key) {
                    c.insert(key);
                }
                self.keep_graph_folds();
            }
            BranchRowKind::Group { key, .. } => {
                if !self.git_graph.branch_filter.text.trim().is_empty() { return; }
                let paths = &mut self.git_graph.expanded_paths;
                if !paths.remove(key) { paths.insert(key.clone()); }
                self.keep_graph_folds();
            }
            BranchRowKind::Scope { scope, .. } => self.set_graph_scope(scope.clone(), row.id.clone()),
            BranchRowKind::Ref(r) => self.set_graph_scope(GraphScope::Refs(vec![r.name.clone()]), row.id.clone()),
        }
    }

    /// Several branch rows Ctrl+clicked (#73): the graph shows their branches together, in the order of the list.
    pub fn pick_branch_rows(&mut self, picked: HashSet<String>, rows: &[BranchRow]) {
        let mut seen = HashSet::new();
        let names: Vec<String> = rows
            .iter()
            .filter(|row| picked.contains(&row.id))
            .filter_map(|row| match &row.kind {
                BranchRowKind::Ref(r) if seen.insert(r.name.clone()) => Some(r.name.clone()),
                _ => None,
            })
            .collect();
        self.git_graph.selected_branch_ids = picked;
        // Down to one again, that one alone.
        if !names.is_empty() {
            let primary = self.git_graph.selected_branch_id.clone().unwrap_or_default();
            self.set_graph_scope(GraphScope::Refs(names), primary);
        }
    }

    fn set_graph_scope(&mut self, scope: GraphScope, branch_id: String) {
        let g = &mut self.git_graph;
        if !matches!(&scope, GraphScope::Refs(names) if names.len() > 1) {
            g.selected_branch_ids = [branch_id.clone()].into_iter().collect();
        }
        g.selected_branch_id = Some(branch_id);
        if scope == g.scope {
            return;
        }
        g.scope = scope;
        g.selected_commit_id = None;
        g.selected_commit_ids.clear();
        g.asked_anew = true;
        g.graph_scroll = Scroll::default();
        self.load_git_graph(true, 0);
    }

    /// A row's right-click menu. Picks the row, as a right-click does in the IDE.
    pub fn graph_commit_menu(&mut self, index: usize) -> Vec<MenuItem> {
        let Some(id) = self.git_graph.project else { return Vec::new() };
        let Some(row) = self.git_graph.rows.get(index) else { return Vec::new() };
        let commit = row.commit.clone();
        let list: Vec<Commit> = self.git_graph.rows.iter().map(|r| r.commit.clone()).collect();
        let mut items = Vec::new();
        let picked = self.git_graph.selected_commit_ids.clone();
        match picked.contains(&commit.hash).then(|| App::picked_pair(&picked, &list)).flatten() {
            Some((older, newer)) => {
                let (a, b) = (older.short_hash(), newer.short_hash());
                items.push(MenuItem::new(lf!("Compare {a} with {b}", "比较 {a} 与 {b}"), move |app| app.compare_commits(older, newer, id)));
                items.push(MenuItem::separator());
            }
            None => {
                self.git_graph.selected_commit_id = Some(commit.hash.clone());
                self.git_graph.selected_commit_ids = [commit.hash.clone()].into_iter().collect();
            }
        }
        let (hash, short) = (commit.hash.clone(), commit.short_hash());
        {
            let hash = hash.clone();
            items.push(MenuItem::new(l("Show in Log", "在历史中查看"), move |app| app.show_commit_in_log(hash)));
        }
        {
            let (hash, short) = (hash.clone(), short.clone());
            items.push(MenuItem::new(l("Compare with Working Tree", "与工作区比较"), move |app| app.compare_in(hash, short, false, id)));
        }
        {
            let compared = (&commit).into();
            items.push(MenuItem::new(l("Compare with Branch…", "与分支比较…"), move |app| app.show_compare_picker(Some(compared))));
        }
        items.push(MenuItem::separator());
        {
            let (hash, short) = (hash.clone(), short.clone());
            items.push(MenuItem::new(l("New Branch Here…", "在此新建分支…"), move |app| app.new_branch_from(Some(hash), Some(short), None, id)));
        }
        {
            let c = commit.clone();
            items.push(MenuItem::new(l("New Tag Here…", "在此新建标签…"), move |app| app.new_tag(c, id)));
        }
        items.extend(App::tag_items(&commit, self.git_graph.remote_urls.keys().cloned().collect(), id));
        {
            let (hash, short) = (hash.clone(), short.clone());
            items.push(MenuItem::new(l("Checkout Revision…", "检出此版本…"), move |app| app.checkout_revision(hash, short, id)));
        }
        items.push(MenuItem::separator());
        let commits = self.menu_commits(&commit, &self.git_graph.selected_commit_ids.clone(), &list);
        // While searching, the branch's commits are told apart by the ones on screen joined up through those left out;
        // what the menu acts on keeps its own parents.
        let linked = self.git_graph.linked.clone().unwrap_or_else(|| list.clone());
        self.add_history_edit_items(&mut items, &commit, commits.clone(), &linked, id);
        items.push(MenuItem::separator());
        items.extend(self.patch_items(PatchSource::Commits(commits), id));
        {
            let (hash, short) = (hash.clone(), short.clone());
            items.push(MenuItem::new(l("Export Archive…", "导出压缩包…"), move |app| app.export_archive(hash, short, id)));
        }
        items.extend(self.review_item(&hash, &short, id));
        items.push(MenuItem::separator());
        let subject = commit.subject.clone();
        items.push(MenuItem::new(l("Copy Hash", "复制哈希"), move |app| app.copy_text(hash)));
        items.push(MenuItem::new(l("Copy Message", "复制提交信息"), move |app| app.copy_text(subject)));
        items
    }

    /// The branch list was folded or unfolded: kept for the repository, for the next time and the next launch (#131).
    fn keep_graph_folds(&mut self) {
        let Some(root) = &self.git_graph.root else { return };
        let folds = self.git_graph.folds();
        let key = root.to_string_lossy().into_owned();
        if self.settings.branch_folds.get(&key) != Some(&folds) {
            self.settings.branch_folds.insert(key, folds);
            self.settings.save();
        }
    }

    pub fn toggle_graph_favorite(&mut self, r: &GitRef) {
        let choice = !self.git_graph.is_favorite(r);
        self.git_graph.favorite_overrides.insert(r.name.clone(), choice);
        if let Some(root) = &self.git_graph.root {
            self.settings.branch_favorites.entry(root.to_string_lossy().into_owned()).or_default().insert(r.name.clone(), choice);
            self.settings.save();
        }
    }

    pub fn graph_branch_menu(&mut self, row: &BranchRow) -> Vec<MenuItem> {
        let BranchRowKind::Ref(r) = &row.kind else { return Vec::new() };
        let mut items = Vec::new();
        if let (Some(id), Some((first, second))) = (self.git_graph.project, self.picked_refs(row)) {
            let (a, b) = (first.short_name.clone(), second.short_name.clone());
            {
                let (first, second) = (first.clone(), second.clone());
                items.push(MenuItem::new(lf!("Compare {a} with {b}", "比较 {a} 与 {b}"), move |app| app.compare_refs(first, second, false, id)));
            }
            items.push(MenuItem::new(lf!("Show Changes on {b} Since Forking from {a}", "查看 {b} 自与 {a} 分叉以来的变更"), move |app| {
                app.compare_refs(first, second, true, id)
            }));
            items.push(MenuItem::separator());
        }
        items.extend(self.graph_ref_menu(&r.clone()));
        items
    }

    /// The two branches or tags picked together in the list (Ctrl+click), the one picked first first, when `row` is
    /// one of them. None unless exactly two are.
    fn picked_refs(&self, row: &BranchRow) -> Option<(GitRef, GitRef)> {
        let g = &self.git_graph;
        let GraphScope::Refs(names) = &g.scope else { return None };
        let [one, two] = names.as_slice() else { return None };
        if !g.selected_branch_ids.contains(&row.id) {
            return None;
        }
        // The main row is the one picked last.
        let last = g.selected_branch_id.as_deref().and_then(row_ref_name);
        let (first, second) = if last == Some(one.as_str()) { (two, one) } else { (one, two) };
        let find = |name: &str| g.refs.iter().find(|r| r.name == name).cloned();
        Some((find(first)?, find(second)?))
    }

    /// The right-click menu of labels on a commit (#36): the branch's or tag's own for one; for the labels a "+N"
    /// stands for, one item each with that one's menu beside it. Empty when none of them is a branch or tag the dropdown
    /// knows.
    pub fn graph_label_menu(&mut self, labels: &[RefLabel]) -> Vec<MenuItem> {
        let found: Vec<GitRef> = labels.iter().filter_map(|l| self.graph_ref(l)).collect();
        if labels.len() == 1 {
            return found.first().map(|r| self.graph_ref_menu(r)).unwrap_or_default();
        }
        found
            .into_iter()
            .map(|r| MenuItem::with_menu(r.short_name.clone(), move |app| app.graph_ref_menu(&r)))
            .collect()
    }

    /// A double-click on a branch, in the list or on a commit: checks it out, or with Settings saying so (#131) shows
    /// the changes since forking from it; on a tag, it asks first, as Checkout Tag… does.
    pub fn graph_open_label(&mut self, label: &RefLabel) {
        if let Some(r) = self.graph_ref(label) {
            self.graph_open(r);
        }
    }

    pub fn graph_open(&mut self, r: GitRef) {
        let Some(id) = self.git_graph.project else { return };
        // Nothing at all, for a hand that lands on a branch twice.
        if self.settings.branch_double_click == BranchDoubleClick::Nothing {
            return;
        }
        let compare = self.settings.branch_double_click == BranchDoubleClick::Compare && r.kind != RefKind::Tag;
        if compare && !(r.kind == RefKind::Local && r.is_head) {
            self.compare_in(r.name.clone(), r.short_name.clone(), true, id);
        } else {
            self.checkout(r, id);
        }
    }

    fn graph_ref(&self, label: &RefLabel) -> Option<GitRef> {
        self.git_graph.refs.iter().find(|r| r.name == label.r#ref).cloned()
    }

    /// A branch's or tag's right-click menu: what changed since it, compared with the working tree.
    pub fn graph_ref_menu(&mut self, r: &GitRef) -> Vec<MenuItem> {
        let Some(id) = self.git_graph.project else { return Vec::new() };
        let mut items = Vec::new();
        let favorite_title = if self.git_graph.is_favorite(r) { l("Remove from Favorites", "取消收藏") } else { l("Add to Favorites", "添加到收藏") };
        let target = r.clone();
        items.push(MenuItem::new(favorite_title, move |app| app.toggle_graph_favorite(&target)));
        items.push(MenuItem::separator());
        let short = r.short_name.clone();
        if !(r.kind == RefKind::Local && r.is_head) {
            let title = if r.kind == RefKind::Tag { l("Checkout Tag…", "检出标签…") } else { l("Checkout", "检出") };
            let target = r.clone();
            items.push(MenuItem::new(title, move |app| app.checkout(target, id)));
        }
        if let Some(upstream) = updatable_upstream(r, &self.git_graph.checked_out) {
            let target = r.clone();
            items.push(MenuItem::new(lf!("Update from {upstream}", "从 {upstream} 更新"), move |app| app.update_branch(target, id)));
        }
        {
            let (name, short) = (r.name.clone(), short.clone());
            items.push(MenuItem::new(lf!("New Branch from {short}…", "从 {short} 新建分支…"), move |app| app.new_branch_from(Some(name), Some(short), None, id)));
        }
        items.push(MenuItem::separator());
        if r.kind != RefKind::Tag {
            let (name, short) = (r.name.clone(), short.clone());
            items.push(MenuItem::new(lf!("Show Changes Since Forking from {short}", "查看自与 {short} 分叉以来的变更"), move |app| {
                app.compare_in(name, short, true, id)
            }));
        }
        {
            let (name, short) = (r.name.clone(), short.clone());
            items.push(MenuItem::new(l("Compare with Working Tree", "与工作区比较"), move |app| app.compare_in(name, short, false, id)));
        }
        {
            let compared = r.clone().into();
            items.push(MenuItem::new(l("Compare with Branch…", "与分支比较…"), move |app| app.show_compare_picker(Some(compared))));
        }
        items.push(MenuItem::separator());
        self.add_branch_edit_items(&mut items, r, id);
        {
            let (name, short) = (r.name.clone(), short.clone());
            items.push(MenuItem::new(l("Export Archive…", "导出压缩包…"), move |app| app.export_archive(name, short, id)));
        }
        items.push(MenuItem::new(l("Copy Name", "复制名称"), move |app| app.copy_text(short)));
        items
    }

    /// Closes the Git graph, also one waiting under a question (#84): conflicts are resolved in the window.
    pub fn close_git_graph(&mut self) {
        self.graph_under_dialog = false;
        if self.popup == Some(Popup::GitGraph) {
            self.dismiss_popup(false);
        }
    }

    /// The dropdown's Maximize / Restore button: over the whole window or under its branch, kept between launches.
    pub fn toggle_git_graph_maximized(&mut self) {
        self.settings.git_graph_maximized = !self.settings.git_graph_maximized;
        self.settings.save();
    }

    /// Ctrl+Shift+`: opens the current project's Git graph under its branch in the sidebar, or closes it. The docked one
    /// (#165) it brings the keyboard to, unfolded, and pressed again there folds. Where it cannot fold, as in the single
    /// row (#233), the keyboard goes back to the list.
    pub fn toggle_git_graph(&mut self) {
        if self.popup == Some(Popup::GitGraph) {
            self.dismiss_popup(true);
            return;
        }
        let Some(id) = self.selected else { return };
        if self.graph_docked() {
            if self.keyboard_region() == Some(Region::Graph) && !self.graph_folded() {
                if self.can_fold_graph() {
                    self.set_graph_folded(true);
                } else {
                    self.leave_graph();
                }
            } else {
                self.focus_docked_graph();
            }
            return;
        }
        // With the sidebar hidden the dropdown takes the top left corner.
        let anchor = if self.sidebar_visible { self.branch_label_anchors.get(&id).copied() } else { None };
        self.open_git_graph(id, anchor);
    }

    /// A click on a project's branch: opens that project's Git graph under it, picking the project, or closes it.
    pub fn toggle_git_graph_for(&mut self, id: ProjectId, anchor: Point) {
        if self.popup == Some(Popup::GitGraph) && self.git_graph.project == Some(id) {
            self.dismiss_popup(true);
            return;
        }
        let same = self.selected == Some(id);
        if !same {
            self.select(id);
        }
        if self.graph_docked() {
            return if same { self.toggle_git_graph() } else { self.focus_docked_graph() };
        }
        self.open_git_graph(id, Some(anchor));
    }

    fn open_git_graph(&mut self, id: ProjectId, anchor: Option<Point>) {
        self.git_graph.anchor = anchor;
        self.prepare_git_graph(id, true);
        self.present(Popup::GitGraph);
        self.focus_request = Some(super::ids::graph());
    }

    // MARK: Docked, in place of the Log's commits (#179)

    /// The docked graph has the commits the Log of project `id` would list: not those of a file, of a comparison or of
    /// a push, nor of the folder the project is narrowed to, as the graph is the whole repository's.
    pub fn graph_has_log(&self, id: ProjectId) -> bool {
        self.selected == Some(id) && self.graph_is_open() && self.project(id).is_some_and(|p| p.history.is_none() && p.log_range.is_none() && p.only_folder().is_none())
    }

    /// The Log leaves the commits to the docked graph, and shows only what is picked in it: its message and files.
    pub fn graph_lists_log(&self, id: ProjectId) -> bool {
        !self.settings.log_list_with_graph && self.graph_has_log(id)
    }

    /// The list is a commit's message alone below the docked graph: nothing in it takes the keyboard.
    pub fn list_is_message(&self) -> bool {
        self.settings.log_details == super::settings::LogDetails::Message
            && self.selected.is_some_and(|id| self.tab_on_top(id) == Some(ProjectTab::Log) && self.graph_lists_log(id))
    }

    /// Lists the commits in the Log below a docked graph too, as for those older than the graph goes; or no more.
    pub fn toggle_log_list_with_graph(&mut self) {
        self.settings.log_list_with_graph = !self.settings.log_list_with_graph;
        self.settings.save();
        // The commit on screen stays, wherever it was picked.
        if let Some(id) = self.selected {
            self.show_log_pick_in_graph(id);
        }
        self.focus_list();
    }

    /// The commit the Log shows on its own while the docked graph lists them.
    pub(super) fn commit_in_log(&self, id: ProjectId) -> Option<String> {
        if self.tab_on_top(id) != Some(ProjectTab::Log) || !self.graph_lists_log(id) {
            return None;
        }
        self.project(id).and_then(|p| p.selected_commit()).map(|c| c.hash.clone())
    }

    /// The graph's details beside its commits: not over a list that shows the picked commit itself.
    pub fn shows_graph_details(&self) -> bool {
        self.settings.git_graph_details && !self.graph_details_are_below()
    }

    pub fn graph_details_are_below(&self) -> bool {
        self.graph_docked() && self.list_visible
    }

    /// A commit was picked in the graph. Docked, its message and files show below it, and the first file's diff.
    pub fn graph_commit_picked(&mut self) {
        self.git_graph.picked_by_hand = true;
        let Some(id) = self.selected.filter(|id| self.git_graph.project == Some(*id) && self.graph_is_open()) else { return };
        if self.git_graph.selected_commit_id.is_none() {
            return;
        }
        self.selected_group = None;
        let Some(p) = self.project_mut(id) else { return };
        // It listed a file's commits, or a comparison's: back to the branch's.
        if p.history.take().is_some() | p.log_range.take().is_some() {
            p.history_paths.clear();
            p.commits.clear();
            p.load_log(true, 0, None);
        }
        p.show_tab(ProjectTab::Log);
        p.browsed_path = None;
        p.revision_view = None;
        p.follows_list = true;
        // Closed with its ×, the diff comes back with a pick of the same commit too.
        let closed = p.selected_commit_file_id.is_none();
        if !self.take_graph_pick(id) {
            if closed {
                self.commit_selection_changed(id);
            } else {
                self.sync_viewer();
            }
        }
    }

    /// What is picked in the graph is what the Log shows. Returns whether that was something else until now.
    fn take_graph_pick(&mut self, id: ProjectId) -> bool {
        let g = &self.git_graph;
        let Some(hash) = &g.selected_commit_id else { return false };
        // Picked before a search that leaves them out, the others wait until they are listed again.
        let several = g.selected_commit_ids.contains(hash);
        let picks: Vec<&Commit> = g.rows.iter().map(|r| &r.commit).filter(|c| c.hash == *hash || several && g.selected_commit_ids.contains(&c.hash)).collect();
        let Some(p) = self.project(id).filter(|_| picks.iter().any(|c| c.hash == *hash)) else { return false };
        let same = p.selected_commit_ids.len() == picks.len() && picks.iter().all(|c| p.selected_commit_ids.contains(&c.hash));
        if same && p.selected_commit().is_some_and(|c| c.hash == *hash) {
            return false;
        }
        let (hash, picks) = (hash.clone(), picks.into_iter().cloned().collect::<Vec<_>>());
        let p = self.project_mut(id).expect("project");
        p.selected_commit_id = Some(hash);
        p.selected_commit_ids = picks.iter().map(|c| c.hash.clone()).collect();
        p.graph_picks = picks;
        self.commit_selection_changed(id);
        true
    }

    /// With the Log on top, the commit it shows is the one picked in the graph, however it came to be picked: a branch
    /// picked goes to its tip, and a commit that is gone makes way for another. Called before each frame.
    pub(super) fn follow_docked_graph(&mut self) {
        let Some(id) = self.selected.filter(|id| self.git_graph.project == Some(*id)) else { return };
        if self.tab_on_top(id) == Some(ProjectTab::Log) && self.graph_lists_log(id) {
            self.take_graph_pick(id);
        }
    }

    /// The Log shows a commit that was picked elsewhere (in the Annotate column, say): the docked graph picks it too, with
    /// those picked together with it. When it does not list them all, it picks nothing, and the Log goes on showing them.
    pub(super) fn mark_in_docked_graph(&mut self, hash: &str) {
        let Some(id) = self.selected.filter(|id| self.git_graph.project == Some(*id) && self.graph_is_open()) else { return };
        let mut together = self.project(id).map(|p| p.selected_commit_ids.clone()).filter(|ids| ids.contains(hash)).unwrap_or_default();
        together.insert(hash.to_string());
        let g = &mut self.git_graph;
        let all = g.rows.iter().filter(|r| together.contains(&r.commit.hash)).count() == together.len();
        g.selected_commit_id = all.then(|| hash.to_string());
        g.selected_commit_ids = if all { together } else { HashSet::new() };
    }

    /// The docked graph picks what the Log of project `id` shows, if it lists the commits in its place.
    pub(super) fn show_log_pick_in_graph(&mut self, id: ProjectId) {
        if let Some(hash) = self.commit_in_log(id) {
            self.mark_in_docked_graph(&hash);
        }
    }

    /// Nothing is picked in the docked graph for now: the Log is about to show other commits of project `id`.
    pub(super) fn clear_docked_pick(&mut self, id: ProjectId) {
        if self.git_graph.project == Some(id) && self.graph_is_open() {
            self.git_graph.selected_commit_id = None;
            self.git_graph.selected_commit_ids.clear();
        }
    }

    /// Shows a commit picked in the graph in the Log, with the same branches listed and the same search, and closes
    /// the graph, but for a docked one.
    pub fn show_commit_in_log(&mut self, hash: String) {
        self.show_commit_file_in_log(hash, None);
    }

    /// The same, with one of its files picked in the graph's details (#77), whose diff then shows.
    pub fn show_commit_file_in_log(&mut self, hash: String, file: Option<FileChange>) {
        let Some(id) = self.selected else { return };
        // Docked, the graph goes on listing the commits: the keyboard goes to the files below, or the file picked beside
        // the commits comes on screen.
        if self.git_graph.project == Some(id) && self.graph_is_open() && (file.is_some() || !self.settings.log_list_with_graph) {
            if self.git_graph.selected_commit_id.as_ref() != Some(&hash) {
                self.mark_in_docked_graph(&hash);
            }
            if let (Some(file), Some(p)) = (&file, self.project_mut(id)) {
                p.ask_for_commit_file(&hash, &file.path);
                p.selected_commit_file_id = Some(ChangeRow::change_id(file));
            }
            self.graph_commit_picked();
            if file.is_none() {
                self.focus_list();
            }
            return;
        }
        let query = self.git_graph.query.text.trim().to_string();
        let author = self.git_graph.author.clone();
        let index = self.git_graph.rows.iter().position(|r| r.commit.hash == hash).unwrap_or(0);
        let scope = self.git_graph.scope.clone();
        let commit = self.git_graph.rows.get(index).map(|r| r.commit.clone()).filter(|c| c.hash == hash);
        self.dismiss_popup(false);
        let Some(p) = self.project_mut(id) else { return };
        p.log_range = None;
        match scope {
            GraphScope::All => {
                p.log_all_branches = true;
                p.log_refs.clear();
            }
            GraphScope::Head => {
                p.log_all_branches = false;
                p.log_refs.clear();
            }
            GraphScope::Refs(names) => {
                p.log_all_branches = false;
                p.log_refs = names;
            }
        }
        p.log_query.set_text(&query);
        p.log_author = author;
        p.history = None;
        p.browsed_path = None;
        p.revision_view = None;
        p.follows_list = true;
        p.show_tab(ProjectTab::Log);
        p.pick_commit(Some(hash.clone()));
        // The history of the folder the project is narrowed to may not have it: it shows all the same.
        p.graph_picks = commit.filter(|_| p.only_folder().is_some()).into_iter().collect();
        self.list_visible = true;
        // Enough of the history in one go that the commit is in the list, however far down the graph it was.
        self.project_mut(id).expect("project").load_log(
            true,
            index + 50,
            Some(Box::new(move |app: &mut App| {
                if let Some(p) = app.project_mut(id) {
                    if p.commits.iter().any(|c| c.hash == hash) {
                        p.pick_commit(Some(hash));
                    }
                    // Kept by the files' loading when the commit has it.
                    if let Some(file) = &file {
                        if let Some(hash) = p.selected_commit_id.clone() {
                            p.ask_for_commit_file(&hash, &file.path);
                        }
                        p.selected_commit_file_id = Some(ChangeRow::change_id(file));
                    }
                }
                app.commit_selection_changed(id);
            })),
        );
        self.focus_list();
    }

    /// A commit named elsewhere (Annotate) shown in the Log of the current project.
    pub fn show_commit_in_history(&mut self, hash: String) {
        self.show_commit_in_log(hash);
    }
}

#[cfg(test)]
mod tests {
    use super::super::project::{CompareCounts, Project};
    use super::super::search::QuickItem;
    use super::super::settings::Settings;
    use super::*;
    use crate::core::git::ChangeKind;
    use std::path::Path;
    use std::time::Duration;

    fn git(dir: &Path, args: &[&str]) {
        crate::core::git::cmd(dir, args.iter().copied()).run().unwrap();
    }

    /// Repository `name` in `dir` with a remote, a commit that is not pushed, and `checked_out` beside main.
    fn repository(dir: &Path, name: &str, checked_out: &str) -> PathBuf {
        let root = dir.join(name);
        std::fs::create_dir_all(&root).unwrap();
        git(dir, &["init", "-q", "--bare", "-b", "main", &format!("{name}.git")]);
        git(&root, &["init", "-q", "-b", "main"]);
        for (key, value) in [("user.name", "Test Author"), ("user.email", "test@example.com"), ("commit.gpgsign", "false")] {
            git(&root, &["config", key, value]);
        }
        git(&root, &["commit", "-q", "--allow-empty", "-m", "Start"]);
        git(&root, &["remote", "add", "origin", &format!("../{name}.git")]);
        git(&root, &["push", "-q", "origin", "main"]);
        git(&root, &["checkout", "-q", "-b", checked_out]);
        git(&root, &["commit", "-q", "--allow-empty", "-m", "Not pushed"]);
        root
    }

    /// A commit that is not listed any more is gone only when it would be: it may be further down than was read (#179).
    #[test]
    fn a_commit_not_listed_may_be_further_down() {
        let rows = |hashes: &[&str]| {
            let commit = |hash: &&str| Commit {
                hash: hash.to_string(),
                parents: Vec::new(),
                author: "Test Author".into(),
                email: "test@example.com".into(),
                date: 0,
                refs: Vec::new(),
                subject: hash.to_string(),
                body: String::new(),
            };
            history::graph_layout(hashes.iter().map(commit).collect())
        };
        let before = rows(&["a", "b", "c", "d"]);
        let mut g = GitGraph { rows: rows(&["new", "a", "b"]), has_more: true, ..GitGraph::default() };
        assert!(!g.is_gone("c", &before), "the list ends above it");
        assert!(!g.is_gone("a", &before), "it is there");
        assert!(!g.is_gone("old", &before), "it was not there");
        g.rows = rows(&["new", "a", "b", "d"]);
        assert!(g.is_gone("c", &before), "one from below it is there");
        g.rows = rows(&["new", "a", "b"]);
        g.has_more = false;
        assert!(g.is_gone("c", &before), "that is all of them");
        g.is_capped = true;
        assert!(!g.is_gone("c", &before), "all it reads, not all there are");
    }

    /// "shop" (1) with feature/cart checked out, "blog" (2) with drafts.
    fn two_projects(dir: &Path) -> App {
        let mut app = App::new(Settings::load(&dir.join("settings.ini")));
        app.projects = vec![Project::new(1, repository(dir, "shop", "feature/cart")), Project::new(2, repository(dir, "blog", "drafts"))];
        app.next_project_id = 3;
        app.selected = Some(1);
        app
    }

    fn wait(app: &mut App, what: &str, done: impl Fn(&App) -> bool) {
        for _ in crate::patience() {
            app.tick();
            app.drain_events();
            if done(app) {
                return;
            }
            std::thread::sleep(Duration::from_millis(5));
        }
        panic!("timed out: {what}");
    }

    fn local_branches(app: &App) -> Vec<&str> {
        let mut names: Vec<&str> = app.git_graph.refs.iter().filter(|r| r.kind == RefKind::Local).map(|r| r.short_name.as_str()).collect();
        names.sort_unstable();
        names
    }

    /// Going from project to project and back (#162): the branches seen before are there at once, and are read anew.
    #[test]
    fn each_projects_branches_are_kept_for_the_next_time() {
        let dir = tempfile::tempdir().unwrap();
        let mut app = two_projects(dir.path());
        app.open_git_graph(1, None);
        assert!(local_branches(&app).is_empty(), "never read before");
        wait(&mut app, "shop's branches", |a| local_branches(a) == ["feature/cart", "main"] && a.git_graph.unpushed.len() == 1);
        app.dismiss_popup(true);
        app.open_git_graph(2, None);
        assert!(local_branches(&app).is_empty() && app.git_graph.unpushed.is_empty() && app.git_graph.remote_urls.is_empty());
        wait(&mut app, "blog's branches", |a| local_branches(a) == ["drafts", "main"]);
        app.dismiss_popup(true);

        git(&dir.path().join("shop"), &["branch", "search"]);
        app.open_git_graph(1, None);
        assert_eq!(local_branches(&app), ["feature/cart", "main"]);
        let g = &app.git_graph;
        assert!(g.unpushed.len() == 1 && g.remote_urls.contains_key("origin") && g.checked_out.contains("refs/heads/feature/cart"));
        assert!(g.expanded_paths.contains("local:feature"), "open where the current branch is, as when it has just been read");
        wait(&mut app, "the branch made meanwhile", |a| local_branches(a) == ["feature/cart", "main", "search"]);
        app.dismiss_popup(true);
        app.open_git_graph(2, None);
        assert_eq!(local_branches(&app), ["drafts", "main"]);
    }

    /// Closed before its branches were read: they are read on and there the next time. Another project's graph opened
    /// meanwhile never shows them.
    #[test]
    fn branches_still_being_read_are_for_their_own_project_alone() {
        let dir = tempfile::tempdir().unwrap();
        let mut app = two_projects(dir.path());
        app.open_git_graph(1, None);
        app.dismiss_popup(true);
        app.open_git_graph(2, None);
        for _ in crate::patience() {
            app.tick();
            app.drain_events();
            assert!(!local_branches(&app).contains(&"feature/cart"), "shop's branches in blog's graph");
            if local_branches(&app) == ["drafts", "main"] && !app.git_graph.unpushed.is_empty() {
                break;
            }
            std::thread::sleep(Duration::from_millis(5));
        }
        assert_eq!(local_branches(&app), ["drafts", "main"]);
        app.dismiss_popup(true);
        app.open_git_graph(1, None);
        app.dismiss_popup(true);
        wait(&mut app, "shop's branches, its graph closed", |a| local_branches(a) == ["feature/cart", "main"]);
    }

    fn commit(shop: &Path, file: &str, text: &str) {
        std::fs::write(shop.join(file), text).unwrap();
        git(shop, &["add", "-A"]);
        git(shop, &["commit", "-q", "-m", file]);
    }

    /// The Git graph of shop, where prices and search each forked from main with a file of their own.
    fn forked(dir: &Path) -> (App, PathBuf) {
        let mut app = two_projects(dir);
        let shop = dir.join("shop");
        for (branch, file, text) in [("prices", "prices.txt", "9.50\n12.00\n"), ("search", "search.txt", "find by name\n")] {
            git(&shop, &["checkout", "-q", "-b", branch, "main"]);
            commit(&shop, file, text);
        }
        git(&shop, &["checkout", "-q", "feature/cart"]);
        app.open_git_graph(1, None);
        wait(&mut app, "the branches", |a| local_branches(a) == ["feature/cart", "main", "prices", "search"]);
        (app, shop)
    }

    /// Chooses "Compare with Branch…" in a menu: the names in the picker, sorted.
    fn picker(app: &mut App, menu: Vec<MenuItem>) -> Vec<String> {
        let item = menu.into_iter().find(|i| i.title == l("Compare with Branch…", "与分支比较…")).unwrap();
        (item.action.unwrap())(app);
        assert_eq!(app.popup, Some(Popup::QuickOpen));
        listed(app)
    }

    fn listed(app: &mut App) -> Vec<String> {
        wait(app, "the branches to pick from", |a| !a.quick_open.is_indexing && !a.quick_open.items.is_empty());
        let mut names: Vec<String> = app.quick_open.items.iter().map(name_of).collect();
        names.sort_unstable();
        names
    }

    fn name_of(item: &QuickItem) -> String {
        match item {
            QuickItem::Ref { r, .. } => r.short_name.clone(),
            QuickItem::Revision(text) => format!("commit {text}"),
            _ => unreachable!(),
        }
    }

    /// Types `name` in the picker and takes it: the two sides compared, whether from where they forked, and the files.
    fn compared(app: &mut App, name: &str) -> Vec<String> {
        app.quick_open.field.set_text(name);
        app.update_quick_open();
        let place = app.quick_open.items.iter().position(|i| [name.to_string(), format!("commit {name}")].contains(&name_of(i))).unwrap();
        let before = app.projects[0].comparison.clone();
        app.activate_quick_item(Some(place));
        wait(app, "the comparison", |a| {
            let p = &a.projects[0];
            p.comparison != before && p.compare_counts.is_some() && !p.is_loading_compare
        });
        assert_eq!(app.popup, None);
        let c = app.projects[0].comparison.as_ref().unwrap();
        let ends = [c.title.clone(), c.other.as_ref().map_or("working tree".into(), |o| o.title.clone()), if c.fork_point { "fork" } else { "all" }.into()];
        ends.into_iter().chain(app.projects[0].compare_changes.iter().map(|c| format!("{:?} {}", c.kind, c.path))).collect()
    }

    fn menu_of(app: &mut App, branch: &str) -> Vec<MenuItem> {
        let row = app.git_graph.branch_rows().into_iter().find(|r| r.id == format!("ref:refs/heads/{branch}")).unwrap();
        app.graph_branch_menu(&row)
    }

    /// "Compare with Branch…" in the menu of a branch (#208): it stands where the working tree does in the Git menu's
    /// command of that name.
    #[test]
    fn a_branch_is_compared_with_the_one_picked_for_it() {
        let dir = tempfile::tempdir().unwrap();
        let (mut app, shop) = forked(dir.path());
        git(&shop, &["tag", "v1", "prices"]);
        let menu = menu_of(&mut app, "search");
        assert_eq!(picker(&mut app, menu), ["feature/cart", "main", "origin/main", "prices", "v1"], "not with itself");
        assert_eq!(compared(&mut app, "prices"), ["prices", "search", "fork", "Added search.txt"]);
        // A tag, or a commit typed, as it stands.
        let hash = history::resolve_commit("prices", &shop).unwrap()[..9].to_string();
        for name in ["v1", &hash] {
            let menu = menu_of(&mut app, "search");
            picker(&mut app, menu);
            assert_eq!(compared(&mut app, name), [name, "search", "all", "Deleted prices.txt", "Added search.txt"]);
        }

        // A branch that has not moved since has nothing of its own to show: what the other went on with.
        let menu = menu_of(&mut app, "main");
        assert_eq!(picker(&mut app, menu), ["feature/cart", "origin/main", "prices", "search", "v1"]);
        assert_eq!(compared(&mut app, "search"), ["main", "search", "fork", "Added search.txt"]);
        // The two at one commit.
        let menu = menu_of(&mut app, "main");
        picker(&mut app, menu);
        assert_eq!(compared(&mut app, "origin/main"), ["origin/main", "main", "fork"]);

        // A commit that is not there says so, and another can be typed.
        let menu = menu_of(&mut app, "search");
        picker(&mut app, menu);
        let before = app.projects[0].comparison.clone();
        app.quick_open.field.set_text("0ff1ce");
        app.update_quick_open();
        app.activate_quick_item(Some(app.quick_open.items.len() - 1));
        let missing = "0ff1ce";
        let said = lf!("No commit named “{missing}”", "找不到“{missing}”这个提交");
        wait(&mut app, "the message", |a| a.toast.as_ref().is_some_and(|t| t.text == said));
        assert_eq!((app.popup, &app.projects[0].comparison), (Some(Popup::QuickOpen), &before));
        app.dismiss_popup(true);

        // The Git menu's command is about the working tree again.
        app.show_compare_picker(None);
        assert_eq!(listed(&mut app), ["feature/cart", "main", "origin/main", "prices", "search", "v1"]);
        assert_eq!(compared(&mut app, "prices"), ["prices", "working tree", "fork"]);
    }

    /// From the menu of a commit, in the Git graph and in the Log. It stays as it is, and the branch moves.
    #[test]
    fn a_commit_is_compared_with_a_branch() {
        let dir = tempfile::tempdir().unwrap();
        let (mut app, shop) = forked(dir.path());
        let first = history::resolve_commit("main", &shop).unwrap();
        wait(&mut app, "the commits", |a| a.git_graph.rows.iter().any(|r| r.commit.hash == first));
        let place = app.git_graph.rows.iter().position(|r| r.commit.hash == first).unwrap();
        let menu = app.graph_commit_menu(place);
        assert_eq!(picker(&mut app, menu), ["feature/cart", "main", "origin/main", "prices", "search"]);
        assert_eq!(compared(&mut app, "search"), [&first[..7], "search", "all", "Added search.txt"], "the older one on the left");

        git(&shop, &["checkout", "-q", "search"]);
        commit(&shop, "more.txt", "by price, too\n");
        app.projects[0].refresh();
        wait(&mut app, "the new commit", |a| a.projects[0].compare_changes.len() == 2);

        // With commits on both, the branch picked is what it is compared with.
        let mine = history::commit("search", &shop).unwrap();
        let menu = app.log_commit_menu(&mine, 1);
        picker(&mut app, menu);
        assert_eq!(compared(&mut app, "prices"), ["prices", &mine.short_hash(), "all", "Added more.txt", "Deleted prices.txt", "Added search.txt"]);
    }

    /// Two branches picked together in the list are compared with each other, whichever is checked out: the one picked
    /// first on the left. Or what the second changed since they forked.
    #[test]
    fn two_branches_picked_together_are_compared() {
        let dir = tempfile::tempdir().unwrap();
        let (mut app, shop) = forked(dir.path());

        // As the list has it: a click, then a Ctrl+click.
        let rows = app.git_graph.branch_rows();
        let row = |name: &str| rows.iter().find(|r| r.id == format!("ref:refs/heads/{name}")).unwrap().clone();
        let titles = |items: &[MenuItem]| items.iter().map(|i| i.title.clone()).collect::<Vec<_>>();
        let (prices, search, main) = (row("prices"), row("search"), row("main"));
        app.pick_branch_row(&search);
        let alone = titles(&app.graph_branch_menu(&search));
        app.pick_branch_row(&prices);
        app.pick_branch_rows([search.id.clone(), prices.id.clone()].into(), &rows);
        let mut items = app.graph_branch_menu(&prices);
        let (a, b) = ("search", "prices");
        assert_eq!(titles(&items)[..3], [lf!("Compare {a} with {b}", "比较 {a} 与 {b}"), lf!("Show Changes on {b} Since Forking from {a}", "查看 {b} 自与 {a} 分叉以来的变更"), String::new()]);
        // The same on the other of the two, and nothing more on a branch beside them.
        assert_eq!(titles(&app.graph_branch_menu(&search))[3..], alone);
        assert_eq!(titles(&app.graph_branch_menu(&search))[0], titles(&items)[0]);
        assert_ne!(titles(&app.graph_branch_menu(&main))[0], titles(&items)[0]);

        let files = |a: &App| a.projects[0].compare_changes.iter().map(|c| (c.path.clone(), c.kind)).collect::<Vec<_>>();
        let compared = |a: &App| a.projects[0].compare_counts.is_some() && !a.projects[0].is_loading_compare;
        (items[0].action.take().unwrap())(&mut app);
        wait(&mut app, "the comparison", compared);
        assert_eq!(files(&app), [("prices.txt".to_string(), ChangeKind::Added), ("search.txt".into(), ChangeKind::Deleted)]);
        let c = app.projects[0].comparison.clone().unwrap();
        assert!(c.moves() && !c.fork_point && c.title == "search" && c.other.as_ref().unwrap().title == "prices");
        // The titles over the two sides of a file, without the commits.
        let sides = |app: &mut App, path: &str| {
            let p = &app.projects[0];
            let change = p.compare_changes.iter().find(|c| c.path == path).unwrap();
            let request = p.request_compared(change, p.comparison.as_ref().unwrap(), false);
            app.viewer.open(request.clone(), None, false);
            wait(app, "the diff", |a| a.viewer.request.as_ref() == Some(&request) && !a.viewer.is_loading && a.viewer.document().is_some());
            let (left, right) = app.titles_on_screen(app.viewer.document().unwrap());
            [left, right].map(|title| title.split(" · ").next().unwrap().to_string())
        };
        assert_eq!(sides(&mut app, "prices.txt"), ["search", "prices"]);
        assert_eq!(app.projects[0].compare_counts, Some(CompareCounts { newer: 1, older: 1 }));
        assert!(app.popup.is_none(), "the graph closes for the list");

        // The other way round.
        app.projects[0].compare_selected_id = Some(ChangeRow::file_id("prices.txt"));
        app.swap_comparison(1);
        wait(&mut app, "the comparison the other way round", |a| compared(a) && !a.projects[0].compare_changes.is_empty());
        assert_eq!(files(&app), [("prices.txt".to_string(), ChangeKind::Deleted), ("search.txt".into(), ChangeKind::Added)]);
        assert_eq!(app.projects[0].comparison.as_ref().unwrap().title, "prices");
        assert_eq!(sides(&mut app, "prices.txt"), ["prices", "search"]);
        assert_eq!(app.projects[0].compare_selected_id, Some(ChangeRow::file_id("prices.txt")));
        app.swap_comparison(1);
        wait(&mut app, "the comparison as it was", |a| compared(a) && !a.projects[0].compare_changes.is_empty());
        assert_eq!(app.projects[0].comparison, Some(c));

        // Since they forked: only what the second did, also swapped.
        (items[1].action.take().unwrap())(&mut app);
        wait(&mut app, "since they forked", |a| compared(a) && files(a).len() == 1);
        assert_eq!(files(&app), [("prices.txt".to_string(), ChangeKind::Added)]);
        assert_eq!(sides(&mut app, "prices.txt"), [lf!("Fork from {a}", "与 {a} 的分叉点"), b.to_string()]);
        app.swap_comparison(1);
        wait(&mut app, "since they forked, the other way round", |a| compared(a) && files(a).len() == 1);
        assert_eq!(files(&app), [("search.txt".to_string(), ChangeKind::Added)]);
        let tip = |name: &str| history::resolve_commit(name, &shop).unwrap();
        assert_eq!(app.projects[0].comparison.as_ref().unwrap().head(), Some(tip("search").as_str()));

        // A branch moves with its commits, and one that is deleted says so.
        git(&shop, &["checkout", "-q", "search"]);
        commit(&shop, "more.txt", "by price, too\n");
        app.projects[0].refresh();
        wait(&mut app, "the new commit", |a| files(a).len() == 2);
        git(&shop, &["checkout", "-q", "main"]);
        git(&shop, &["branch", "-q", "-D", "search"]);
        app.projects[0].refresh();
        wait(&mut app, "the branch gone", |a| a.projects[0].compare_error.is_some());
        assert!(app.projects[0].compare_error.as_ref().unwrap().starts_with("search") && files(&app).len() == 2);
    }

    #[test]
    fn the_branches_of_the_projects_looked_at_last_are_kept() {
        let dir = tempfile::tempdir().unwrap();
        let mut app = App::new(Settings::load(&dir.path().join("settings.ini")));
        app.projects = (1..=13).map(|id| Project::new(id, dir.path().join(format!("p{id}")))).collect();
        for id in 1..=13 {
            app.prepare_git_graph(id, true);
            assert!(app.git_graph.refs.is_empty());
            app.git_graph.refs = vec![branch(&format!("b{id}"), None)].into();
        }
        let kept = |a: &App| a.read_branches.iter().map(|(id, _)| *id).collect::<Vec<_>>();
        assert_eq!(kept(&app), (3..=12).collect::<Vec<_>>());
        app.prepare_git_graph(5, true);
        assert_eq!(local_branches(&app), ["b5"]);
        assert_eq!(kept(&app), [3, 4, 6, 7, 8, 9, 10, 11, 12, 13]);
        // A project that has left the list.
        app.projects.retain(|p| p.id != 4);
        app.prepare_git_graph(3, true);
        assert_eq!(local_branches(&app), ["b3"]);
        assert_eq!(kept(&app), [6, 7, 8, 9, 10, 11, 12, 13, 5]);
    }

    fn branch(name: &str, upstream: Option<&str>) -> GitRef {
        GitRef {
            name: format!("refs/heads/{name}"),
            short_name: name.into(),
            kind: RefKind::Local,
            target: "a".repeat(40),
            upstream: upstream.map(str::to_string),
            ahead: 0,
            behind: 2,
            upstream_gone: false,
            is_head: false,
            date: 0,
        }
    }

    #[test]
    fn the_current_branch_and_favorites_come_first_then_folders_then_names_in_natural_order() {
        let mut g = GitGraph { refs: ["test10", "release/v1", "zeta", "main", "test2", "feature/task10", "develop", "feature/task2"].iter().map(|name| branch(name, None)).collect::<Vec<_>>().into(), ..GitGraph::default() };
        g.refs[6].is_head = true;
        g.favorite_overrides.insert("refs/heads/zeta".into(), true);
        let ids = |g: &GitGraph| g.branch_rows().into_iter().map(|r| r.id).collect::<Vec<_>>();
        let expected = vec!["scope:all", "section:local", "ref:refs/heads/develop", "ref:refs/heads/main", "ref:refs/heads/zeta", "group:local:feature", "group:local:release", "ref:refs/heads/test2", "ref:refs/heads/test10"];
        assert_eq!(ids(&g), expected);
        g.refs.reverse();
        assert_eq!(ids(&g), expected);
        g.expanded_paths.insert("local:feature".into());
        let nested: Vec<_> = ids(&g).into_iter().filter(|id| id.starts_with("ref:refs/heads/feature/")).collect();
        assert_eq!(nested, vec!["ref:refs/heads/feature/task2", "ref:refs/heads/feature/task10"]);
        g.favorite_overrides.insert("refs/heads/main".into(), false);
        let rows = ids(&g);
        assert!(rows.iter().position(|id| id == "ref:refs/heads/main") > rows.iter().position(|id| id == "group:local:release"));
    }

    /// Drawn with every frame while the graph is docked (#165), the rows are made again only for what changes them.
    #[test]
    fn the_branch_rows_are_kept_until_something_they_show_changes() {
        let mut g = GitGraph { refs: ["main", "feature/cart"].iter().map(|name| branch(name, None)).collect::<Vec<_>>().into(), ..GitGraph::default() };
        let mut last = g.branch_listing();
        assert_eq!(last.rows, g.branch_rows());
        assert_eq!(last.ids, last.rows.iter().map(|r| r.id.clone()).collect::<Vec<_>>());
        assert!(Rc::ptr_eq(&last, &g.branch_listing()));
        let changes: [(&str, fn(&mut GitGraph)); 6] = [
            ("another branch", |g| g.refs.push(branch("search", None))),
            ("a folder opened", |g| assert!(g.expanded_paths.insert("local:feature".into()))),
            ("the filter", |g| g.branch_filter.set_text("sea")),
            ("the filter emptied", |g| g.branch_filter.set_text("")),
            ("a star", |g| assert_eq!(g.favorite_overrides.insert("refs/heads/search".into(), true), None)),
            ("a branch checked out lately", |g| g.recent_checkouts = vec!["feature/cart".into()]),
        ];
        for (what, change) in changes {
            change(&mut g);
            let now = g.branch_listing();
            assert!(!Rc::ptr_eq(&last, &now), "{what}");
            assert_eq!(now.rows, g.branch_rows(), "{what}");
            assert!(Rc::ptr_eq(&now, &g.branch_listing()), "{what}");
            last = now;
        }
    }

    #[test]
    fn favorite_defaults_are_branch_names_and_overrides_use_full_refs() {
        let mut g = GitGraph::default();
        for name in ["main", "master"] {
            let local = branch(name, None);
            assert!(g.is_favorite(&local));
            let remote = GitRef { name: format!("refs/remotes/origin/{name}"), kind: RefKind::Remote, ..local.clone() };
            assert!(g.is_favorite(&remote));
            assert!(!g.is_favorite(&branch(&format!("feature/{name}"), None)));
            let tag = GitRef { name: format!("refs/tags/{name}"), kind: RefKind::Tag, ..local };
            assert!(!g.is_favorite(&tag));
        }
        g.favorite_overrides.insert("refs/heads/main".into(), false);
        assert!(!g.is_favorite(&branch("main", None)));
    }

    #[test]
    fn origin_opens_by_default_but_its_subgroups_and_other_remotes_stay_closed() {
        let mut g = GitGraph { refs: ["origin/main", "origin/feature/task", "upstream/main"].iter().map(|name| GitRef {
            name: format!("refs/remotes/{name}"), short_name: (*name).into(), kind: RefKind::Remote,
            ..branch(name, None)
        }).collect::<Vec<_>>().into(), ..GitGraph::default() };
        let rows = g.branch_rows();
        for (id, depth) in [("section:remote", 0), ("group:remote:origin", 1), ("group:remote:upstream", 1), ("group:remote:origin/feature", 2), ("ref:refs/remotes/origin/main", 2)] {
            assert_eq!(rows.iter().find(|r| r.id == id).unwrap().depth, depth, "{id}");
        }
        assert!(rows.iter().any(|r| r.id == "ref:refs/remotes/origin/main"));
        assert!(rows.iter().any(|r| r.id == "group:remote:origin/feature"));
        assert!(!rows.iter().any(|r| r.id == "ref:refs/remotes/origin/feature/task"));
        assert!(!rows.iter().any(|r| r.id == "ref:refs/remotes/upstream/main"));
        g.expanded_paths.remove("remote:origin");
        g.reveal_head_path();
        assert!(!g.branch_rows().iter().any(|r| r.id == "ref:refs/remotes/origin/main"));
        g.branch_filter.text = "origin/main".into();
        assert!(g.branch_rows().iter().any(|r| r.id == "ref:refs/remotes/origin/main"));
        g.branch_filter.text.clear();
        assert!(!g.branch_rows().iter().any(|r| r.id == "ref:refs/remotes/origin/main"));
    }

    #[test]
    fn disambiguated_short_names_do_not_add_namespace_groups() {
        let mut g = GitGraph { refs: vec![GitRef { short_name: "heads/release/2026/v1".into(), is_head: true, ..branch("release/2026/v1", None) }].into(), ..GitGraph::default() };
        g.reveal_head_path();
        assert!(g.expanded_paths.contains("local:release/2026"));
        assert_eq!(g.branch_rows().last().unwrap().id, "ref:refs/heads/release/2026/v1");
    }

    #[test]
    fn paths_default_closed_except_head_and_refresh_respects_manual_collapse() {
        let mut g = GitGraph { refs: vec![branch("release/2026/v1", None), branch("plain", None), GitRef { is_head: true, ..branch("feature/team/task", None) }, branch("release/2025/v2", None)].into(), ..GitGraph::default() };
        g.reveal_head_path();
        assert_eq!(g.branch_rows().iter().map(|r| r.id.as_str()).collect::<Vec<_>>(), vec!["scope:all", "section:local", "group:local:feature", "group:local:feature/team", "ref:refs/heads/feature/team/task", "group:local:release", "ref:refs/heads/plain"]);
        let rows = g.branch_rows();
        let group = rows.iter().find(|r| r.id == "group:local:release").unwrap();
        assert!(!group.is_selectable());
        assert!(matches!(group.kind, BranchRowKind::Group { count: 2, expanded: false, .. }));
        g.expanded_paths.remove("local:feature");
        g.reveal_head_path();
        assert!(!g.expanded_paths.contains("local:feature"));
        g.refs[2].is_head = false;
        g.refs[0].is_head = true;
        g.reveal_head_path();
        assert!(g.expanded_paths.contains("local:release/2026"));
    }

    #[test]
    fn search_reveals_paths_and_restores_collapse_with_namespaces_separate() {
        let mut g = GitGraph::default();
        let local = branch("origin/team/task", None);
        g.refs = vec![local.clone(), GitRef { kind: RefKind::Remote, name: "refs/remotes/origin/team/task".into(), ..local.clone() }, GitRef { kind: RefKind::Tag, name: "refs/tags/origin/team/task".into(), ..local }].into();
        g.expanded_paths.insert("local:origin".into());
        assert!(g.branch_rows().iter().any(|r| r.id == "group:remote:origin/team"));
        assert!(!g.branch_rows().iter().any(|r| r.id == "group:tags:origin"));
        for query in ["ORIGIN/team", "task"] {
            g.branch_filter.text = query.into();
            let rows = g.branch_rows();
            assert_eq!(rows.iter().filter(|r| matches!(r.kind, BranchRowKind::Ref(_))).count(), 3);
            assert_eq!(rows.iter().find(|r| r.id == "ref:refs/heads/origin/team/task").unwrap().depth, 2);
        }
        g.branch_filter.text.clear();
        assert!(!g.branch_rows().iter().any(|r| matches!(r.kind, BranchRowKind::Ref(_))));
        assert_eq!(g.expanded_paths.len(), 2);
        assert!(g.collapsed_sections.contains("tags"));
    }

    #[test]
    fn only_a_branch_no_work_tree_has_checked_out_updates_from_its_upstream() {
        let none = HashSet::new();
        let feature = branch("feature", Some("origin/feature"));
        assert_eq!(updatable_upstream(&feature, &none), Some("origin/feature"));
        // The one checked out here pulls; one checked out in another work tree is git's to refuse.
        assert_eq!(updatable_upstream(&GitRef { is_head: true, ..feature.clone() }, &none), None);
        let elsewhere: HashSet<String> = ["refs/heads/feature".to_string()].into();
        assert_eq!(updatable_upstream(&feature, &elsewhere), None);
        // Nothing to update from.
        assert_eq!(updatable_upstream(&branch("solo", None), &none), None);
        assert_eq!(updatable_upstream(&GitRef { upstream_gone: true, ..feature.clone() }, &none), None);
        // Remote branches and tags are not updated this way.
        let remote = GitRef { name: "refs/remotes/origin/feature".into(), short_name: "origin/feature".into(), kind: RefKind::Remote, upstream: None, ..feature };
        assert_eq!(updatable_upstream(&remote, &none), None);
    }

    #[test]
    fn kept_folds_replace_the_first_look_and_a_later_checkout_still_opens_its_folder() {
        let refs = vec![GitRef { is_head: true, ..branch("feature/team/alpha", None) }, branch("release/v1", None), branch("main", None)];
        // Nothing kept: tags closed, origin open, the current branch's folders open.
        let mut g = GitGraph { refs: refs.clone().into(), ..GitGraph::default() };
        g.reveal_head_path();
        assert!(g.collapsed_sections.contains("tags"));
        assert!(g.expanded_paths.contains("remote:origin") && g.expanded_paths.contains("local:feature/team"));
        // Kept: exactly what was kept, the current branch's folder too.
        let kept = BranchFolds { closed_sections: vec!["local".into(), "nonsense".into()], open_folders: vec!["remote:origin/release".into()] };
        let mut g = GitGraph::default();
        g.restore_folds(&kept);
        g.refs = refs.into();
        g.reveal_head_path();
        assert_eq!(g.collapsed_sections, ["local"].into_iter().collect());
        assert_eq!(g.expanded_paths, ["remote:origin/release".to_string()].into_iter().collect());
        assert!(!g.branch_rows().iter().any(|r| r.id == "ref:refs/heads/main"), "the local section stays closed");
        let mut again = g.folds();
        again.closed_sections.push("nonsense".into());
        assert_eq!(again, kept);
        // A checkout made afterwards opens the new branch's folders, as it always did.
        g.refs = vec![branch("feature/team/alpha", None), GitRef { is_head: true, ..branch("release/v1", None) }].into();
        g.reveal_head_path();
        assert!(g.expanded_paths.contains("local:release"));
        // Kept, with nothing checked out at first (a detached HEAD): the branch checked out next still opens its folder.
        let mut g = GitGraph::default();
        g.restore_folds(&kept);
        g.refs = vec![branch("feature/team/alpha", None), branch("release/v1", None)].into();
        g.reveal_head_path();
        assert_eq!(g.expanded_paths, ["remote:origin/release".to_string()].into_iter().collect());
        g.refs = vec![GitRef { is_head: true, ..branch("feature/team/alpha", None) }, branch("release/v1", None)].into();
        g.reveal_head_path();
        assert!(g.expanded_paths.contains("local:feature/team"));
    }

    #[test]
    fn folding_the_branch_list_is_kept_for_its_repository_across_launches() {
        let dir = tempfile::tempdir().unwrap();
        let file = dir.path().join("settings.ini");
        let mut app = App::new(super::super::settings::Settings::load(&file));
        app.git_graph.root = Some(PathBuf::from("/w/shop"));
        let section = |key: &'static str| BranchRow { id: format!("section:{key}"), depth: 0, full_name: false, kind: BranchRowKind::Section { key, title: key.into(), count: 1, expanded: true } };
        let folder = |key: &str| BranchRow { id: format!("group:{key}"), depth: 1, full_name: false, kind: BranchRowKind::Group { key: key.into(), title: key.into(), count: 1, expanded: false } };
        app.pick_branch_row(&section("local"));
        app.pick_branch_row(&folder("remote:origin/release"));
        let kept = super::super::settings::Settings::load(&file).branch_folds;
        assert_eq!(kept.len(), 1);
        let folds = &kept["/w/shop"];
        assert_eq!(folds.closed_sections.iter().collect::<HashSet<_>>(), ["local", "tags"].iter().map(|s| s.to_string()).collect::<Vec<_>>().iter().collect());
        assert_eq!(folds.open_folders.iter().collect::<HashSet<_>>(), ["remote:origin", "remote:origin/release"].iter().map(|s| s.to_string()).collect::<Vec<_>>().iter().collect());
        // Folded again as it was: the same line, nothing to write.
        app.pick_branch_row(&folder("remote:origin/release"));
        app.pick_branch_row(&folder("remote:origin/release"));
        assert_eq!(super::super::settings::Settings::load(&file).branch_folds, kept);
    }

    #[test]
    fn recent_branches_section_filters_existing_caps_at_five_and_resolves_row_ref_name() {
        let mut g = GitGraph {
            refs: vec![
                GitRef { is_head: true, ..branch("main", None) },
                branch("develop", Some("origin/develop")),
                branch("feature/team/alpha", None),
                branch("feature/team/beta", None),
                branch("release/v1", None),
                branch("release/v2", None),
            ]
            .into(),
            recent_checkouts: ["main", "deleted", "1a2b3c4d", "develop", "feature/team/alpha", "feature/team/beta", "release/v1", "release/v2"]
                .into_iter()
                .map(str::to_string)
                .collect(),
            ..GitGraph::default()
        };
        let rows = g.branch_rows();
        assert_eq!(rows[0].id, "scope:all");
        assert_eq!(rows[1].id, "section:recent");
        let recent: Vec<&BranchRow> = rows.iter().filter(|r| r.id.starts_with("recent:ref:")).collect();
        assert_eq!(
            recent.iter().map(|r| r.id.as_str()).collect::<Vec<_>>(),
            vec![
                "recent:ref:refs/heads/main",
                "recent:ref:refs/heads/develop",
                "recent:ref:refs/heads/feature/team/alpha",
                "recent:ref:refs/heads/feature/team/beta",
                "recent:ref:refs/heads/release/v1",
            ]
        );
        assert!(recent.iter().all(|r| r.full_name));
        assert_eq!(row_ref_name(&recent[1].id), Some("refs/heads/develop"));

        g.collapsed_sections.insert("recent");
        assert!(!g.branch_rows().iter().any(|r| r.id.starts_with("recent:ref:")));
        g.branch_filter.text = "beta".into();
        assert_eq!(
            g.branch_rows().iter().filter(|r| r.id.starts_with("recent:ref:")).map(|r| r.id.as_str()).collect::<Vec<_>>(),
            vec!["recent:ref:refs/heads/feature/team/beta"]
        );
        g.branch_filter.text.clear();
        assert!(!g.branch_rows().iter().any(|r| r.id.starts_with("recent:ref:")));

        // With five local branches it would only repeat the list below (#202); remote ones do not count.
        g.collapsed_sections.remove("recent");
        let mut refs: Vec<GitRef> = g.refs.iter().filter(|r| r.name != "refs/heads/release/v2").cloned().collect();
        assert_eq!(refs.len(), 5);
        refs.push(GitRef { kind: RefKind::Remote, name: "refs/remotes/origin/develop".into(), short_name: "origin/develop".into(), ..branch("develop", None) });
        g.refs = refs.into();
        assert!(!g.branch_rows().iter().any(|r| r.id == "section:recent" || r.id.starts_with("recent:ref:")));
        assert!(g.branch_rows().iter().any(|r| r.id == "section:local"));
    }
}
