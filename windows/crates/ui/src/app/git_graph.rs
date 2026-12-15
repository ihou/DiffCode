//! The Git graph dropdown: the repository's branches and tags, and the commit graph of whichever is picked.
//!
//! Loaded when the dropdown opens and let go when it closes, so nothing is kept around for a dropdown that is closed.

use std::collections::{HashMap, HashSet};
use std::path::PathBuf;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Arc;
use std::time::Duration;

use super::change_tree::ChangeRow;
use super::project::{ProjectId, ProjectTab};
use super::{App, MenuItem, Popup};
use crate::core::git::{self, Commit, FileChange, LogAuthor};
use crate::core::history::{self, GitRef, GraphRow, RefKind, RefLabel};
use crate::core::{commit_places, ref_edits};
use crate::core::lang::l;
use crate::core::lf;
use crate::geom::Point;
use crate::icons::Icon;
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
/// The most commits the dropdown loads; the Log, with its search, is the place for older history.
pub const MAX_COMMITS: usize = 1200;
/// How many of the scope's newest commits the search looks through, whole messages and all (#78).
pub const SEARCH_LIMIT: usize = 20_000;
/// How many recently checked-out local branches the Recent section lists.
pub const MAX_RECENT_BRANCHES: usize = 5;

/// What the pane on the right shows of the selected commit (#77): its whole message and the files it changed.
pub struct GraphDetails {
    pub hash: String,
    pub message: String,
    pub files: Vec<FileChange>,
    /// The branches that hold it (#82), local ones first; None while they are read.
    pub branches: Option<Vec<String>>,
}

pub struct GitGraph {
    pub project: Option<ProjectId>,
    pub scope: GraphScope,
    pub refs: Vec<GitRef>,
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
    /// There is more history than `MAX_COMMITS`, and the dropdown stops there.
    pub is_capped: bool,
    pub is_loading: bool,
    pub error: Option<String>,
    pub selected_commit_id: Option<String>,
    /// Every selected commit (Ctrl+click), for comparing two. Includes `selected_commit_id`.
    pub selected_commit_ids: HashSet<String>,
    pub selected_branch_id: Option<String>,
    /// Every branch row Ctrl+clicked (#73), whose branches the graph shows together. Includes `selected_branch_id`.
    pub selected_branch_ids: HashSet<String>,
    pub branch_filter: TextField,
    pub collapsed_sections: HashSet<&'static str>,
    pub favorite_overrides: HashMap<String, bool>,
    pub expanded_paths: HashSet<String>,
    revealed_head: Option<String>,
    /// Where the dropdown hangs from (the branch label); None for the top left corner.
    pub anchor: Option<Point>,
    pub graph_scroll: Scroll,
    pub branch_scroll: Scroll,
    /// Scroll the selected commit into view at the next draw.
    pub reveal: bool,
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
            refs: Vec::new(),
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
            error: None,
            selected_commit_id: None,
            selected_commit_ids: HashSet::new(),
            selected_branch_id: Some("scope:all".into()),
            selected_branch_ids: HashSet::new(),
            branch_filter: TextField::new(),
            collapsed_sections: ["tags"].into_iter().collect(),
            favorite_overrides: HashMap::new(),
            expanded_paths: ["remote:origin".to_string()].into_iter().collect(),
            revealed_head: None,
            anchor: None,
            graph_scroll: Scroll::default(),
            branch_scroll: Scroll::default(),
            reveal: false,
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

    fn reveal_head_path(&mut self) {
        let head = self.refs.iter().find(|r| r.kind == RefKind::Local && r.is_head);
        let name = head.map(|r| r.name.clone());
        if name == self.revealed_head { return; }
        self.revealed_head = name;
        if let Some(head) = head {
            let parts: Vec<_> = ref_path(head).split('/').collect();
            for depth in 1..parts.len() {
                self.expanded_paths.insert(format!("local:{}", parts[..depth].join("/")));
            }
        }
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

    /// Shows what the search finds among the commits read for it.
    fn apply_search(&mut self) {
        let Some(all) = &self.searched else { return };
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
        self.rows = rows;
        self.linked = Some(found);
        self.lane_count = self.rows.iter().map(|r| r.width as usize).max().unwrap_or(1).max(1);
        self.has_more = false;
        self.is_capped = truncated;
        if !self.selected_commit_id.as_ref().is_some_and(|s| self.rows.iter().any(|r| &r.commit.hash == s)) {
            self.selected_commit_id = self.rows.first().map(|r| r.commit.hash.clone());
            self.selected_commit_ids = self.selected_commit_id.iter().cloned().collect();
            self.reveal = true;
        }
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
        let head = self.rows.iter().find(|r| r.commit.refs.iter().any(|x| x == "HEAD" || x.starts_with("HEAD -> ")));
        head.or(self.rows.first()).map(|r| r.commit.hash.clone())
    }
}

/// What `git log` lists for `scope`.
pub fn scope_arguments(scope: &GraphScope) -> Vec<String> {
    match scope {
        GraphScope::All => vec!["--all".into()],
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

    /// Called as the dropdown opens: reloads, since commits and branches may have moved since last time.
    fn prepare_git_graph(&mut self, id: ProjectId) {
        let Some(url) = self.project(id).map(|p| p.url.clone()) else { return };
        let favorites = self.settings.branch_favorites.get(&url.to_string_lossy().into_owned()).cloned().unwrap_or_default();
        let g = &mut self.git_graph;
        if g.project != Some(id) {
            *g = GitGraph { anchor: g.anchor, ..GitGraph::default() };
            g.project = Some(id);
            g.root = Some(url);
        }
        g.favorite_overrides = favorites;
        g.drop_search();
        g.graph_scroll = Scroll::default();
        g.reveal = true;
        self.reload_git_graph();
        self.focus_request = Some(super::ids::graph());
    }

    /// Reads the branches and the graph again, keeping what is picked (after a checkout, a fetch or a push).
    pub fn reload_git_graph(&mut self) {
        self.git_graph.drop_search();
        self.git_graph.authors_scope = None;
        self.reload_graph_refs();
        self.load_git_graph(true);
    }

    /// Lets go of everything loaded; the dropdown is closed.
    pub fn release_git_graph(&mut self) {
        let g = &mut self.git_graph;
        g.generation += 1;
        g.refs_generation += 1;
        g.commits = Vec::new();
        g.rows = Vec::new();
        g.details = None;
        g.details_for = None;
        g.drop_search();
        g.is_loading = false;
    }

    fn reload_graph_refs(&mut self) {
        let Some(root) = self.git_graph.root.clone() else { return };
        self.git_graph.refs_generation += 1;
        let generation = self.git_graph.refs_generation;
        self.jobs.spawn(
            move || {
                let remote_urls = ref_edits::remote_urls(&root);
                let unpushed = commit_places::unpushed_commits(&root, &remote_urls);
                let recent = history::recent_branches(&root);
                (history::refs(&root).unwrap_or_default(), git::checked_out_branches(&root), remote_urls, unpushed, recent)
            },
            move |app: &mut App, (refs, checked_out, remote_urls, unpushed, recent): (Vec<GitRef>, HashSet<String>, HashMap<String, String>, HashSet<String>, Vec<String>)| {
                if app.git_graph.refs_generation != generation {
                    return;
                }
                app.git_graph.checked_out = checked_out;
                app.git_graph.on_github = commit_places::is_on_github(&remote_urls);
                app.git_graph.remote_urls = remote_urls;
                app.git_graph.unpushed = unpushed;
                if refs != app.git_graph.refs {
                    app.git_graph.refs = refs;
                    app.git_graph.reveal_head_path();
                }
                if recent != app.git_graph.recent_checkouts {
                    app.git_graph.recent_checkouts = recent;
                }
            },
        );
    }

    pub fn load_git_graph(&mut self, reset: bool) {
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
        g.is_loading = true;
        let skip = if reset { 0 } else { g.commits.len() };
        let scope = g.scope.clone();
        self.jobs.spawn(
            move || match &scope {
                GraphScope::All => git::log(&root, skip, PAGE_SIZE, "", true, None),
                GraphScope::Head => git::log(&root, skip, PAGE_SIZE, "", false, None),
                GraphScope::Refs(names) => git::log_scope(&root, skip, PAGE_SIZE, "", names, None),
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
                g.rows = history::graph_layout(g.commits.clone());
                g.linked = None;
                g.lane_count = g.rows.iter().map(|r| r.width as usize).max().unwrap_or(1).max(1);
                let full = page.len() >= PAGE_SIZE;
                g.has_more = full && g.commits.len() < MAX_COMMITS;
                g.is_capped = full && !g.has_more;
                g.error = failure;
                g.is_loading = false;
                let selected_present = g.selected_commit_id.as_ref().is_some_and(|s| g.rows.iter().any(|r| &r.commit.hash == s));
                if !selected_present {
                    g.selected_commit_id = g.initial_selection();
                    g.selected_commit_ids = g.selected_commit_id.iter().cloned().collect();
                    g.reveal = true;
                }
            },
        );
    }

    // MARK: Search (#78)

    /// The search box's text or the author picked changed; `was`: whether a filter was on before.
    pub fn graph_filter_changed(&mut self, was: bool) {
        if self.git_graph.is_filtering() {
            self.graph_search();
        } else if was {
            // Back to the whole graph, paged as before.
            self.git_graph.drop_search();
            self.git_graph.graph_scroll = Scroll::default();
            self.load_git_graph(true);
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
            g.apply_search();
            return;
        }
        // Typing on while they are read: the search runs on what the box holds once they are in.
        if g.searching_scope.as_ref() == Some(&g.scope) {
            return;
        }
        g.generation += 1;
        let generation = g.generation;
        g.is_loading = true;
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
                g.is_loading = false;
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
                g.apply_search();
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
            return;
        };
        // Drawn each frame: asks once for each commit picked.
        if g.details_for.as_deref() == Some(commit.hash.as_str()) {
            return;
        }
        g.details_for = Some(commit.hash.clone());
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
                Some(GraphDetails { hash: commit.hash.clone(), message, files, branches: None })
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
            }
            BranchRowKind::Group { key, .. } => {
                if !self.git_graph.branch_filter.text.trim().is_empty() { return; }
                let paths = &mut self.git_graph.expanded_paths;
                if !paths.remove(key) { paths.insert(key.clone()); }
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
        g.graph_scroll = Scroll::default();
        self.load_git_graph(true);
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
        items.push(MenuItem::separator());
        {
            let (hash, short) = (hash.clone(), short.clone());
            items.push(MenuItem::new(l("New Branch Here…", "在此新建分支…"), move |app| app.new_branch_from(Some(hash), Some(short), None, id)));
        }
        {
            let c = commit.clone();
            items.push(MenuItem::new(l("New Tag Here…", "在此新建标签…"), move |app| app.new_tag(c, id)));
        }
        {
            let (hash, short) = (hash.clone(), short.clone());
            items.push(MenuItem::new(l("Checkout Revision…", "检出此版本…"), move |app| app.checkout_revision(hash, short, id)));
        }
        items.push(MenuItem::separator());
        let commits = self.menu_commits(&commit, &self.git_graph.selected_commit_ids.clone(), &list);
        // While searching, the branch's commits are told apart by the ones on screen joined up through those left out;
        // what the menu acts on keeps its own parents.
        let linked = self.git_graph.linked.clone().unwrap_or_else(|| list.clone());
        self.add_history_edit_items(&mut items, &commit, commits, &linked, id);
        items.push(MenuItem::separator());
        {
            let (hash, short) = (hash.clone(), short.clone());
            items.push(MenuItem::new(l("Export Archive…", "导出压缩包…"), move |app| app.export_archive(hash, short, id)));
        }
        items.push(self.review_item(&hash, &short, id));
        items.push(MenuItem::separator());
        let subject = commit.subject.clone();
        items.push(MenuItem::new(l("Copy Hash", "复制哈希"), move |app| app.copy_text(hash)));
        items.push(MenuItem::new(l("Copy Message", "复制提交信息"), move |app| app.copy_text(subject)));
        items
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
        self.graph_ref_menu(&r.clone())
    }

    /// The right-click menu of labels on a commit (#36): the branch's or tag's own for one; for the labels a "+N"
    /// stands for, one item each that opens that one's menu in the same place. Empty when none of them is a branch or
    /// tag the dropdown knows.
    pub fn graph_label_menu(&mut self, labels: &[RefLabel], at: Point) -> Vec<MenuItem> {
        let found: Vec<GitRef> = labels.iter().filter_map(|l| self.graph_ref(l)).collect();
        if labels.len() == 1 {
            return found.first().map(|r| self.graph_ref_menu(r)).unwrap_or_default();
        }
        found
            .into_iter()
            .map(|r| {
                MenuItem::new(format!("{} ›", r.short_name), move |app| {
                    let items = app.graph_ref_menu(&r);
                    app.open_menu(at, items);
                })
            })
            .collect()
    }

    /// A double-click on a branch, in the list or on a commit, checks it out; on a tag, it asks first, as Checkout Tag…
    /// does.
    pub fn graph_checkout_label(&mut self, label: &RefLabel) {
        if let Some(r) = self.graph_ref(label) {
            self.graph_checkout(r);
        }
    }

    pub fn graph_checkout(&mut self, r: GitRef) {
        if let Some(id) = self.git_graph.project {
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

    /// Ctrl+Shift+`: opens the current project's Git graph under its branch in the sidebar, or closes it.
    pub fn toggle_git_graph(&mut self) {
        if self.popup == Some(Popup::GitGraph) {
            self.dismiss_popup(true);
            return;
        }
        let Some(id) = self.selected else { return };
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
        if self.selected != Some(id) {
            self.select(id);
        }
        self.open_git_graph(id, Some(anchor));
    }

    fn open_git_graph(&mut self, id: ProjectId, anchor: Option<Point>) {
        self.git_graph.anchor = anchor;
        self.prepare_git_graph(id);
        self.present(Popup::GitGraph);
        self.focus_request = Some(super::ids::graph());
    }

    /// Shows a commit picked in the graph in the Log, with the same branches listed and the same search, and closes
    /// the graph.
    pub fn show_commit_in_log(&mut self, hash: String) {
        self.show_commit_file_in_log(hash, None);
    }

    /// The same, with one of its files picked in the graph's details (#77), whose diff then shows.
    pub fn show_commit_file_in_log(&mut self, hash: String, file: Option<FileChange>) {
        let Some(id) = self.selected else { return };
        let query = self.git_graph.query.text.trim().to_string();
        let author = self.git_graph.author.clone();
        let index = self.git_graph.rows.iter().position(|r| r.commit.hash == hash).unwrap_or(0);
        let scope = self.git_graph.scope.clone();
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
        p.tab = ProjectTab::Log;
        p.selected_commit_id = Some(hash.clone());
        p.selected_commit_ids = [hash.clone()].into_iter().collect();
        self.list_visible = true;
        // Enough of the history in one go that the commit is in the list, however far down the graph it was.
        self.project_mut(id).expect("project").load_log(
            true,
            index + 50,
            Some(Box::new(move |app: &mut App| {
                if let Some(p) = app.project_mut(id) {
                    if p.commits.iter().any(|c| c.hash == hash) {
                        p.selected_commit_id = Some(hash);
                    }
                    // Kept by the files' loading when the commit has it.
                    if let Some(file) = &file {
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
    use super::*;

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
        let mut g = GitGraph { refs: ["test10", "release/v1", "zeta", "main", "test2", "feature/task10", "develop", "feature/task2"].iter().map(|name| branch(name, None)).collect(), ..GitGraph::default() };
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
        }).collect(), ..GitGraph::default() };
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
        let mut g = GitGraph { refs: vec![GitRef { short_name: "heads/release/2026/v1".into(), is_head: true, ..branch("release/2026/v1", None) }], ..GitGraph::default() };
        g.reveal_head_path();
        assert!(g.expanded_paths.contains("local:release/2026"));
        assert_eq!(g.branch_rows().last().unwrap().id, "ref:refs/heads/release/2026/v1");
    }

    #[test]
    fn paths_default_closed_except_head_and_refresh_respects_manual_collapse() {
        let mut g = GitGraph { refs: vec![branch("release/2026/v1", None), branch("plain", None), GitRef { is_head: true, ..branch("feature/team/task", None) }, branch("release/2025/v2", None)], ..GitGraph::default() };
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
        g.refs = vec![local.clone(), GitRef { kind: RefKind::Remote, name: "refs/remotes/origin/team/task".into(), ..local.clone() }, GitRef { kind: RefKind::Tag, name: "refs/tags/origin/team/task".into(), ..local }];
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
    fn recent_branches_section_filters_existing_caps_at_five_and_resolves_row_ref_name() {
        let mut g = GitGraph {
            refs: vec![
                GitRef { is_head: true, ..branch("main", None) },
                branch("develop", Some("origin/develop")),
                branch("feature/team/alpha", None),
                branch("feature/team/beta", None),
                branch("release/v1", None),
                branch("release/v2", None),
            ],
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
    }
}
