//! A repository in the sidebar, with its live status and per-project UI state.

use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::sync::{Condvar, Mutex};
use std::time::{Duration, Instant};

use super::listing::Versioned;
use super::one_folder::{is_under, Narrowed};
use super::change_tree::{self, ChangeRow};
use super::file_details;
use super::file_tree::{self, FileTreeIndex, TreeRow};
use super::jobs::Jobs;
use super::polling::Polled;
use super::AppCallback;
use crate::canvas::Inclusion;
use crate::core::commit::{ChangeLine, CommitResult};
use crate::core::commit_places;
use crate::core::diff::{DiffRequest, Source};
use crate::core::fuzzy::{self, Ranked};
use crate::core::git::{self, ChangeKind, Commit, FileChange, RepoStatus, Stage, EMPTY_TREE, INDEX_REV};
use crate::core::history;
use crate::core::history_edits::{self, StashEntry};
use crate::core::lang::l;
use crate::core::lf;
use crate::core::remote::{self, ConflictBase, RepoOperation};
use crate::core::watcher::FileWatcher;

pub type ProjectId = u64;

/// At most this many repositories read their status at once (#113): refreshing a folder of hundreds of repositories
/// started a git for each at the same moment.
const STATUS_AT_ONCE: usize = 8;
static STATUS_TURNS: (Mutex<usize>, Condvar) = (Mutex::new(0), Condvar::new());

/// A turn to read a repository's status, waited for while `STATUS_AT_ONCE` others are read; given back when dropped.
struct StatusTurn;

impl StatusTurn {
    fn take() -> StatusTurn {
        let (busy, freed) = &STATUS_TURNS;
        let mut running = busy.lock().unwrap_or_else(|e| e.into_inner());
        while *running >= STATUS_AT_ONCE {
            running = freed.wait(running).unwrap_or_else(|e| e.into_inner());
        }
        *running += 1;
        StatusTurn
    }
}

impl Drop for StatusTurn {
    fn drop(&mut self) {
        let (busy, freed) = &STATUS_TURNS;
        *busy.lock().unwrap_or_else(|e| e.into_inner()) -= 1;
        freed.notify_one();
    }
}

/// What the list column shows. The file tree lives in the sidebar and is always there.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ProjectTab {
    Changes,
    Log,
}

/// What changes when a linked work tree is added to a repository or goes from it.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum WorktreesStamp {
    /// When the folder git keeps them in last changed; None without one.
    Folder(Option<std::time::SystemTime>),
    /// On another computer (#166), those the look at its status found.
    Listed(String),
}

impl WorktreesStamp {
    pub fn is_none(&self) -> bool {
        match self {
            WorktreesStamp::Folder(changed) => changed.is_none(),
            WorktreesStamp::Listed(found) => found.is_empty(),
        }
    }
}

/// The Log narrowed to one file's commits, or to the commits that changed some of its lines.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct HistoryFilter {
    /// The file's path in `rev`, or the folder's.
    pub path: String,
    /// 1-based lines of the file as `rev` has it; None for the whole file.
    pub lines: Option<(usize, usize)>,
    /// Where the history starts, and where `lines` are counted.
    pub rev: String,
    /// `path` is a folder: the Log lists the commits that changed anything under it, and each commit only what it
    /// changed there.
    pub folder: bool,
}

impl HistoryFilter {
    pub fn name(&self) -> &str {
        crate::core::util::file_name(&self.path)
    }

    /// For a folder's history, whether a commit's change is in the folder: a file moved out of it or into it counts.
    pub fn holds(&self, change: &FileChange) -> bool {
        is_under(&self.path, &change.path) || change.old_path.as_deref().is_some_and(|p| is_under(&self.path, p))
    }

    /// "Main.kt", "Main.kt:12-20", "Sources/".
    pub fn label(&self) -> String {
        if self.folder {
            return format!("{}/", self.name());
        }
        match self.lines {
            None => self.name().to_string(),
            Some((a, b)) if b > a => format!("{}:{a}-{b}", self.name()),
            Some((a, _)) => format!("{}:{a}", self.name()),
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ComparisonEnd {
    pub target: String,
    pub title: String,
    pub hash: String,
}

/// One side of a comparison as the Log lists it (#37): the commits on `include` that `exclude` does not have.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct LogRange {
    /// Full ref names, hashes or "HEAD".
    pub include: String,
    pub exclude: String,
    /// "feature/login", "main".
    pub include_title: String,
    pub exclude_title: String,
    /// Which side of the comparison this is: its newer side (HEAD, or the later commit) or the side compared with.
    pub newer_side: bool,
    /// Said over the list in place of "Commits only on …": what a push sends (#96).
    pub heading: Option<String>,
    /// The push those commits belong to, when it is not the plain one (#143): the local branch and where it goes. The
    /// heading has a button for it.
    pub push: Option<(String, crate::core::remote::RemoteBranch)>,
}

impl LogRange {
    pub fn revisions(&self) -> Vec<String> {
        vec![self.include.clone(), format!("^{}", self.exclude)]
    }
}

/// How many commits only each side of a comparison has (#37).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct CompareCounts {
    /// On HEAD (or the later commit) and not on what it is compared with: what HEAD is ahead by.
    pub newer: usize,
    /// On what HEAD is compared with and not on HEAD: what HEAD is behind by.
    pub older: usize,
}

/// The Changes tab comparing the working tree with another commit or branch instead of HEAD: everything that changed
/// since then, committed or not, as when reviewing what an agent did. Or two commits, or two branches, compared with
/// each other.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Comparison {
    /// What was picked: a full ref name or a commit hash. Resolved again on each refresh, since a branch moves.
    pub target: String,
    /// "main", "a1b2c3d".
    pub title: String,
    /// Compare with where HEAD (or `other`) and `target` forked, so commits made on `target` since then do not show,
    /// reversed.
    pub fork_point: bool,
    /// The commit compared with.
    pub base: String,
    /// The newer end, when two commits are compared, or the branch on the right; None for the working tree.
    pub other: Option<ComparisonEnd>,
    /// The stash shown, when the list holds what a stash put aside (against the commit it was made on).
    pub stash: Option<StashEntry>,
}

impl Comparison {
    /// The commit on the right, or None for the working tree.
    pub fn head(&self) -> Option<&str> {
        self.other.as_ref().map(|o| o.hash.as_str())
    }

    /// Two branches or tags compared with each other. They move with what is committed and fetched; two commits stay
    /// as they are.
    pub fn between_refs(&self) -> bool {
        self.other.as_ref().is_some_and(|o| self.target.starts_with("refs/") && o.target.starts_with("refs/"))
    }

    /// The same two the other way round; None with the working tree, which is always on the right, and for a stash.
    pub fn swapped(&self) -> Option<Comparison> {
        let other = self.other.as_ref().filter(|_| self.stash.is_none())?;
        // Where a branch is goes by its name until it is looked up again.
        let hash = if self.fork_point { self.target.clone() } else { self.base.clone() };
        Some(Comparison {
            target: other.target.clone(),
            title: other.title.clone(),
            fork_point: self.fork_point,
            base: if self.fork_point { self.base.clone() } else { other.hash.clone() },
            other: Some(ComparisonEnd { target: self.target.clone(), title: self.title.clone(), hash }),
            stash: None,
        })
    }
}

pub enum ProjectEvent {
    /// A status refresh (or a comparison) finished.
    Refreshed,
    /// Something to run with the app (a Log page loaded, a commit's files arrived).
    Callback(AppCallback),
}

pub const LOG_PAGE_SIZE: usize = 200;

/// The most pixels a project icon is kept at: a 24-point mark at twice the scale, with room for a larger interface.
pub const ICON_PIXELS: u32 = 96;

pub struct Project {
    pub id: ProjectId,
    pub url: PathBuf,
    /// The other computer it is on (#13), out of its address.
    computer: Option<crate::core::ssh::Target>,
    /// What the project goes by wherever it shows: the name the user gave it in DiffCode (#127), else its folder's.
    /// Set with `set_display_name`.
    pub name: String,
    /// The folder's own name (the last part of its address over SSH).
    pub folder_name: String,
    /// A name of its own the user gave the project in DiffCode (#127); the folder keeps its name. None: the folder's.
    pub display_name: Option<String>,
    /// A linked work tree shown under its repository: the project of the main work tree.
    pub worktree_of: Option<ProjectId>,
    /// Listed because git has it as a work tree, not because the user added it: never saved, and gone with the work tree.
    pub is_derived: bool,
    /// Folded away in the sidebar (only a derived work tree is): no watching and no status until it is in sight.
    pub is_dormant: bool,
    /// What git kept of its work trees, as of the last look at them (None: never looked).
    pub worktrees_stamp: Option<WorktreesStamp>,
    /// The project's own icon (its app's, its site's…), shown in the list in place of the monogram, with its size.
    pub icon: Option<(crate::paint::ImageSource, crate::geom::Size)>,
    /// Pictures found for the icon, best first, still to be tried by the interface (which knows what it can draw).
    pub icon_pictures: Vec<Vec<u8>>,
    /// Whether the icon was looked for (once its row first shows, and again on Refresh).
    pub icon_looked: bool,
    /// Where an icon the user gave it in DiffCode is kept (#183), there or not, and whether `icon` is that one.
    pub own_icon_file: Option<PathBuf>,
    pub has_own_icon: bool,
    pub jobs: Jobs<Project>,
    pub events: Vec<ProjectEvent>,

    pub status: Versioned<RepoStatus>,
    /// The folder of the repository that is all that shows, and what of the status is in it (`one_folder`).
    pub(super) narrowed: Versioned<Narrowed>,
    pub has_loaded: bool,
    pub is_refreshing: bool,
    pub error_message: Option<String>,

    /// The tab of the list on top, unless that is the file tree (`shows_files`). Changed through `show_tab`.
    pub tab: ProjectTab,
    /// With the file tree as a tab of the list (#167), it is the one on top, over `tab`.
    pub shows_files: bool,

    // Local changes.
    pub selected_change_id: Option<String>,
    /// Every selected row of the Changes list, for commands that act on several files. Includes `selected_change_id`.
    pub selected_change_ids: HashSet<String>,
    pub collapsed: HashSet<String>,
    pub filter: crate::text_field::TextField,
    /// "Show Only Conflicts" was clicked (#195): `shows_only_conflicts` says whether there are any to show.
    pub only_conflicts: bool,

    // Commit.
    /// Ticks the user changed. Everything else follows the default: tracked changes ticked, unversioned files not.
    pub commit_overrides: HashMap<String, bool>,
    /// The staging-area mode (#35): the list is the index's two halves, a tick stages, and Commit takes the index.
    pub uses_staging_area: bool,
    /// Whether each refresh also finds `last_change`: only while the list is ordered by it (#142).
    pub tracks_last_change: bool,
    /// When the project last changed, in seconds since 1970: the commit checked out was made, or a file not committed yet
    /// was written, whichever is later.
    pub last_change: Option<f64>,
    /// When a commit that was checked out was made, by its hash.
    head_time: Option<(String, Option<f64>)>,
    /// Changed lines left out of the next commit, by file: the rest of a ticked file goes in.
    pub excluded_lines: HashMap<String, HashSet<ChangeLine>>,
    pub commit_message: crate::text_field::TextField,
    pub is_committing: bool,
    /// The last commit made here in this session, while it can still be undone.
    pub last_commit: Option<CommitResult>,
    /// The next commit replaces the last one (Amend), starting from its message.
    pub amend: bool,
    /// Remote branches that already have the commit Amend would replace.
    pub amend_pushed_to: Vec<String>,
    /// What was in the message box before Amend filled in the last commit's message, and that message.
    pub amend_draft: Option<(String, String)>,

    // Branches and remotes.
    /// What is running against the repository's branches or remotes, shown by the branch: "Pushing…".
    pub activity: Option<String>,
    /// A network operation, which can be stopped; a checkout runs to its end.
    pub activity_cancel: Option<git::CancelToken>,
    /// A push without its dialog is being looked into, up to `activity`: pressed again, there is nothing to do.
    pub push_begins: bool,
    /// `.git`, or a linked worktree's own directory, where git keeps the marker of a merge in progress.
    git_directory: Option<PathBuf>,
    /// What the left side shows for a file in conflict.
    pub conflict_base: ConflictBase,
    /// The merge message put in the box, so that it goes again if the merge is abandoned rather than committed.
    prefilled_message: Option<String>,

    /// A file opened by its path (from the tree or a search) rather than picked in the Changes or Log list.
    /// The viewer keeps following it: a diff while it has local changes, the plain file otherwise.
    pub browsed_path: Option<String>,
    /// A file as a commit had it, opened from the Annotate column's menu (#119). It stays on screen until something
    /// else is picked: a row of a list, a file, a tab. Picking any of them lets go of it.
    pub revision_view: Option<crate::core::diff::DiffRequest>,
    /// The file on screen was closed with the × in the viewer's header (#87), on this tab: the viewer shows nothing,
    /// rather than the list's first file, until a file is picked again (see `viewer_stays_closed`).
    pub viewer_closed: Option<ProjectTab>,
    /// The files kept open above the viewer (#120), in their order: those kept open, and at most one preview tab (not
    /// `pinned`) that each file picked in a list replaces. This project's own; not kept across launches.
    pub viewer_tabs: Vec<super::viewer_tabs::ViewerTab>,
    /// The tab on screen; None when there is none, or the one the lists pick has nothing to show.
    pub active_tab: Option<u64>,
    /// The viewer shows what the lists pick, in the preview tab, as it always did. Off while a tab chosen by itself is
    /// on screen: a file kept open, or the preview tab clicked; picking anything in a list puts it back on.
    pub follows_list: bool,

    // Files.
    pub tree_selected_id: Option<String>,
    /// Every row picked in the tree (Ctrl+click, Shift+click, Ctrl+A; #124); the list keeps it in step with the main one.
    pub tree_selected_ids: HashSet<String>,
    pub tree_expanded: Versioned<HashSet<String>>,
    pub tree_filter: crate::text_field::TextField,
    pub tree_matches: Versioned<Vec<Ranked>>,
    pub tree_version: u64,
    pub is_loading_tree: bool,
    /// Set to scroll the tree to its selection.
    pub tree_reveal: bool,
    /// The row that was just located, highlighted briefly.
    pub tree_flash: Option<(String, Instant)>,

    // Log.
    pub commits: Vec<Commit>,
    /// The commits picked in the docked graph (#179), as it lists them: the Log shows them, and need not have them.
    pub graph_picks: Vec<Commit>,
    /// Every selected commit (Ctrl+click), for comparing two. Includes `selected_commit_id`.
    pub selected_commit_ids: HashSet<String>,
    pub log_query: crate::text_field::TextField,
    pub log_all_branches: bool,
    /// The branches (or tags) whose history the Log lists instead of HEAD's, as full ref names: ticked in its branch
    /// menu (#73) or picked in the Git graph. Empty for HEAD's.
    pub log_refs: Vec<String>,
    /// The commits one side of a comparison has and the other does not (#37), listed instead of HEAD's history.
    pub log_range: Option<LogRange>,
    /// The author whose commits alone the Log lists (#58); None for everyone's.
    pub log_author: Option<git::LogAuthor>,
    /// Who wrote what the Log lists, most commits first, for the author menu, and whom commits here are made as.
    pub log_authors: Vec<git::LogAuthor>,
    pub me: Option<git::LogAuthor>,
    /// What `log_authors` was read for: the Log's scope at a HEAD.
    log_authors_key: Option<String>,
    /// The Log's commits as a graph (#94), and what they were when it was worked out.
    log_graph: Option<(u64, std::sync::Arc<Vec<history::GraphRow>>)>,
    pub has_more_commits: bool,
    pub is_loading_log: bool,
    pub selected_commit_id: Option<String>,
    pub commit_files: Versioned<Vec<FileChange>>,
    pub commit_body: String,
    /// The branches that hold the selected commit (#82), local ones first; None while they are read.
    pub commit_branches: Option<Vec<String>>,
    branches_generation: u64,
    /// The commits on no remote yet (#82), read with each reload of the Log.
    pub unpushed: HashSet<String>,
    /// A remote is on github.com, which has its authors' pictures (#82).
    pub on_github: bool,
    /// Several commits picked together (#72): for each file listed, the two commits its diff is between (after,
    /// before). None while one commit is picked.
    pub combined: Option<HashMap<String, (String, Option<String>)>>,
    /// The selected commit's message as the Log shows it, to select and copy part of (#65).
    pub commit_message_view: crate::commit_message::MessageView,
    pub selected_commit_file_id: Option<String>,
    pub commit_collapsed: HashSet<String>,
    pub log_stale: bool,
    /// Git's state may have changed since the docked graph (#165) was read.
    pub graph_stale: bool,

    // History.
    /// The Log lists this file's (or these lines') commits instead of a branch's.
    pub history: Option<HistoryFilter>,
    /// The path the history's file had in each commit listed (it may have been renamed).
    pub history_paths: HashMap<String, String>,

    // Comparison.
    /// The Changes tab lists what differs from this commit instead of the local changes.
    pub comparison: Option<Comparison>,
    pub compare_changes: Versioned<Vec<FileChange>>,
    /// What else differs, outside the folder the project is narrowed to: only counted.
    pub compare_left_out: Vec<FileChange>,
    /// The commit whose files are all listed though the project is narrowed to a folder: one from elsewhere was asked for.
    pub(super) whole_commit: Option<String>,
    /// How many files of the commit in the Log are not in `commit_files`, being outside that folder.
    pub commit_left_out: usize,
    pub compare_selected_id: Option<String>,
    pub compare_collapsed: HashSet<String>,
    pub is_loading_compare: bool,
    pub compare_error: Option<String>,
    /// Commits only on each side of the comparison (#37). None until counted, and for a stash.
    pub compare_counts: Option<CompareCounts>,

    watcher: Option<FileWatcher>,
    /// A watch is being set up in the background; the number tells a stopped one from the current one.
    is_starting_watch: bool,
    watch_generation: u64,
    /// A repository inside WSL: Windows hears of no change on a distro's share, so its status is asked for again every
    /// few seconds instead of watched (issue #7).
    polls: bool,
    /// Look again at the next tick, whatever the interval: the window came back to the front.
    poll_due: bool,
    refresh_running: bool,
    refresh_queued: bool,
    refresh_at: Option<Instant>,
    last_refresh: Option<Instant>,
    log_generation: u64,
    commit_generation: u64,
    compare_generation: u64,
    file_index: Option<std::sync::Arc<Vec<String>>>,
    file_index_stale: bool,
    file_index_running: bool,
    /// Wanted the file list while it was being read: run again once it is in.
    file_index_waiters: Vec<Box<dyn FnOnce(&mut Project, std::sync::Arc<Vec<String>>)>>,
    tree_index: Versioned<Option<FileTreeIndex>>,
    /// The tree's paths, shared with the thread that filters them.
    tree_paths: std::sync::Arc<Vec<String>>,
    tree_running: bool,
    tree_reload_queued: bool,
    tree_stamp: Option<String>,
    tree_force_reload: bool,
    tree_filter_generation: u64,
    /// Set while the window is hidden; the refresh runs when it comes back.
    pub needs_refresh_when_visible: bool,
    /// The tree lists ignored files too (Show Ignored Files).
    pub shows_ignored: bool,
    /// The tree shows each file's size, write time and last commit beside its name.
    pub shows_file_details: bool,
}

/// What `find_last_change` gives: when the commit checked out was made (by its hash), and the project's last change.
type LastChange = (Option<(String, Option<f64>)>, Option<f64>);

/// When a project last changed (#142), off the main thread. `known`: when the commit checked out before was made.
fn find_last_change(root: &Path, status: &RepoStatus, known: Option<(String, Option<f64>)>) -> LastChange {
    let head = status.head_oid.as_ref().map(|oid| match known {
        Some((hash, time)) if hash == *oid => (hash, time),
        _ => (oid.clone(), git::head_time(root)),
    });
    let paths: Vec<String> = status.changes.iter().map(|c| c.path.clone()).collect();
    let written = crate::core::host::last_modified(root, &paths);
    // A clock that is ahead, or a file dated in the future, does not keep a project first for good.
    let now = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map_or(f64::INFINITY, |d| d.as_secs_f64());
    let last = [head.as_ref().and_then(|h| h.1), written].into_iter().flatten().max_by(f64::total_cmp).map(|t| t.min(now));
    (head, last)
}

impl Project {
    pub fn new(id: ProjectId, url: PathBuf) -> Self {
        let name = url.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_else(|| url.display().to_string());
        Project {
            id,
            computer: crate::core::ssh::location(&url).map(|at| at.target),
            url,
            name: name.clone(),
            folder_name: name,
            display_name: None,
            jobs: Jobs::default(),
            events: Vec::new(),
            status: Default::default(),
            narrowed: Default::default(),
            has_loaded: false,
            is_refreshing: false,
            error_message: None,
            tab: ProjectTab::Changes,
            shows_files: false,
            selected_change_id: None,
            selected_change_ids: HashSet::new(),
            collapsed: HashSet::new(),
            filter: Default::default(),
            only_conflicts: false,
            commit_overrides: HashMap::new(),
            uses_staging_area: false,
            tracks_last_change: false,
            last_change: None,
            head_time: None,
            excluded_lines: HashMap::new(),
            commit_message: crate::text_field::TextField::multiline(),
            is_committing: false,
            last_commit: None,
            amend: false,
            amend_pushed_to: Vec::new(),
            amend_draft: None,
            activity: None,
            activity_cancel: None,
            push_begins: false,
            git_directory: None,
            worktree_of: None,
            is_derived: false,
            is_dormant: false,
            worktrees_stamp: None,
            icon: None,
            icon_pictures: Vec::new(),
            own_icon_file: None,
            has_own_icon: false,
            icon_looked: false,
            conflict_base: ConflictBase::Head,
            prefilled_message: None,
            browsed_path: None,
            revision_view: None,
            viewer_closed: None,
            viewer_tabs: Vec::new(),
            active_tab: None,
            follows_list: true,
            tree_selected_id: None,
            tree_selected_ids: HashSet::new(),
            tree_expanded: Default::default(),
            tree_filter: Default::default(),
            tree_matches: Default::default(),
            tree_version: 0,
            is_loading_tree: false,
            tree_reveal: false,
            tree_flash: None,
            commits: Vec::new(),
            graph_picks: Vec::new(),
            selected_commit_ids: HashSet::new(),
            log_query: Default::default(),
            log_all_branches: false,
            log_refs: Vec::new(),
            log_range: None,
            log_author: None,
            log_authors: Vec::new(),
            me: None,
            log_authors_key: None,
            log_graph: None,
            has_more_commits: true,
            is_loading_log: false,
            selected_commit_id: None,
            commit_files: Default::default(),
            commit_body: String::new(),
            commit_branches: None,
            branches_generation: 0,
            unpushed: HashSet::new(),
            on_github: false,
            combined: None,
            commit_message_view: Default::default(),
            selected_commit_file_id: None,
            commit_collapsed: HashSet::new(),
            log_stale: false,
            graph_stale: false,
            history: None,
            history_paths: HashMap::new(),
            comparison: None,
            compare_changes: Default::default(),
            compare_left_out: Vec::new(),
            whole_commit: None,
            commit_left_out: 0,
            compare_counts: None,
            compare_selected_id: None,
            compare_collapsed: HashSet::new(),
            is_loading_compare: false,
            compare_error: None,
            watcher: None,
            is_starting_watch: false,
            watch_generation: 0,
            polls: false,
            poll_due: false,
            refresh_running: false,
            refresh_queued: false,
            refresh_at: None,
            last_refresh: None,
            log_generation: 0,
            commit_generation: 0,
            compare_generation: 0,
            file_index: None,
            file_index_stale: true,
            file_index_running: false,
            file_index_waiters: Vec::new(),
            tree_index: Default::default(),
            tree_paths: Default::default(),
            tree_running: false,
            tree_reload_queued: false,
            tree_stamp: None,
            tree_force_reload: false,
            shows_ignored: false,
            shows_file_details: false,
            tree_filter_generation: 0,
            needs_refresh_when_visible: false,
        }
    }

    /// The Changes list: each changed file once, or in the staging-area mode what is staged, then what is not.
    pub fn changes(&self) -> &[FileChange] {
        if self.staging() {
            &self.status.split
        } else {
            &self.status.changes
        }
    }

    /// Brings a tab of the list up, over the file tree as well when that is one of them (#167).
    pub fn show_tab(&mut self, tab: ProjectTab) {
        self.tab = tab;
        self.shows_files = false;
    }

    /// Each changed file once, staged or not: for counting files and marking them, not for the list.
    pub fn changed_files(&self) -> &[FileChange] {
        &self.status.changes
    }

    /// The staging-area mode (#35) is on and the list has been read for it: ticks are git's index, and Commit takes it.
    pub fn staging(&self) -> bool {
        self.uses_staging_area && self.status.is_split
    }

    pub fn git_directory(&self) -> Option<&Path> {
        self.git_directory.as_deref()
    }

    /// Runs what finished in the background, and what is due. Returns when it next wants to run.
    pub fn tick(&mut self, visible: bool) -> Option<Instant> {
        Jobs::run(self, |p| &mut p.jobs);
        if self.refresh_at.is_some_and(|t| t <= Instant::now()) {
            self.refresh_at = None;
            if visible {
                self.refresh();
            } else {
                self.needs_refresh_when_visible = true;
            }
        }
        if self.tree_flash.as_ref().is_some_and(|(_, at)| at.elapsed() >= Duration::from_millis(900)) {
            self.tree_flash = None;
        }
        let flash = self.tree_flash.as_ref().map(|(_, at)| *at + Duration::from_millis(900));
        [self.refresh_at, flash].into_iter().flatten().min()
    }

    /// How the next look at a repository that cannot be watched is planned (`polling::plan`). None for one that is
    /// watched or folded away, and for one that is about to be read anyway.
    pub fn polled(&self, on_screen: bool) -> Option<Polled<'_>> {
        let is_idle = self.has_loaded && self.refresh_at.is_none();
        (self.polls && !self.is_dormant && (self.refresh_running || is_idle)).then(|| Polled {
            computer: self.computer.as_ref(),
            on_screen,
            is_busy: self.refresh_running,
            last: self.last_refresh.filter(|_| !self.poll_due),
        })
    }

    /// Looks at a repository that cannot be watched, now that its turn has come.
    pub fn poll(&mut self) {
        self.run_refresh(true);
    }

    /// Whether a refresh is on its way or due, so that `last_change` may be about to move.
    pub fn is_being_read(&self) -> bool {
        !self.is_dormant && (self.refresh_running || self.refresh_at.is_some() || self.needs_refresh_when_visible || (self.polls && self.poll_due))
    }

    /// The window came back to the front: a repository that is not watched is looked at straight away, for what changed
    /// while the user was elsewhere.
    pub fn poll_soon(&mut self) {
        if self.polls {
            self.poll_due = true;
        }
    }

    /// The window came back to the front with this project on screen, which is watched: read once more all the same, in
    /// case a change was not told of (#202), its branches too. Not when that was done a moment ago.
    pub fn look_again(&mut self) {
        let just_read = self.last_refresh.is_some_and(|t| t.elapsed() < Duration::from_secs(2));
        if self.polls || self.is_dormant || !self.has_loaded || just_read {
            return;
        }
        self.graph_stale = true;
        self.run_refresh(true);
    }

    /// Whether the viewer is still closed (#87): nothing has been picked since, on the tab it was closed on. Picking a
    /// file anywhere, in a list, the tree or a search, or going to the other tab, ends it.
    pub fn viewer_stays_closed(&self) -> bool {
        self.viewer_closed == Some(self.tab)
            && self.browsed_path.is_none()
            && self.revision_view.is_none()
            && match self.tab {
                ProjectTab::Changes if self.comparison.is_some() => self.compare_selected_id.is_none(),
                ProjectTab::Changes => self.selected_change_id.is_none(),
                ProjectTab::Log => self.selected_commit_file_id.is_none(),
            }
    }

    // MARK: Commit ticks

    /// Whether `change` goes into the next commit: in the staging-area mode, whether it is staged.
    pub fn is_included(&self, change: &FileChange) -> bool {
        if self.staging() {
            return change.is_staged();
        }
        self.commit_overrides.get(&change.path).copied().unwrap_or(change.kind != ChangeKind::Untracked)
    }

    /// The files that go into the next commit, without a copy of each: the commit box looks at every frame.
    /// Narrowed to a folder, only that folder's are.
    pub fn included(&self) -> impl Iterator<Item = &FileChange> {
        self.listed().iter().filter(|c| self.is_included(c))
    }

    pub fn included_changes(&self) -> Vec<FileChange> {
        self.included().cloned().collect()
    }

    /// A file's tick in the Changes list: mixed when some of its lines stay out of the commit.
    pub fn inclusion(&self, change: &FileChange) -> Inclusion {
        if !self.is_included(change) {
            return Inclusion::Off;
        }
        if !self.staging() && self.excluded_lines.get(&change.path).is_some_and(|e| !e.is_empty()) {
            Inclusion::Mixed
        } else {
            Inclusion::On
        }
    }

    /// Ticks or unticks whole files: lines picked in them before are forgotten.
    ///
    /// Returns the files whose tick is git's too, for `App::set_tracked`: ticking an unversioned file adds it to git, so
    /// it moves up among the changes; unticking a new file takes it out of git again. The tick shows at once and holds
    /// until the lists are read again; it is let go of there, once the file's state says the same.
    #[must_use = "the files to add to git, or to take out of it"]
    pub fn set_included(&mut self, included: bool, changes: &[FileChange]) -> Vec<FileChange> {
        let mut tracking = Vec::new();
        for change in changes {
            let standard = change.kind != ChangeKind::Untracked;
            if included == standard {
                self.commit_overrides.remove(&change.path);
            } else {
                self.commit_overrides.insert(change.path.clone(), included);
            }
            self.excluded_lines.remove(&change.path);
            let wanted = if included { ChangeKind::Untracked } else { ChangeKind::Added };
            if change.kind == wanted {
                tracking.push(change.clone());
            }
        }
        tracking
    }

    /// What the Log lists: a comparison's one side (#37), every branch, the branches picked (#73), or HEAD.
    pub fn log_scope(&self) -> Vec<String> {
        if let Some(range) = &self.log_range {
            return range.revisions();
        }
        if self.log_all_branches {
            return vec!["--all".to_string()];
        }
        self.log_refs.clone()
    }

    /// The two sides of a branch or commit comparison, for its commit counts (#37): the newer one (the current branch,
    /// or the later commit) and the one compared with. None for a stash or with no comparison.
    pub fn comparison_sides(&self) -> Option<(String, String)> {
        let c = self.comparison.as_ref().filter(|c| c.stash.is_none())?;
        let newer = c.other.as_ref().map(|o| o.title.clone()).or_else(|| self.status.branch.clone()).unwrap_or_else(|| "HEAD".into());
        Some((newer, c.title.clone()))
    }

    /// "main", "main, origin/feature", "main, dev +2" for the Log's branch filter.
    pub fn log_refs_label(&self) -> Option<String> {
        let names: Vec<String> = self.log_refs.iter().map(|r| short_ref_name(r)).collect();
        match names.len() {
            0 => None,
            1..=2 => Some(names.join(", ")),
            n => Some(format!("{}, {} +{}", names[0], names[1], n - 2)),
        }
    }

    /// Reads the branches for the Log's branch menu (#73), then hands them to `show`.
    pub fn with_branches(&mut self, show: impl FnOnce(&mut super::App, Vec<history::GitRef>) + 'static) {
        let url = self.url.clone();
        self.jobs.spawn(move || history::refs(&url).unwrap_or_default(), move |p: &mut Project, refs: Vec<history::GitRef>| {
            p.events.push(ProjectEvent::Callback(Box::new(move |app: &mut super::App| show(app, refs))));
        });
    }

    /// Ticks or unticks a branch in the Log's branch filter (#73).
    pub fn toggle_log_ref(&mut self, name: &str) {
        if let Some(i) = self.log_refs.iter().position(|r| r == name) {
            self.log_refs.remove(i);
        } else {
            self.log_refs.push(name.to_string());
        }
        self.log_all_branches = false;
        self.log_range = None;
        self.load_log(true, 0, None);
    }

    pub fn branch_label(&self) -> String {
        if let Some(b) = &self.status.branch {
            return b.clone();
        }
        if let Some(h) = &self.status.head_oid {
            return h.chars().take(7).collect();
        }
        if self.status.is_initial {
            l("no commits", "无提交")
        } else {
            "—".to_string()
        }
    }

    // MARK: Watching and refresh

    pub fn start_watching(&mut self) {
        if self.watcher.is_some() || self.is_starting_watch || self.polls || self.is_dormant {
            return;
        }
        // A watch on the share would start and never report anything; a folder on another computer (#13) cannot be
        // watched from here at all.
        if crate::core::wsl::location(&self.url).is_some() || crate::core::ssh::is_remote(&self.url) {
            self.polls = true;
            return;
        }
        let poster = self.jobs.poster();
        let url = self.url.clone();
        self.watch_generation += 1;
        let generation = self.watch_generation;
        self.is_starting_watch = true;
        // In the background: Linux is told of every folder below the repository one by one, seconds of work in a big
        // one, and a folder of repositories starts as many watches as it holds (#121).
        self.jobs.spawn(
            move || {
                let started = Instant::now();
                let watcher = FileWatcher::new(&url, move |changes| {
                    poster.post(move |p: &mut Project| {
                        p.file_index_stale = true;
                        if changes.git_state {
                            p.graph_stale = true;
                            p.log_stale |= !p.commits.is_empty();
                        }
                        if changes.ended && p.watch_generation == generation {
                            // The folder went away, or the system watches a part of it only: looked at every few
                            // seconds instead.
                            p.stop_watching();
                            p.polls = true;
                        }
                        p.schedule_refresh();
                    });
                });
                (watcher.ok(), started.elapsed())
            },
            move |p: &mut Project, (watcher, took): (Option<FileWatcher>, Duration)| {
                // Stopped meanwhile: this watch goes.
                if p.watch_generation != generation {
                    return;
                }
                p.is_starting_watch = false;
                // The system refused (Linux has a limit on watched folders): looked at every few seconds instead.
                p.polls = watcher.is_none();
                p.watcher = watcher;
                // What changed before the watch was in place was not reported.
                if took > Duration::from_millis(100) {
                    p.file_index_stale = true;
                    p.schedule_refresh();
                }
            },
        );
    }

    /// The system tells of what changes in the folder.
    #[cfg(test)]
    pub fn is_watched(&self) -> bool {
        self.watcher.is_some()
    }

    /// As if the last look at it was some time ago.
    #[cfg(test)]
    pub fn forget_last_look(&mut self) {
        self.last_refresh = None;
    }

    pub fn stop_watching(&mut self) {
        self.watch_generation += 1;
        self.is_starting_watch = false;
        self.watcher = None;
        self.polls = false;
    }

    /// Coalesces bursts of file events (a build can produce thousands) into at most about one refresh a second.
    pub fn schedule_refresh(&mut self) {
        if self.refresh_at.is_some() {
            return;
        }
        let since = self.last_refresh.map_or(Duration::from_secs(10), |t| t.elapsed());
        let delay = Duration::from_millis(250).max(Duration::from_secs(1).saturating_sub(since));
        self.refresh_at = Some(Instant::now() + delay);
    }

    pub fn refresh(&mut self) {
        self.run_refresh(false);
    }

    /// `quietly`: a look taken every few seconds shows no spinner, which would otherwise blink all the time.
    fn run_refresh(&mut self, quietly: bool) {
        if self.is_dormant {
            return;
        }
        if self.refresh_running {
            self.refresh_queued = true;
            return;
        }
        self.refresh_running = true;
        self.poll_due = false;
        self.is_refreshing = !quietly;
        self.needs_refresh_when_visible = false;
        let url = self.url.clone();
        let known = self.git_directory.clone();
        let staging = self.uses_staging_area;
        let (tracks, head_time) = (self.tracks_last_change, self.head_time.clone());
        self.jobs.spawn(
            move || {
                let _turn = StatusTurn::take();
                let directory = known.or_else(|| remote::git_directory(&url));
                let status = git::status_with(&url, directory.as_deref(), staging);
                let prepared = directory.as_deref().and_then(remote::prepared_message);
                let change = status.as_ref().ok().filter(|_| tracks).map(|status| find_last_change(&url, status, head_time));
                (directory, status, prepared, change)
            },
            |p: &mut Project, (directory, status, prepared, change): (Option<PathBuf>, git::Result<RepoStatus>, Option<String>, Option<LastChange>)| {
                p.git_directory = directory;
                if let Some((head_time, last_change)) = change {
                    p.head_time = head_time;
                    p.last_change = last_change;
                }
                match status {
                    Ok(fresh) => {
                        // A merge that stopped for conflicts has its commit message ready; it goes in the box, as in the IDE.
                        let merging = fresh.operation == Some(RepoOperation::Merge);
                        if merging && p.status.operation != Some(RepoOperation::Merge) && p.commit_message.text.trim().is_empty() {
                            if let Some(prepared) = prepared {
                                p.commit_message.set_text(&prepared);
                                p.prefilled_message = Some(prepared);
                            }
                        } else if !merging {
                            if let Some(prefilled) = p.prefilled_message.take() {
                                if p.commit_message.text == prefilled {
                                    p.commit_message.set_text("");
                                }
                            }
                        }
                        // Ticks of files that are no longer changed mean nothing, and must not come back if the file
                        // changes again. A tick that is what the file's state says anyway (a file just added to git)
                        // is let go of, so it does not hold the file ticked once its state changes again (an addition
                        // taken back with Ctrl+Z).
                        let paths: HashSet<&str> = fresh.changes.iter().map(|c| c.path.as_str()).collect();
                        let standard: HashMap<&str, bool> =
                            fresh.changes.iter().map(|c| (c.path.as_str(), c.kind != ChangeKind::Untracked)).collect();
                        p.commit_overrides.retain(|k, v| standard.get(k.as_str()).is_some_and(|s| s != v));
                        p.excluded_lines.retain(|k, _| paths.contains(k.as_str()));
                        // Named by the status before or after: saved again, rolled back, deleted. Asked before the two
                        // are compared, as a file saved twice can have the same status both times.
                        if p.shows_details() {
                            let head_moved = p.has_loaded && fresh.head_oid != p.status.head_oid;
                            file_details::changed(fresh.changes.iter().chain(&p.status.changes), head_moved, &p.url, p.jobs.waker());
                        }
                        if fresh != *p.status {
                            // Unwatched, a different status is the only sign that files came or went, or that a branch
                            // moved (a commit, a checkout or a push in a terminal). Watched, it is one more: what the
                            // system tells of changes is not always all of them (#202).
                            p.file_index_stale = true;
                            if fresh.moved_since(&p.status) {
                                p.graph_stale |= p.has_loaded;
                                p.log_stale |= !p.commits.is_empty();
                            }
                            p.status = fresh.into();
                            p.narrow();
                            // The next merge starts with the whole list.
                            p.only_conflicts = p.shows_only_conflicts();
                        }
                        p.error_message = None;
                    }
                    Err(error) => p.error_message = Some(error.message()),
                }
                p.has_loaded = true;
                p.is_refreshing = false;
                p.last_refresh = Some(Instant::now());
                p.refresh_running = false;
                if p.log_stale && p.tab == ProjectTab::Log {
                    p.log_stale = false;
                    p.load_log(true, 0, None);
                }
                // Files edited, or a commit made: what differs from the commit compared with changes too.
                // Two commits compared with each other stay as they are, two branches move.
                if p.comparison.as_ref().is_some_and(|c| c.other.is_none() || c.between_refs()) {
                    p.load_comparison();
                }
                p.events.push(ProjectEvent::Refreshed);
                if p.refresh_queued {
                    p.refresh_queued = false;
                    p.schedule_refresh();
                }
            },
        );
    }

    // MARK: Requests

    pub fn request_for(&self, change: &FileChange, ignore_whitespace: bool) -> DiffRequest {
        let head = if self.status.is_initial { EMPTY_TREE.to_string() } else { "HEAD".to_string() };
        let mut request = DiffRequest {
            root: self.url.clone(),
            path: change.path.clone(),
            old_path: change.old_path.clone(),
            kind: Some(change.kind),
            source: Source::Worktree { base: head.clone() },
            ignore_whitespace,
            index_version: None,
        };
        // The staging-area mode's halves (#35): HEAD against the index, and the index against the working tree.
        match change.stage {
            Some(Stage::Staged) => {
                request.source = Source::Staged { base: head };
                request.index_version = change.index_hash.clone();
            }
            Some(Stage::Unstaged) if !matches!(change.kind, ChangeKind::Conflicted | ChangeKind::Untracked) => {
                request.source = Source::Worktree { base: INDEX_REV.to_string() };
                request.old_path = None;
                request.index_version = change.index_hash.clone();
            }
            _ if change.kind == ChangeKind::Conflicted => {
                request.source = Source::Worktree { base: self.conflict_base.rev().to_string() };
            }
            _ => {}
        }
        request
    }

    pub fn request_in_commit(&self, change: &FileChange, commit: &Commit, ignore_whitespace: bool) -> DiffRequest {
        // Of several commits picked together (#72), between the two the file's changes are between.
        let (hash, parent) = match self.combined.as_ref().and_then(|sides| sides.get(&change.path)) {
            Some((after, before)) => (after.clone(), before.clone()),
            None => (commit.hash.clone(), commit.parents.first().cloned()),
        };
        DiffRequest {
            root: self.url.clone(),
            path: change.path.clone(),
            old_path: change.old_path.clone(),
            kind: Some(change.kind),
            source: Source::Commit { hash, parent },
            ignore_whitespace,
            index_version: None,
        }
    }

    pub fn request_compared(&self, change: &FileChange, comparison: &Comparison, ignore_whitespace: bool) -> DiffRequest {
        let mut source = match comparison.head() {
            Some(head) => Source::Commit { hash: head.to_string(), parent: Some(comparison.base.clone()) },
            None => Source::Worktree { base: comparison.base.clone() },
        };
        // A stash's new files are in a commit of their own.
        if change.kind == ChangeKind::Untracked {
            if let Some(untracked) = comparison.stash.as_ref().and_then(|s| s.untracked.clone()) {
                source = Source::Commit { hash: untracked, parent: Some(comparison.base.clone()) };
            }
        }
        DiffRequest {
            root: self.url.clone(),
            path: change.path.clone(),
            old_path: change.old_path.clone(),
            kind: Some(change.kind),
            source,
            ignore_whitespace,
            index_version: None,
        }
    }

    pub fn file_request(&self, path: &str) -> DiffRequest {
        DiffRequest { root: self.url.clone(), path: path.to_string(), old_path: None, kind: None, source: Source::File, ignore_whitespace: false, index_version: None }
    }

    /// Picks this commit alone, or none.
    pub fn pick_commit(&mut self, hash: Option<String>) {
        self.selected_commit_ids = hash.iter().cloned().collect();
        self.selected_commit_id = hash;
    }

    pub fn selected_commit(&self) -> Option<&Commit> {
        let id = self.selected_commit_id.as_ref()?;
        self.commits.iter().chain(&self.graph_picks).find(|c| &c.hash == id)
    }

    /// The commits picked together in the Log (#72), newest first as it lists them; empty unless there are two or more.
    pub fn picked_commits(&self) -> Vec<Commit> {
        if self.selected_commit_ids.len() < 2 {
            return Vec::new();
        }
        let picked = |list: &[Commit]| list.iter().filter(|c| self.selected_commit_ids.contains(&c.hash)).cloned().collect::<Vec<_>>();
        let (listed, in_graph) = (picked(&self.commits), picked(&self.graph_picks));
        let picked = if in_graph.len() > listed.len() { in_graph } else { listed };
        if picked.len() < 2 { Vec::new() } else { picked }
    }

    // MARK: Log

    /// Looks for the project's icon in the background, once unless `again`: the one the user gave it (#183), else the
    /// one recognised in it (`project_icon`), which a work tree of another project and one on another computer do not
    /// have. The interface then takes the first of `icon_pictures` it can draw.
    pub fn look_for_icon(&mut self, thumbnail: Option<crate::platform::Thumbnailer>, again: bool) {
        if self.icon_looked && !again {
            return;
        }
        self.icon_looked = true;
        let own = self.own_icon_file.clone();
        let root = (self.worktree_of.is_none() && !crate::core::ssh::is_remote(&self.url)).then(|| self.url.clone());
        self.jobs.spawn(
            move || match own.and_then(|file| super::project_icons::read(&file, thumbnail.as_ref())) {
                Some(picture) => (true, vec![picture]),
                None => (false, root.map(|root| crate::project_icon::picture(&root, ICON_PIXELS, thumbnail.as_ref())).unwrap_or_default()),
            },
            |p: &mut Project, (own, pictures): (bool, Vec<Vec<u8>>)| {
                p.has_own_icon = own;
                if pictures.is_empty() {
                    p.icon = None;
                }
                p.icon_pictures = pictures;
            },
        );
    }

    /// The icon to show: a work tree listed under its repository has one only if the user gave it one (#183).
    pub fn shown_icon(&self) -> Option<&(crate::paint::ImageSource, crate::geom::Size)> {
        self.icon.as_ref().filter(|_| self.worktree_of.is_none() || self.has_own_icon)
    }

    /// The icon from the first of `icon_pictures` the interface can draw.
    pub fn take_icon(&mut self, backend: &dyn crate::paint::Backend) {
        for bytes in std::mem::take(&mut self.icon_pictures) {
            let source = crate::paint::ImageSource::new(std::sync::Arc::new(bytes));
            if let Some(size) = backend.image_size(&source).filter(|s| s.w >= 1.0 && s.h >= 1.0) {
                self.icon = Some((source, size));
                return;
            }
        }
    }

    /// Reads who wrote what the Log lists, for its author menu (#58), unless that is known for this scope and HEAD.
    /// The lines between the Log's commits (#94), one row for each; None while the Log lists only what a search, an
    /// author, a file's history or a folder picks, whose commits do not join up. Worked out again only when the commits,
    /// or the labels on them, change.
    pub fn log_graph(&mut self) -> Option<std::sync::Arc<Vec<history::GraphRow>>> {
        let picks = self.history.is_some() || self.log_folder().is_some() || self.log_author.is_some();
        if picks || !self.log_query.text.trim().is_empty() || self.commits.is_empty() {
            return None;
        }
        use std::hash::{Hash, Hasher};
        let mut hasher = std::collections::hash_map::DefaultHasher::new();
        for c in &self.commits {
            c.hash.hash(&mut hasher);
            c.refs.hash(&mut hasher);
        }
        let key = hasher.finish();
        if let Some((k, rows)) = &self.log_graph {
            if *k == key {
                return Some(rows.clone());
            }
        }
        let rows = std::sync::Arc::new(history::graph_layout(self.commits.clone()));
        self.log_graph = Some((key, rows.clone()));
        Some(rows)
    }

    pub fn load_log_authors(&mut self) {
        let scope = self.log_scope();
        let key = format!("{}@{}", scope.join(" "), self.status.head_oid.as_deref().unwrap_or("-"));
        if self.log_authors_key.as_deref() == Some(key.as_str()) {
            return;
        }
        self.log_authors_key = Some(key.clone());
        let url = self.url.clone();
        self.jobs.spawn(
            move || (git::log_authors(&url, &scope), git::identity(&url)),
            move |p: &mut Project, (authors, me): (Vec<git::LogAuthor>, Option<git::LogAuthor>)| {
                if p.log_authors_key.as_deref() == Some(key.as_str()) {
                    p.log_authors = authors;
                    p.me = me;
                }
            },
        );
    }

    /// Reads which commits are on no remote yet, and whether GitHub hosts the repository (#82).
    pub fn load_unpushed(&mut self) {
        let url = self.url.clone();
        self.jobs.spawn(
            move || {
                let remotes = crate::core::ref_edits::remote_urls(&url);
                (commit_places::unpushed_commits(&url, &remotes), commit_places::is_on_github(&remotes))
            },
            move |p: &mut Project, (unpushed, github): (HashSet<String>, bool)| {
                p.unpushed = unpushed;
                p.on_github = github;
            },
        );
    }

    /// Reads the branches that hold the selected commit (#82), for the line under its message.
    fn load_commit_branches(&mut self, hash: String) {
        self.branches_generation += 1;
        let generation = self.branches_generation;
        self.commit_branches = None;
        let url = self.url.clone();
        let wanted = hash.clone();
        self.jobs.spawn(
            move || commit_places::branches_containing(&url, &wanted),
            move |p: &mut Project, branches: Vec<String>| {
                if p.branches_generation == generation && p.selected_commit_id.as_deref() == Some(hash.as_str()) {
                    p.commit_branches = Some(branches);
                }
            },
        );
    }

    /// Lists only `author`'s commits in the Log (#58), or everyone's.
    pub fn filter_log(&mut self, author: Option<git::LogAuthor>) {
        if author != self.log_author {
            self.log_author = author;
            self.load_log(true, 0, None);
        }
    }

    /// `at_least`: load this many commits in one go, so a commit picked further down (in the Git graph) is in the list.
    /// `completion` runs once the page is in place, unless a newer load replaced this one.
    pub fn load_log(&mut self, reset: bool, at_least: usize, completion: Option<AppCallback>) {
        if self.is_loading_log && !reset {
            return;
        }
        self.log_generation += 1;
        let generation = self.log_generation;
        self.is_loading_log = true;
        let skip = if reset { 0 } else { self.commits.len() };
        let query = self.log_query.text.clone();
        let log_scope = self.log_scope();
        let author = self.log_author.clone();
        let filter = self.history.clone().or_else(|| self.log_folder());
        let limit = LOG_PAGE_SIZE.max(at_least);
        let knows_paths = !self.history_paths.is_empty();
        let url = self.url.clone();
        self.jobs.spawn(
            move || {
                let mut paths = HashMap::new();
                let page = if let Some(filter) = filter {
                    if filter.folder {
                        let mut scope: Vec<String> = author.as_ref().map(git::LogAuthor::log_arguments).unwrap_or_default();
                        scope.extend(if filter.rev != "HEAD" { vec![filter.rev.clone()] } else { log_scope.clone() });
                        history::folder_history(&filter.path, &url, skip, limit, &query, &scope).unwrap_or_default()
                    } else if let Some(lines) = filter.lines {
                        // `git log -L` cannot name the file in each commit; the file's own history can.
                        if reset || !knows_paths {
                            let scope = vec![filter.rev.clone()];
                            if let Ok((_, p)) = history::file_history(&filter.path, &url, 0, 5000, "", &scope) {
                                paths = p;
                            }
                        }
                        history::line_history(&filter.path, lines, &filter.rev, &url, skip, limit, &query, author.as_ref()).unwrap_or_default()
                    } else {
                        // From the commit asked for (a file deleted since, say), otherwise from what the Log lists.
                        let mut scope: Vec<String> = author.as_ref().map(git::LogAuthor::log_arguments).unwrap_or_default();
                        scope.extend(if filter.rev != "HEAD" { vec![filter.rev.clone()] } else { log_scope.clone() });
                        match history::file_history(&filter.path, &url, skip, limit, &query, &scope) {
                            Ok((commits, p)) => {
                                paths = p;
                                commits
                            }
                            Err(_) => Vec::new(),
                        }
                    }
                } else {
                    git::log_scope(&url, skip, limit, &query, &log_scope, author.as_ref()).unwrap_or_default()
                };
                (page, paths)
            },
            move |p: &mut Project, (page, paths): (Vec<Commit>, HashMap<String, String>)| {
                if p.log_generation != generation {
                    return;
                }
                if reset {
                    p.history_paths = paths;
                    let listed = |p: &Project| p.selected_commit_id.as_ref().is_some_and(|id| p.commits.iter().any(|c| &c.hash == id));
                    let was_listed = listed(p);
                    p.commits = page.clone();
                    // Listed here until now, the commit picked is gone, also when it was picked in the graph (#179).
                    if was_listed && !listed(p) {
                        p.graph_picks.clear();
                    }
                } else {
                    for (k, v) in paths {
                        p.history_paths.entry(k).or_insert(v);
                    }
                    let known: HashSet<String> = p.commits.iter().map(|c| c.hash.clone()).collect();
                    p.commits.extend(page.iter().filter(|c| !known.contains(&c.hash)).cloned());
                }
                p.has_more_commits = page.len() >= limit;
                p.is_loading_log = false;
                if reset {
                    p.load_unpushed();
                }
                if reset && p.selected_commit().is_none() {
                    p.pick_commit(p.commits.first().map(|c| c.hash.clone()));
                    // A new commit is picked: its files come next (a completion given does that itself).
                    if completion.is_none() {
                        let id = p.id;
                        p.events.push(ProjectEvent::Callback(Box::new(move |app: &mut super::App| app.commit_selection_changed(id))));
                    }
                }
                if let Some(c) = completion {
                    p.events.push(ProjectEvent::Callback(c));
                }
            },
        );
    }

    /// Loads the file list of the selected commit. `completion` runs once the list is in place.
    pub fn load_selected_commit(&mut self, completion: AppCallback) {
        self.commit_generation += 1;
        let generation = self.commit_generation;
        if self.whole_commit != self.selected_commit_id {
            self.whole_commit = None;
        }
        let Some(commit) = self.selected_commit().cloned() else {
            self.commit_files.clear();
            self.commit_left_out = 0;
            self.commit_body.clear();
            self.combined = None;
            self.selected_commit_file_id = None;
            self.events.push(ProjectEvent::Callback(completion));
            return;
        };
        let url = self.url.clone();
        // Several commits picked (#72): what they changed together, and their subjects in place of one message.
        let picked = self.picked_commits();
        if !picked.is_empty() {
            let hashes: Vec<String> = picked.iter().map(|c| c.hash.clone()).collect();
            let message = picked.iter().map(|c| format!("{}  {}", c.short_hash(), c.subject)).collect::<Vec<_>>().join("\n");
            self.jobs.spawn(
                move || history::combined_files(&picked, &url).unwrap_or_default(),
                move |p: &mut Project, files: Vec<history::CombinedFile>| {
                    if p.commit_generation != generation || p.picked_commits().iter().map(|c| &c.hash).ne(hashes.iter()) {
                        return;
                    }
                    let files = p.listed_in_log(files, |f| &f.change);
                    p.combined = Some(files.iter().map(|f| (f.change.path.clone(), (f.after.clone(), f.before.clone()))).collect());
                    p.commit_files = files.into_iter().map(|f| f.change).collect::<Vec<_>>().into();
                    p.commit_body = message;
                    let keep =
                        p.selected_commit_file_id.clone().filter(|id| p.commit_files.iter().any(|f| ChangeRow::change_id(f) == *id));
                    p.selected_commit_file_id =
                        keep.or_else(|| change_tree::ordered_files_from(p.commit_files_from(), &p.commit_files, false, "", false).first().map(ChangeRow::change_id));
                    p.events.push(ProjectEvent::Callback(completion));
                },
            );
            return;
        }
        self.load_commit_branches(commit.hash.clone());
        self.jobs.spawn(
            {
                let commit = commit.clone();
                move || (git::commit_files(&commit, &url).unwrap_or_default(), git::commit_body(&commit.hash, &url))
            },
            move |p: &mut Project, (files, body): (Vec<FileChange>, String)| {
                if p.commit_generation != generation || p.selected_commit_id.as_deref() != Some(commit.hash.as_str()) {
                    return;
                }
                // A folder's history lists only what each commit changed in that folder.
                p.commit_files = p.listed_in_log(files, |f| f).into();
                p.commit_body = body;
                p.combined = None;
                // A file's history shows that file in each commit, under whatever name it had there.
                if let Some(filter) = p.history.as_ref().filter(|f| !f.folder) {
                    let path = p.history_paths.get(&commit.hash).cloned().unwrap_or_else(|| filter.path.clone());
                    let file = p.commit_files.iter().find(|f| f.path == path).or_else(|| {
                        p.commit_files.iter().find(|f| f.old_path.as_deref() == Some(path.as_str()) || f.path == filter.path)
                    });
                    if let Some(file) = file {
                        p.selected_commit_file_id = Some(ChangeRow::file_id(&file.path));
                        p.events.push(ProjectEvent::Callback(completion));
                        return;
                    }
                }
                let keep = p
                    .selected_commit_file_id
                    .clone()
                    .filter(|id| p.commit_files.iter().any(|f| ChangeRow::change_id(f) == *id));
                p.selected_commit_file_id = keep.or_else(|| {
                    change_tree::ordered_files_from(p.commit_files_from(), &p.commit_files, false, "", false).first().map(ChangeRow::change_id)
                });
                p.events.push(ProjectEvent::Callback(completion));
            },
        );
    }

    // MARK: Comparison

    /// Lists what differs from the commit compared with, resolving it again first: a branch may have moved, and a fork
    /// point moves with HEAD.
    pub fn load_comparison(&mut self) {
        self.compare_generation += 1;
        let generation = self.compare_generation;
        let Some(comparison) = self.comparison.clone() else {
            self.clear_compared();
            self.is_loading_compare = false;
            return;
        };
        if self.compare_changes.is_empty() && self.compare_left_out.is_empty() {
            self.is_loading_compare = true;
        }
        let url = self.url.clone();
        self.jobs.spawn(
            {
                let comparison = comparison.clone();
                move || {
                    let mut current = comparison.clone();
                    let resolved = if comparison.fork_point {
                        let newer = comparison.other.as_ref().map_or("HEAD", |o| o.target.as_str());
                        history::merge_base(newer, &comparison.target, &url)
                    } else {
                        history::resolve_commit(&comparison.target, &url)
                    };
                    // What of the two is there no more: deleted since.
                    let mut gone = resolved.is_none().then(|| comparison.title.clone());
                    if let Some(r) = resolved {
                        current.base = r;
                    }
                    if let Some(other) = current.other.as_mut() {
                        match history::resolve_commit(&other.target, &url) {
                            Some(hash) => other.hash = hash,
                            None => gone = Some(other.title.clone()),
                        }
                    }
                    let files = match &comparison.stash {
                        Some(stash) => history_edits::stash_files(stash, &url).ok(),
                        None => history::compare_files(&current.base, current.head(), &url).ok(),
                    };
                    // The commits on each side (#37): against the branch itself, not where it forked, so both
                    // directions count.
                    let counts = if comparison.stash.is_some() {
                        None
                    } else {
                        let newer = current.other.as_ref().map_or("HEAD", |o| o.hash.as_str());
                        git::left_right_counts(&comparison.target, newer, &url).map(|(older, newer)| CompareCounts { newer, older })
                    };
                    (current, gone, files, counts)
                }
            },
            move |p: &mut Project, (current, gone, files, counts): (Comparison, Option<String>, Option<Vec<FileChange>>, Option<CompareCounts>)| {
                if p.compare_generation != generation {
                    return;
                }
                let Some(active) = p.comparison.clone() else { return };
                let ends = |c: &Comparison| (c.target.clone(), c.fork_point, c.other.as_ref().map(|o| o.target.clone()));
                if ends(&active) != ends(&comparison) {
                    return;
                }
                if current != active {
                    p.comparison = Some(current);
                }
                p.compare_counts = counts;
                let title = &comparison.title;
                match files {
                    Some(files) => {
                        p.set_compared(files);
                        p.compare_error = gone.map(|title| {
                            lf!("{title} no longer exists · showing the last commit found", "{title} 已不存在 · 显示的是上次找到的提交")
                        });
                    }
                    None => p.compare_error = Some(lf!("Could not compare with {title}", "无法与 {title} 比较")),
                }
                p.is_loading_compare = false;
                p.events.push(ProjectEvent::Refreshed);
            },
        );
    }

    /// The compared file shown for `path` while comparing.
    pub fn compared_change(&self, path: &str) -> Option<&FileChange> {
        self.compare_changes.iter().chain(&self.compare_left_out).find(|c| c.path == path)
    }

    // MARK: File index (Go to File)

    /// Every file in the repository: `then` runs with the list, at once when it is fresh, otherwise once it is read.
    pub fn with_files(&mut self, then: impl FnOnce(&mut Project, std::sync::Arc<Vec<String>>) + 'static) {
        if let Some(list) = self.file_index.clone().filter(|_| !self.file_index_stale) {
            then(self, list);
            return;
        }
        self.file_index_waiters.push(Box::new(then));
        if self.file_index_running {
            return;
        }
        self.file_index_running = true;
        let url = self.url.clone();
        self.jobs.spawn(
            move || git::list_files(&url),
            |p: &mut Project, list: Vec<String>| {
                let list = std::sync::Arc::new(list);
                p.file_index = Some(list.clone());
                p.file_index_stale = false;
                p.file_index_running = false;
                for waiter in std::mem::take(&mut p.file_index_waiters) {
                    waiter(p, list.clone());
                }
            },
        );
    }

    pub fn cached_files(&self) -> Option<&[String]> {
        self.file_index.as_deref().map(|v| v.as_slice())
    }

    /// Forces the next file listing, and the tree, to list the repository again.
    pub fn invalidate_files(&mut self) {
        self.file_index_stale = true;
        self.tree_force_reload = true;
    }

    // MARK: File tree

    /// Changes whenever the set of files in the working tree may have: HEAD moved, or something was added, removed,
    /// renamed or is untracked. Edits to tracked files leave it alone, so an agent rewriting files never makes the
    /// tree list the repository again.
    fn listing_stamp(&self) -> String {
        let mut stamp = self.status.head_oid.clone().unwrap_or_else(|| "-".into());
        for change in self.changes().iter().filter(|c| c.kind != ChangeKind::Modified) {
            stamp.push_str(&format!("\n{} {}", change.kind.letter(), change.path));
        }
        stamp
    }

    /// Builds the tree from the current file listing; does nothing when the tree is already up to date. Waits for the
    /// first status, which the listing is keyed on; the refresh that delivers it calls again.
    pub fn load_tree(&mut self) {
        if !self.has_loaded {
            return;
        }
        let stamp = self.listing_stamp();
        let current = self.tree_index.is_some() && !self.tree_force_reload && Some(&stamp) == self.tree_stamp.as_ref();
        // An ignored file coming or going changes nothing git reports: while they show, they are listed again (that
        // listing stops at folders ignored as a whole, so it is cheap).
        if current && !self.shows_ignored {
            return;
        }
        if self.tree_running {
            self.tree_reload_queued = true;
            return;
        }
        if self.tree_index.is_some() && !current {
            self.file_index_stale = true;
        }
        self.tree_force_reload = false;
        self.tree_stamp = Some(stamp);
        self.is_loading_tree = self.tree_index.is_none();
        self.tree_running = true;
        let first = self.tree_index.is_none();
        if current {
            let list = std::sync::Arc::new(self.tree_index.as_ref().map(|i| i.listed_paths()).unwrap_or_default());
            self.build_tree(list, first);
        } else {
            self.with_files(move |p, list| p.build_tree(list, first));
        }
    }

    /// Lists the ignored files if they show, and builds the tree again unless it already is of these listings.
    fn build_tree(&mut self, list: std::sync::Arc<Vec<String>>, first: bool) {
        let shows_ignored = self.shows_ignored;
        let url = self.url.clone();
        self.jobs.spawn(
            move || {
                let ignored = if shows_ignored { git::list_ignored(&url) } else { Vec::new() };
                (list, ignored)
            },
            move |p: &mut Project, (list, ignored): (std::sync::Arc<Vec<String>>, Vec<String>)| {
                if p.tree_index.as_ref().is_some_and(|i| i.is_built_from(&list, &ignored) && !i.listed_folders_changed()) {
                    p.tree_loaded(first);
                    return;
                }
                // Ignored folders are read from disk when opened; on another computer (#13) they stay closed.
                let folder = (!crate::core::ssh::is_remote(&p.url)).then(|| p.url.clone());
                p.jobs.spawn(
                    move || FileTreeIndex::new((*list).clone(), ignored, folder),
                    move |p: &mut Project, index: FileTreeIndex| {
                        p.tree_paths = std::sync::Arc::new(index.all_paths());
                        p.tree_index = Some(index).into();
                        p.tree_version += 1;
                        if !p.tree_filter.text.is_empty() {
                            p.update_tree_filter();
                        }
                        p.tree_loaded(first);
                    },
                );
            },
        );
    }

    /// Makes the tree list the repository again the next time it is shown.
    pub fn invalidate_tree(&mut self) {
        self.tree_force_reload = true;
    }

    fn tree_loaded(&mut self, first: bool) {
        self.is_loading_tree = false;
        self.tree_running = false;
        // A file located before the tree existed can only be scrolled to now.
        if first && self.tree_selected_id.is_some() {
            self.tree_reveal = true;
        }
        if self.tree_reload_queued {
            self.tree_reload_queued = false;
            self.load_tree();
        }
    }

    pub fn tree_index(&self) -> Option<&FileTreeIndex> {
        self.tree_index.as_ref()
    }

    /// Whether the tree shows its details column: not for a repository on another computer, whose files cannot be read
    /// from here.
    fn shows_details(&self) -> bool {
        self.shows_file_details && !crate::core::ssh::is_remote(&self.url)
    }

    /// What `tree_rows` is made from: while none of it is written to, the rows are the same.
    pub fn tree_rows_key(&self) -> [u64; 8] {
        let filtering = !self.tree_filter.text.trim().is_empty();
        [
            self.tree_index.version(),
            self.tree_expanded.version(),
            self.tree_matches.version(),
            self.status.version(),
            self.narrowed_version(),
            filtering.into(),
            self.shows_details().into(),
            if self.shows_details() { file_details::version(&self.url) } else { 0 },
        ]
    }

    /// The rows the tree shows right now: the fuzzy matches while filtering, otherwise the open directories, from the
    /// folder the project is narrowed to if it is.
    pub fn tree_rows(&self) -> Vec<TreeRow> {
        let Some(index) = self.tree_index() else { return Vec::new() };
        let mut rows = if !self.tree_filter.text.trim().is_empty() {
            file_tree::match_rows(&self.tree_matches, self.changed_files(), |path| index.is_ignored_file(path))
        } else {
            file_tree::rows_from(self.only_folder().unwrap_or(""), index, &self.tree_expanded, self.changed_files())
        };
        if self.shows_details() {
            file_details::fill(&mut rows, &self.url, self.jobs.waker());
        }
        rows
    }

    pub fn update_tree_filter(&mut self) {
        self.tree_filter_generation += 1;
        let generation = self.tree_filter_generation;
        let query = self.tree_filter.text.trim().to_string();
        if query.is_empty() || self.tree_index.is_none() {
            self.tree_matches.clear();
            return;
        }
        // Ignored folders opened since the tree was built add files to it.
        if let Some(index) = self.tree_index.as_ref().filter(|i| i.path_count() != self.tree_paths.len()) {
            self.tree_paths = std::sync::Arc::new(index.all_paths());
        }
        let paths = self.tree_paths.clone();
        let folder = self.only_folder().map(str::to_string);
        self.jobs.spawn(
            move || match folder {
                Some(folder) => super::one_folder::rank_under(&folder, &query, &paths),
                None => fuzzy::rank(&query, &paths, 200, || false),
            },
            move |p: &mut Project, ranked: Vec<Ranked>| {
                if p.tree_filter_generation != generation {
                    return;
                }
                // Keep the selection on a visible row so Enter always opens something.
                if !ranked.iter().any(|r| Some(TreeRow::file_id(&r.path)) == p.tree_selected_id) {
                    p.tree_selected_id = ranked.first().map(|r| TreeRow::file_id(&r.path));
                }
                p.tree_matches = ranked.into();
            },
        );
    }

    /// Every row picked in the tree: the main one alone when it was moved from elsewhere since the others were picked.
    pub fn picked_in_tree(&self) -> HashSet<String> {
        match &self.tree_selected_id {
            Some(main) if !self.tree_selected_ids.contains(main) => HashSet::from([main.clone()]),
            Some(_) => self.tree_selected_ids.clone(),
            None => HashSet::new(),
        }
    }

    /// Opens the directories above `path`, selects it and scrolls it into view. Returns false when the working tree
    /// has no such file, or the tree leaves it out.
    pub fn reveal_in_tree(&mut self, path: &str, flash: bool) -> bool {
        if self.only_folder().is_some_and(|folder| !is_under(folder, path)) {
            return false;
        }
        if let Some(index) = self.tree_index() {
            if !index.contains(path) {
                return false;
            }
        }
        if !self.tree_filter.text.is_empty() {
            self.tree_filter.set_text("");
            self.tree_matches.clear();
        }
        for directory in file_tree::ancestors(path) {
            self.tree_expanded.insert(directory);
        }
        let id = TreeRow::file_id(path);
        self.tree_selected_id = Some(id.clone());
        self.tree_reveal = true;
        if flash {
            self.tree_flash = Some((id, Instant::now()));
        }
        true
    }
}

/// "main", "origin/main", "v1.0" for a full ref name.
pub fn short_ref_name(r: &str) -> String {
    for prefix in ["refs/heads/", "refs/remotes/", "refs/tags/"] {
        if let Some(rest) = r.strip_prefix(prefix) {
            return rest.to_string();
        }
    }
    r.to_string()
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Many repositories refreshed together read their status a few at a time (#113), and all of them get there.
    #[test]
    fn statuses_are_read_a_few_at_a_time() {
        use std::sync::atomic::{AtomicUsize, Ordering};
        use std::sync::Arc;
        let now = Arc::new(AtomicUsize::new(0));
        let most = Arc::new(AtomicUsize::new(0));
        let done = Arc::new(AtomicUsize::new(0));
        let threads: Vec<_> = (0..40)
            .map(|_| {
                let (now, most, done) = (now.clone(), most.clone(), done.clone());
                std::thread::spawn(move || {
                    let _turn = StatusTurn::take();
                    let running = now.fetch_add(1, Ordering::SeqCst) + 1;
                    most.fetch_max(running, Ordering::SeqCst);
                    std::thread::sleep(Duration::from_millis(5));
                    now.fetch_sub(1, Ordering::SeqCst);
                    done.fetch_add(1, Ordering::SeqCst);
                })
            })
            .collect();
        for t in threads {
            t.join().unwrap();
        }
        assert_eq!(done.load(Ordering::SeqCst), 40);
        assert!(most.load(Ordering::SeqCst) <= STATUS_AT_ONCE);
    }

    fn commit(hash: &str, parents: &[&str], refs: &[&str]) -> Commit {
        Commit {
            hash: hash.into(),
            parents: parents.iter().map(|p| p.to_string()).collect(),
            author: "Test Author".into(),
            email: "test@example.com".into(),
            date: 0,
            refs: refs.iter().map(|r| r.to_string()).collect(),
            subject: hash.into(),
            body: String::new(),
        }
    }

    /// A merge of a side branch: c merges b into a.
    fn merged() -> Vec<Commit> {
        vec![commit("c", &["a", "b"], &["HEAD -> refs/heads/main"]), commit("b", &["r"], &[]), commit("a", &["r"], &[]), commit("r", &[], &[])]
    }

    #[test]
    fn each_commit_has_its_row_in_the_log_graph() {
        let mut p = Project::new(1, PathBuf::from("/tmp/app"));
        p.commits = merged();
        let graph = p.log_graph().expect("a graph");
        assert_eq!(graph.len(), 4);
        assert_eq!(graph.iter().map(|r| r.width).max(), Some(2));
        assert_eq!(graph[1].column, 1, "the side branch in a lane of its own");
        assert_eq!(graph[2].column, 0);
    }

    #[test]
    fn only_commits_that_join_up_have_lines() {
        let mut p = Project::new(1, PathBuf::from("/tmp/app"));
        p.commits = merged();
        p.log_query.set_text("menu");
        assert!(p.log_graph().is_none(), "a search");
        p.log_query.set_text("  ");
        assert!(p.log_graph().is_some());
        p.log_author = Some(git::LogAuthor { name: "Test Author".into(), email: "test@example.com".into(), commits: 4 });
        assert!(p.log_graph().is_none(), "one author's");
        p.log_author = None;
        p.commits.clear();
        assert!(p.log_graph().is_none());
    }

    /// Worked out again when the commits change, or the labels on them.
    #[test]
    fn a_new_commit_is_drawn() {
        let mut p = Project::new(1, PathBuf::from("/tmp/app"));
        p.commits = merged();
        assert_eq!(p.log_graph().unwrap().len(), 4);
        p.commits.insert(0, commit("d", &["c"], &[]));
        assert_eq!(p.log_graph().unwrap()[0].commit.hash, "d");
        p.commits[0].refs = vec!["HEAD -> refs/heads/main".into()];
        assert_eq!(p.log_graph().unwrap()[0].commit.refs, ["HEAD -> refs/heads/main"]);
    }
    #[test]
    fn a_folder_filter_holds_what_is_under_it_and_what_moved_in_or_out() {
        let folder = HistoryFilter { path: "Sources".into(), lines: None, rev: "HEAD".into(), folder: true };
        assert_eq!(folder.label(), "Sources/");
        assert_eq!(HistoryFilter { path: "app/Sources".into(), ..folder.clone() }.label(), "Sources/");
        let change = |path: &str, old: Option<&str>| FileChange::new(path, old.map(String::from), ChangeKind::Modified);
        assert!(folder.holds(&change("Sources/Orbit.swift", None)));
        assert!(folder.holds(&change("Sources/Deep/Moon.swift", None)));
        assert!(folder.holds(&change("Tools/Orbit.swift", Some("Sources/Orbit.swift"))));
        assert!(!folder.holds(&change("Docs/Guide.md", None)));
        assert!(!folder.holds(&change("SourcesExtra/Note.md", None)));
    }

    /// From the file tree: the folder's commits, and in each only what it changed there, its first file picked.
    #[test]
    fn each_commit_in_a_folders_history_lists_only_what_changed_in_the_folder() {
        use crate::app::settings::Settings;
        use crate::app::App;
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().join("orbit");
        std::fs::create_dir_all(&root).unwrap();
        let git = |args: &[&str]| {
            assert!(std::process::Command::new("git").args(args).current_dir(&root).status().unwrap().success(), "git {args:?}");
        };
        for args in [&["init", "-q", "-b", "main"][..], &["config", "user.name", "Test Author"], &["config", "user.email", "test@example.com"],
                     &["config", "commit.gpgsign", "false"], &["config", "core.autocrlf", "false"]] {
            git(args);
        }
        let write = |path: &str, text: &str| {
            let full = root.join(path);
            std::fs::create_dir_all(full.parent().unwrap()).unwrap();
            std::fs::write(full, text).unwrap();
        };
        write("Sources/Orbit.swift", "let speed = 1\n");
        write("Docs/Guide.md", "# Guide\n");
        git(&["add", "-A"]);
        git(&["commit", "-q", "-m", "Start the orbit"]);
        write("Sources/Orbit.swift", "let speed = 2\n");
        write("Docs/Guide.md", "# Guide\n\nFaster.\n");
        git(&["commit", "-q", "-am", "Speed up the orbit"]);
        write("Docs/Guide.md", "# Guide\n\nFaster still.\n");
        git(&["commit", "-q", "-am", "Write the guide"]);

        let mut app = App::new(Settings::load(&dir.path().join("settings.ini")));
        let mut p = Project::new(1, root.clone());
        p.refresh();
        app.projects = vec![p];
        app.next_project_id = 2;
        app.selected = Some(1);
        let settle = |app: &mut App, done: &dyn Fn(&App) -> bool| {
            for _ in crate::patience() {
                app.tick();
                app.drain_events();
                if done(app) {
                    return;
                }
                std::thread::sleep(Duration::from_millis(20));
            }
            panic!("timed out");
        };
        settle(&mut app, &|app| app.projects[0].has_loaded && !app.projects[0].is_refreshing);

        app.show_folder_history("Sources", 1);
        assert_eq!(app.projects[0].tab, ProjectTab::Log);
        settle(&mut app, &|app| app.projects[0].commits.len() == 2 && !app.projects[0].commit_files.is_empty());
        let p = &app.projects[0];
        assert_eq!(p.commits.iter().map(|c| c.subject.as_str()).collect::<Vec<_>>(), ["Speed up the orbit", "Start the orbit"]);
        assert_eq!(p.commit_files.iter().map(|f| f.path.as_str()).collect::<Vec<_>>(), ["Sources/Orbit.swift"], "not the guide");
        assert_eq!(p.selected_commit_file_id.as_deref(), Some(ChangeRow::file_id("Sources/Orbit.swift").as_str()));

        // Back to the whole Log: every file of the commit again.
        app.end_history();
        settle(&mut app, &|app| app.projects[0].commits.len() == 3);
        let hash = app.projects[0].commits[1].hash.clone();
        app.projects[0].selected_commit_id = Some(hash);
        app.projects[0].load_selected_commit(Box::new(|_: &mut App| {}));
        settle(&mut app, &|app| app.projects[0].commit_files.len() == 2);
    }
}
