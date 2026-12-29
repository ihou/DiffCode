//! A group's changes on screen (#32): the changes of every repository in it in one list, each under its own header.
//! Picking a file shows it in its repository, which is the current project meanwhile (so the viewer, the file tree
//! and the terminal follow it); ticks, rollback and the commit act on each repository's own files.

use std::borrow::Cow;
use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};

use super::change_tree::{self, ChangeRow, RowKind};
use super::dialog::{DialogItem, DialogRequest, DialogStyle};
use super::edits::{can_delete, can_rollback};
use super::listing::{FilesByPlace, Listing, ListingKey, ListingPart};
use super::project::{ProjectId, ProjectTab};
use super::file_filter::FileFilter;
use super::files_apart::{FileList, FilesApart};
use super::{ids, project_tree, App, PlatformRequest};
use crate::canvas::Inclusion;
use crate::core::commit::{self, CommitResult, PartialFile};
use crate::core::git::{ChangeKind, FileChange};
use crate::core::lang::l;
use crate::core::lf;
use crate::icons::Icon;

/// A repository of the group, as its list is built from.
pub struct Member<'a> {
    pub id: ProjectId,
    pub title: String,
    pub branch: Option<String>,
    /// Those its own list shows: of the folder it is narrowed to, if it is.
    pub changes: &'a [FileChange],
    /// The folders and groups folded in the repository's own list; folded here too.
    pub collapsed: Cow<'a, HashSet<String>>,
    /// The folder its rows start at, "" for the repository's top.
    pub from: &'a str,
    /// Its tests are under a header of their own.
    pub files_apart: bool,
}

pub fn header_id(project: ProjectId) -> String {
    format!("r:{project}")
}

/// A row of a repository's own list, as the group's list knows it.
pub fn row_id(project: ProjectId, row: &str) -> String {
    format!("{project}|{row}")
}

/// The repository and the row of its own list an id of the group's list stands for; no row for its header.
pub fn split(id: &str) -> Option<(ProjectId, Option<&str>)> {
    if let Some(rest) = id.strip_prefix("r:") {
        return rest.parse().ok().map(|p| (p, None));
    }
    let (project, row) = id.split_once('|')?;
    Some((project.parse().ok()?, Some(row)))
}

/// A repository's changes a filter typed over the list keeps.
pub fn visible(member: &Member, filter: &FileFilter) -> Vec<FileChange> {
    change_tree::passing(member.changes, filter, member.from).into_iter().cloned().collect()
}

/// The repositories with changes `filter` keeps, in turn. Under each header, its changes as its own list shows them,
/// except that the tracked ones need no "Changes" header of their own: new files keep theirs.
pub fn rows(members: &[Member], flat: bool, folded: &HashSet<String>, filter: &FileFilter) -> Vec<ChangeRow> {
    let mut out = Vec::new();
    for m in members {
        // Files, not rows: a file both staged and not (#35) counts once.
        let count = visible(m, filter).iter().map(|c| c.path.as_str()).collect::<HashSet<_>>().len();
        if count == 0 {
            continue;
        }
        let header = header_id(m.id);
        let open = !folded.contains(&header);
        out.push(ChangeRow { id: header, depth: 0, kind: RowKind::Repository { title: m.title.clone(), branch: m.branch.clone(), count }, expanded: open });
        if !open {
            continue;
        }
        // In the staging-area mode (#35) Staged and Unstaged each keep their header.
        let staging = m.changes.iter().any(|c| c.stage.is_some());
        let mut collapsed = m.collapsed.clone().into_owned();
        if !staging {
            collapsed.remove("g:changes");
        }
        let mut apart = false;
        for row in change_tree::rows_from(m.from, m.changes, crate::app::change_tree::of_flat(flat), &collapsed, filter, true, m.files_apart) {
            if row.id == "g:changes" && !staging {
                continue;
            }
            // The first with a header of its own: what follows has one too, and is as deep.
            if row.id == "g:unversioned" || change_tree::header_kind(&row.id).is_some() {
                apart = true;
            }
            out.push(ChangeRow { id: row_id(m.id, &row.id), depth: row.depth + usize::from(staging || apart), ..row });
        }
    }
    out
}

/// The files `ids` stand for in each repository (a header for all of them), in the order of `members`.
pub fn files_for(ids: &HashSet<String>, members: &[Member], filter: &FileFilter) -> Vec<(ProjectId, Vec<FileChange>)> {
    let mut own: HashMap<ProjectId, HashSet<String>> = HashMap::new();
    let mut whole: HashSet<ProjectId> = HashSet::new();
    for id in ids {
        match split(id) {
            Some((project, Some(row))) => {
                own.entry(project).or_default().insert(row.to_string());
            }
            Some((project, None)) => {
                whole.insert(project);
            }
            None => {}
        }
    }
    members
        .iter()
        .filter_map(|m| {
            let shown = visible(m, filter);
            let files = if whole.contains(&m.id) { shown } else { change_tree::files_for(own.get(&m.id).unwrap_or(&HashSet::new()), &shown, m.files_apart) };
            (!files.is_empty()).then_some((m.id, files))
        })
        .collect()
}

/// Every file in list order, folded or not, but for the tests folded away: what Next and Previous File walk through.
pub fn ordered_files(members: &[Member], flat: bool, filter: &FileFilter, picked: Option<&str>) -> Vec<(ProjectId, FileChange)> {
    let picked = picked.and_then(split);
    let files = |m: &Member| {
        let files = change_tree::ordered_files_from(m.from, m.changes, flat, filter, true, m.files_apart);
        let apart = FilesApart { is_on: m.files_apart, collapsed: m.collapsed.clone().into_owned() };
        apart.reached(files, picked.filter(|(id, _)| *id == m.id).and_then(|(_, row)| row))
    };
    members.iter().flat_map(|m| files(m).into_iter().map(move |c| (m.id, c))).collect()
}

/// What one group commit did in one repository.
struct Committed {
    id: ProjectId,
    paths: HashSet<String>,
    result: crate::core::working_tree::Result<CommitResult>,
}

impl App {
    /// The group whose changes the list column shows: its repositories' changes, while one of them is the current
    /// project and shows its local changes.
    pub fn group_in_view(&self) -> Option<PathBuf> {
        let folder = self.selected_group.as_ref()?;
        if !self.group_keys().contains(&project_tree::key(folder)) {
            return None;
        }
        let p = self.current_project()?;
        if p.tab != ProjectTab::Changes || p.comparison.is_some() {
            return None;
        }
        self.group_projects(folder).contains(&p.id).then(|| folder.clone())
    }

    /// The projects of a group, top to bottom as the sidebar lists them, work trees and nested repositories included.
    pub fn group_projects(&self, folder: &Path) -> Vec<ProjectId> {
        let keys = self.project_keys();
        let parents = self.project_parents();
        let groups = self.groups();
        let target = project_tree::key(folder);
        project_tree::rows_in(&keys, &self.project_owners(), &[], self.project_reading_order().as_deref())
            .into_iter()
            .filter_map(|r| {
                let top = project_tree::ancestors(r.index, &parents).last().copied().unwrap_or(r.index);
                (groups.key_of(&keys[top])? == target).then(|| self.projects[r.index].id)
            })
            .collect()
    }

    /// What a repository goes by in its group's list: its path from the group's folder, or a work tree's name; a name
    /// given in DiffCode (#127) wins over both.
    pub fn group_title(&self, id: ProjectId, folder: &Path) -> String {
        let Some(p) = self.project(id) else { return String::new() };
        let parent = project_tree::key(folder);
        if p.display_name.is_none() && p.worktree_of.is_none() && project_tree::key(&p.url).starts_with(&(parent.clone() + "/")) {
            let full = p.url.to_string_lossy().replace('\\', "/");
            return full.trim_end_matches('/').chars().skip(parent.chars().count() + 1).collect();
        }
        p.name.clone()
    }

    /// The title over its changes there: with the folder it is narrowed to, as only what changed in that is below.
    fn group_heading(&self, id: ProjectId, folder: &Path) -> String {
        let title = self.group_title(id, folder);
        match self.project(id).map(|p| p.listed_from()).filter(|from| !from.is_empty()) {
            Some(from) => format!("{title} › {from}"),
            None => title,
        }
    }

    pub fn group_members(&self, folder: &Path) -> Vec<Member<'_>> {
        let filter = self.group_file_filter();
        self.group_projects(folder)
            .into_iter()
            .filter_map(|id| {
                let p = self.project(id)?;
                let apart = p.apart_under(FileList::Changes, &filter);
                Some(Member {
                    id,
                    title: self.group_heading(id, folder),
                    branch: p.status.branch.clone(),
                    changes: p.listed(),
                    collapsed: Cow::Owned(apart.collapsed),
                    from: p.listed_from(),
                    files_apart: apart.is_on,
                })
            })
            .collect()
    }

    /// What the group's list is made from.
    pub fn group_listing_key(&self, folder: &Path) -> ListingKey {
        let filter = self.group_file_filter();
        let part = |id: ProjectId| {
            let p = self.project(id)?;
            let apart = p.apart_under(FileList::Changes, &filter);
            Some(ListingPart {
                project: id,
                version: p.listed_version(),
                staging: p.staging(),
                title: self.group_heading(id, folder),
                collapsed: apart.collapsed,
                from: p.listed_from().to_string(),
                only_conflicts: false,
                files_apart: apart.is_on,
            })
        };
        ListingKey {
            parts: self.group_projects(folder).into_iter().filter_map(part).collect(),
            flat: self.settings.grouping.is_flat(),
            grouping: self.settings.grouping,
            filter: filter.clone(),
            folded: self.group_folded.clone(),
            chinese: crate::core::lang::is_chinese(),
        }
    }

    pub fn group_listing(&self, folder: &Path, key: &ListingKey) -> Listing {
        let members = self.group_members(folder);
        let files = members.iter().map(|m| FilesByPlace::new(m.changes, &key.filter, true, m.from, m.files_apart)).collect();
        Listing::new(rows(&members, key.flat, &key.folded, &key.filter), files)
    }

    /// A click on a group in the sidebar: the changes of all its repositories in the list column.
    pub fn select_group(&mut self, folder: PathBuf) {
        let members = self.group_projects(&folder);
        if members.is_empty() {
            return;
        }
        self.project_picks.clear();
        self.unfold_rail_for(&project_tree::key(&folder));
        if self.selected_group.as_ref().map(|g| project_tree::key(g)) != Some(project_tree::key(&folder)) {
            self.selected_group = Some(folder);
            self.group_selection = None;
            self.group_selected_ids.clear();
            self.group_filter.set_text("");
        }
        self.list_visible = true;
        let has_changes = |app: &App, id: ProjectId| app.project(id).is_some_and(|p| !p.listed().is_empty());
        let current = self.selected.filter(|s| members.contains(s));
        let active = current
            .filter(|c| has_changes(self, *c))
            .or_else(|| members.iter().copied().find(|m| has_changes(self, *m)))
            .or(current)
            .unwrap_or(members[0]);
        for m in &members {
            if let Some(p) = self.project_mut(*m) {
                p.refresh();
            }
        }
        self.check_for_codex(members.iter().copied());
        let row = self.project(active).and_then(|p| p.selected_change_id.clone().filter(|s| p.listed().iter().any(|c| ChangeRow::change_id(c) == *s)));
        self.activate(active, row);
    }

    /// Makes a repository of the group the one on screen without leaving the group, showing the row of its list given
    /// (if a file).
    pub fn activate(&mut self, id: ProjectId, row: Option<String>) {
        let Some(p) = self.project_mut(id) else { return };
        p.show_tab(ProjectTab::Changes);
        if p.comparison.is_some() {
            p.comparison = None;
            p.clear_compared();
            p.compare_selected_id = None;
            p.compare_error = None;
        }
        p.browsed_path = None;
        p.revision_view = None;
        p.follows_list = true;
        if let Some(r) = &row {
            p.selected_change_id = Some(r.clone());
            p.selected_change_ids = [r.clone()].into_iter().collect();
        }
        if self.selected != Some(id) {
            self.selected = Some(id);
            self.persist_projects();
        }
        self.update_dormancy();
        if row.as_deref().is_some_and(|r| r.starts_with("f:")) {
            self.change_selection_changed(id);
        } else {
            self.sync_viewer();
        }
        if let Some(sel) = self.project(id).and_then(|p| p.selected_change_id.clone()).filter(|s| s.starts_with("f:")) {
            let composite = row_id(id, &sel);
            self.group_selected_ids = [composite.clone()].into_iter().collect();
            self.group_selection = Some(composite);
        }
    }

    /// The group's list selected a row: a file is shown, in its repository.
    pub fn pick_in_group(&mut self, id: Option<String>) {
        self.group_selection = id.clone();
        let Some(id) = id else { return };
        let Some((project, Some(row))) = split(&id) else { return };
        if row.starts_with("f:") && self.project(project).is_some() {
            let row = row.to_string();
            self.activate(project, Some(row));
        }
    }

    /// Keeps the list's highlight on what the viewer shows when the repository on screen moved its own selection (its
    /// file was committed or rolled back, and the next one came up).
    pub fn follow_active_selection(&mut self) {
        let Some(p) = self.current_project() else { return };
        let Some(sel) = p.selected_change_id.as_ref().filter(|s| s.starts_with("f:")) else { return };
        let composite = row_id(p.id, sel);
        if self.group_selection.as_deref() == Some(composite.as_str()) {
            return;
        }
        let on_file = self.group_selection.as_deref().and_then(split).is_none_or(|(_, row)| row.is_some_and(|r| r.starts_with("f:")));
        if on_file {
            self.group_selected_ids = [composite.clone()].into_iter().collect();
            self.group_selection = Some(composite);
        }
    }

    /// The repository on screen has nothing left to show: the next one with changes takes its place.
    pub fn move_on_in_group(&mut self, id: ProjectId) {
        let Some(folder) = self.group_in_view() else { return };
        if self.selected != Some(id) || self.project(id).is_none_or(|p| !p.listed().is_empty()) {
            return;
        }
        let next = self.group_projects(&folder).into_iter().find(|m| self.project(*m).is_some_and(|p| !p.listed().is_empty()));
        if let Some(next) = next {
            self.activate(next, None);
        }
    }

    pub fn group_files_for(&self, ids: &HashSet<String>, folder: &Path) -> Vec<(ProjectId, Vec<FileChange>)> {
        files_for(ids, &self.group_members(folder), &self.group_file_filter())
    }

    /// The files the list's selection stands for, by repository.
    pub fn group_selected_files(&self) -> Vec<(ProjectId, Vec<FileChange>)> {
        let Some(folder) = self.group_in_view() else { return Vec::new() };
        let mut ids = self.group_selected_ids.clone();
        if let Some(id) = &self.group_selection {
            ids.insert(id.clone());
        }
        self.group_files_for(&ids, &folder)
    }

    /// What a row's menu acts on: the whole selection when the row is part of it, otherwise that row.
    pub fn group_edit_targets(&self, row_id: &str, folder: &Path) -> Vec<(ProjectId, Vec<FileChange>)> {
        if self.group_selected_ids.len() > 1 && self.group_selected_ids.contains(row_id) {
            return self.group_selected_files();
        }
        self.group_files_for(&HashSet::from([row_id.to_string()]), folder)
    }

    /// A row's tick: a file's own, or whether all, some or none of the files under a header or folder go in. `members`
    /// are the group's repositories, in the order of the listing's files.
    pub fn group_inclusion(&self, row: &ChangeRow, members: &[ProjectId], listing: &Listing) -> Inclusion {
        let Some((id, own)) = split(&row.id) else { return Inclusion::Off };
        let Some(p) = self.project(id) else { return Inclusion::Off };
        if let Some(file) = row.file() {
            return p.inclusion(file);
        }
        let files = members.iter().position(|m| *m == id).and_then(|i| listing.files.get(i));
        files.map_or(Inclusion::Off, |files| files.inclusion(own, p.listed(), |c| p.inclusion(c)))
    }

    pub fn toggle_group_inclusion(&mut self, parts: Vec<(ProjectId, Vec<FileChange>)>) {
        if parts.is_empty() {
            return;
        }
        // Partly ticked becomes wholly ticked, as a mixed checkbox does.
        let all_on = parts.iter().all(|(id, files)| self.project(*id).is_some_and(|p| files.iter().all(|f| p.inclusion(f) == Inclusion::On)));
        self.set_ticked(parts, !all_on);
    }

    /// Folds a repository's header, or a folder of its list.
    pub fn toggle_group_row(&mut self, row: &ChangeRow) {
        if row.file().is_some() {
            return;
        }
        match split(&row.id) {
            Some((_, None)) => {
                if !self.group_folded.remove(&row.id) {
                    self.group_folded.insert(row.id.clone());
                }
            }
            Some((project, Some(own))) => {
                let filter = self.group_file_filter();
                if let Some(p) = self.project_mut(project) {
                    p.fold_under(own, row.expanded, FileList::Changes, &filter);
                }
            }
            None => {}
        }
    }

    pub fn set_group_row(&mut self, row: &ChangeRow, expanded: bool) {
        if row.file().is_none() && row.expanded != expanded {
            self.toggle_group_row(row);
        }
    }

    pub fn expand_all_in_group(&mut self, folder: &Path) {
        self.group_folded.clear();
        for id in self.group_projects(folder) {
            if let Some(p) = self.project_mut(id) {
                p.unfold_all(FileList::Changes);
            }
        }
    }

    /// Where Next or Previous File goes through every repository's files; None at either end.
    pub fn group_step_target(&self, folder: &Path, delta: i32) -> Option<(ProjectId, FileChange)> {
        let files = ordered_files(&self.group_members(folder), self.settings.flat_list, &self.group_file_filter(), self.group_selection.as_deref());
        if files.is_empty() {
            return None;
        }
        let current = files.iter().position(|(id, c)| Some(row_id(*id, &ChangeRow::change_id(c))) == self.group_selection);
        let index = current.map_or(if delta > 0 { 0 } else { files.len() as i64 - 1 }, |c| c as i64 + delta as i64);
        if index < 0 || index >= files.len() as i64 {
            return None;
        }
        Some(files[index as usize].clone())
    }

    /// Picks `change` of the repository `id` in the group's list, unfolding what hides it.
    pub fn show_in_group(&mut self, id: ProjectId, change: &FileChange) {
        self.group_folded.remove(&header_id(id));
        if let Some(p) = self.project_mut(id) {
            // Its own list's header is not shown here, and stays as it is.
            let folded = p.collapsed.contains("g:changes");
            p.unfold(change, FileList::Changes);
            if folded {
                p.collapsed.insert("g:changes".to_string());
            }
        }
        let composite = row_id(id, &ChangeRow::change_id(change));
        self.group_selected_ids = [composite.clone()].into_iter().collect();
        self.pick_in_group(Some(composite));
    }

    /// The list's Refresh: every repository of the group reads its changes again.
    pub fn refresh_group_changes(&mut self, folder: &Path) {
        for id in self.group_projects(folder) {
            if let Some(p) = self.project_mut(id) {
                p.invalidate_files();
                p.refresh();
            }
        }
        self.viewer.reload();
    }

    /// Drags the files of rows of the group's list out of the window.
    pub fn drag_group_rows(&mut self, row_id: &str, folder: &Path) {
        let files: Vec<PathBuf> = self
            .group_edit_targets(row_id, folder)
            .into_iter()
            .filter_map(|(id, changes)| self.project(id).map(|p| (p.url.clone(), changes)))
            .flat_map(|(root, changes)| {
                changes
                    .into_iter()
                    .filter(|c| c.kind != ChangeKind::Deleted)
                    .map(move |c| c.path.split('/').fold(root.clone(), |at, part| at.join(part)))
            })
            .filter(|f| f.exists())
            .collect();
        if !files.is_empty() {
            self.requests.push(PlatformRequest::DragFiles(files));
        }
    }

    // MARK: Rollback and delete

    fn repository_items(&self, parts: &[(ProjectId, Vec<FileChange>)]) -> Vec<DialogItem> {
        let folder = self.group_in_view().unwrap_or_default();
        parts
            .iter()
            .map(|(id, files)| {
                let n = files.len();
                DialogItem {
                    title: self.group_title(*id, &folder),
                    detail: if n == 1 { files[0].path.clone() } else { lf!("{n} files", "{n} 个文件") },
                    kind: None,
                    icon: Some(Icon::Folder),
                    ..Default::default()
                }
            })
            .collect()
    }

    /// Rolls back files of several repositories, asking once.
    pub fn rollback_in_group(&mut self, parts: Vec<(ProjectId, Vec<FileChange>)>) {
        let parts: Vec<(ProjectId, Vec<FileChange>)> =
            parts.into_iter().map(|(id, files)| (id, files.into_iter().filter(can_rollback).collect::<Vec<_>>())).filter(|(_, f)| !f.is_empty()).collect();
        if parts.is_empty() {
            self.show_toast(l("Select changed files to roll back", "先选中要回滚的变更文件"));
            return;
        }
        if parts.len() == 1 {
            let (id, files) = parts.into_iter().next().expect("one");
            self.rollback(files, id, true);
            return;
        }
        self.look_into_submodules(parts, |app, parts, notes| app.ask_to_roll_back_in_group(parts, &notes));
    }

    fn ask_to_roll_back_in_group(&mut self, parts: Vec<(ProjectId, Vec<FileChange>)>, notes: &[String]) {
        let mut message = l(
            "Their local changes will be discarded. Ctrl+Z brings all of them back.",
            "这些文件的本地修改会被丢弃，可以用 Ctrl+Z 一次全部撤销。",
        );
        if parts.iter().any(|(_, files)| files.iter().any(|c| c.is_submodule && c.kind != ChangeKind::Added)) {
            message.push(' ');
            message.push_str(&l("Submodules go back to the commits recorded in their repositories.", "子模块会回到所在仓库记录的提交。"));
        }
        for note in notes {
            message.push_str("\n\n");
            message.push_str(note);
        }
        let total: usize = parts.iter().map(|(_, f)| f.len()).sum();
        let repos = parts.len();
        let mut request = DialogRequest::new(
            DialogStyle::Destructive,
            Icon::ArrowUndo,
            lf!("Roll back {total} files in {repos} repositories?", "回滚 {repos} 个仓库里的 {total} 个文件？"),
            l("Roll Back", "回滚"),
        )
        .message(message);
        request.items = self.repository_items(&parts);
        self.ask(request.confirm(move |app| app.rollback_now(parts)));
    }

    /// Moves new files of several repositories to the Recycle Bin, asking once.
    pub fn delete_in_group(&mut self, parts: Vec<(ProjectId, Vec<FileChange>)>) {
        let parts: Vec<(ProjectId, Vec<FileChange>)> =
            parts.into_iter().map(|(id, files)| (id, files.into_iter().filter(can_delete).collect::<Vec<_>>())).filter(|(_, f)| !f.is_empty()).collect();
        if parts.is_empty() {
            self.show_toast(l("Select new files to delete", "先选中要删除的新文件"));
            return;
        }
        if parts.len() == 1 {
            let (id, files) = parts.into_iter().next().expect("one");
            self.delete(files, id, true);
            return;
        }
        let total: usize = parts.iter().map(|(_, f)| f.len()).sum();
        let repos = parts.len();
        let mut request = DialogRequest::new(
            DialogStyle::Destructive,
            Icon::Delete,
            lf!("Move {total} new files in {repos} repositories to the Recycle Bin?", "把 {repos} 个仓库里的 {total} 个新文件移到回收站？"),
            l("Move to Recycle Bin", "移到回收站"),
        )
        .message(l(
            "New files only. They can be taken out of the Recycle Bin, or all brought back with Ctrl+Z.",
            "只会移动新增的文件。可以从回收站里找回，也可以用 Ctrl+Z 一次全部撤销。",
        ));
        request.items = self.repository_items(&parts);
        self.ask(request.confirm(move |app| app.delete_now(parts)));
    }

    // MARK: Commit

    /// The message box under a group's list.
    pub fn group_message(&mut self, folder: &Path) -> &mut crate::text_field::TextField {
        self.group_messages.entry(project_tree::key(folder)).or_default()
    }

    pub fn group_message_text(&self, folder: &Path) -> String {
        self.group_messages.get(&project_tree::key(folder)).map(|m| m.text.clone()).unwrap_or_default()
    }

    /// One message, a commit in each repository with ticked files, as the IDE commits several repositories at once.
    pub fn commit_group(&mut self) {
        let Some(folder) = self.group_in_view() else { return };
        if self.is_group_committing {
            return;
        }
        let message = self.group_message_text(&folder);
        if message.trim().is_empty() {
            self.show_toast(l("Write a commit message first", "先写提交说明"));
            self.focus_request = Some(ids::commit_message());
            return;
        }
        let picked: Vec<ProjectId> = self.group_projects(&folder).into_iter().filter(|id| self.project(*id).is_some_and(|p| !p.included_changes().is_empty())).collect();
        if picked.is_empty() {
            self.show_toast(super::staging_actions::nothing_to_commit_hint(self.settings.use_staging_area));
            return;
        }
        if let Some((id, operation)) = picked.iter().find_map(|id| self.project(*id).and_then(|p| p.status.operation.map(|o| (*id, o)))) {
            let name = self.group_title(id, &folder);
            let command = operation.command();
            self.show_toast(lf!(
                "A {command} is in progress in {name} · finish it in its own list first",
                "{name} 正在进行 {command} · 请先在它自己的列表里完成"
            ));
            return;
        }
        // What was just typed is part of what gets committed.
        if !self.viewer.save_edits() {
            return;
        }
        let mut work = Vec::new();
        for id in &picked {
            let Some(p) = self.project_mut(*id) else { continue };
            let targets = p.included_changes();
            // Files with lines left out go in part; the rest as they are.
            let partial: Vec<PartialFile> = targets
                .iter()
                .filter_map(|c| p.excluded_lines.get(&c.path).filter(|e| !e.is_empty()).map(|e| PartialFile { change: c.clone(), excluded: e.clone() }))
                .collect();
            let whole: Vec<FileChange> = targets.iter().filter(|c| p.excluded_lines.get(&c.path).is_none_or(|e| e.is_empty())).cloned().collect();
            p.is_committing = true;
            // In the staging-area mode (#35), what each index has: of a folder it is narrowed to, what is staged there.
            let staged = p.staging().then(|| p.staged_alone());
            work.push((*id, p.url.clone(), targets, whole, partial, staged));
        }
        self.is_group_committing = true;
        let text = message.clone();
        self.jobs.spawn(
            move || {
                let _turn = super::staging_actions::index_turn();
                work.into_iter()
                    .map(|(id, url, targets, whole, partial, staged)| {
                        let result = if let Some(only) = staged {
                            crate::core::staging::commit_index(&text, only.as_deref(), false, &url)
                        } else if partial.is_empty() {
                            commit::commit(&text, &targets, false, &url)
                        } else {
                            commit::commit_partial(&text, &whole, &partial, false, &url)
                        };
                        Committed { id, paths: targets.into_iter().map(|c| c.path).collect(), result }
                    })
                    .collect::<Vec<_>>()
            },
            move |app: &mut App, outcomes: Vec<Committed>| {
                app.is_group_committing = false;
                let mut done: Vec<(ProjectId, CommitResult)> = Vec::new();
                let mut failed: Option<(ProjectId, String)> = None;
                for c in outcomes {
                    let Some(p) = app.project_mut(c.id) else { continue };
                    p.is_committing = false;
                    match c.result {
                        Ok(result) => {
                            p.last_commit = Some(result.clone());
                            // What stays out of a file was picked against the old HEAD; what is left of it is a change
                            // like any other.
                            p.excluded_lines.retain(|path, _| !c.paths.contains(path));
                            done.push((c.id, result));
                            app.drop_staging_undo(c.id);
                            app.after_history_changed(c.id);
                        }
                        Err(e) => {
                            p.refresh();
                            if failed.is_none() {
                                failed = Some((c.id, e.to_string()));
                            }
                        }
                    }
                }
                if failed.is_none() && app.group_message_text(&folder) == message {
                    app.group_message(&folder).set_text("");
                }
                if !done.is_empty() {
                    let files: usize = done.iter().map(|(_, r)| r.file_count).sum();
                    let count = if files == 1 { l("1 file", "1 个文件") } else { lf!("{files} files", "{files} 个文件") };
                    let text = if done.len() == 1 {
                        let name = app.group_title(done[0].0, &folder);
                        let hash = done[0].1.short_hash().to_string();
                        lf!("Committed {count} to {name} · {hash}", "已提交 {count} 到 {name} · {hash}")
                    } else {
                        let n = done.len();
                        lf!("Committed {count} to {n} repositories", "已提交 {count} 到 {n} 个仓库")
                    };
                    let title = if done.len() == 1 { l("Undo Commit", "撤销提交") } else { l("Undo Commits", "撤销提交") };
                    let folder = folder.clone();
                    app.show_toast_action(text, title, move |app| app.undo_group_commits(done, folder));
                }
                if let Some((id, error)) = failed {
                    let name = app.group_title(id, &folder);
                    app.show_failure_text(lf!("Commit failed in {name}", "{name} 提交失败"), error);
                }
            },
        );
    }

    /// Takes back the commits one group commit made, where nothing was committed on top of them since.
    pub fn undo_group_commits(&mut self, commits: Vec<(ProjectId, CommitResult)>, folder: PathBuf) {
        let work: Vec<(ProjectId, PathBuf, CommitResult)> = commits
            .into_iter()
            .filter_map(|(id, result)| {
                let p = self.project(id)?;
                (p.last_commit.as_ref().map(|c| &c.hash) == Some(&result.hash)).then(|| (id, p.url.clone(), result))
            })
            .collect();
        if work.is_empty() {
            return;
        }
        let message = work[0].2.message.clone();
        self.jobs.spawn(
            move || work.into_iter().map(|(id, url, result)| (id, commit::undo_commit(&result, &url).map_err(|e| e.to_string()))).collect::<Vec<_>>(),
            move |app: &mut App, outcomes: Vec<(ProjectId, Result<(), String>)>| {
                let mut undone = 0;
                let mut failure = None;
                for (id, outcome) in outcomes {
                    if let Some(p) = app.project_mut(id) {
                        p.last_commit = None;
                    }
                    match outcome {
                        Ok(()) => undone += 1,
                        Err(e) => {
                            failure.get_or_insert(e);
                        }
                    }
                    app.after_history_changed(id);
                }
                if undone > 0 && app.group_message_text(&folder).trim().is_empty() {
                    app.group_message(&folder).set_text(&message);
                }
                if let Some(e) = failure {
                    app.show_failure_text(l("Could not undo the commit", "无法撤销提交"), e);
                } else if undone == 1 {
                    app.show_toast(l("Commit undone · the changes are back in the list", "已撤销提交 · 改动已放回列表"));
                } else if undone > 1 {
                    app.show_toast(lf!("{undone} commits undone · the changes are back in the list", "已撤销 {undone} 个提交 · 改动已放回列表"));
                }
            },
        );
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn fc(path: &str, kind: ChangeKind) -> FileChange {
        FileChange::new(path, None, kind)
    }

    fn describe(rows: &[ChangeRow]) -> Vec<String> {
        rows.iter()
            .map(|r| {
                let label = match &r.kind {
                    RowKind::Repository { title, branch, count } => format!("{title} @{} {count}", branch.as_deref().unwrap_or("-")),
                    RowKind::Group { title, count } => format!("{title} {count}"),
                    RowKind::Directory { name, count } => format!("{name}/ {count}"),
                    RowKind::File(c) => c.path.clone(),
                };
                format!("{}{label}", "  ".repeat(r.depth))
            })
            .collect()
    }

    #[test]
    fn each_repository_with_changes_has_a_header_and_its_changes_under_it() {
        let api = vec![fc("src/Server.kt", ChangeKind::Modified), fc("src/Routes.kt", ChangeKind::Modified), fc("notes.txt", ChangeKind::Untracked)];
        let web = vec![fc("app.ts", ChangeKind::Modified)];
        let none: Vec<FileChange> = Vec::new();
        let empty = HashSet::new();
        let mut folded_src = HashSet::from(["d:changes:src".to_string(), "g:changes".to_string()]);
        let members = vec![
            Member { id: 1, title: "services/api".into(), branch: Some("main".into()), changes: &api, collapsed: Cow::Borrowed(&empty), from: "", files_apart: false },
            Member { id: 2, title: "docs".into(), branch: Some("main".into()), changes: &none, collapsed: Cow::Borrowed(&empty), from: "", files_apart: false },
            Member { id: 3, title: "web".into(), branch: Some("feature/cart".into()), changes: &web, collapsed: Cow::Borrowed(&empty), from: "", files_apart: false },
        ];
        let rows = rows(&members, false, &HashSet::new(), &"".into());
        assert_eq!(
            describe(&rows),
            [
                "services/api @main 3",
                "  src/ 2",
                "    src/Routes.kt",
                "    src/Server.kt",
                "  Unversioned Files 1",
                "    notes.txt",
                "web @feature/cart 1",
                "  app.ts",
            ]
        );
        assert_eq!(rows[2].id, row_id(1, "f:src/Routes.kt"));
        assert_eq!(split(&rows[2].id), Some((1, Some("f:src/Routes.kt"))));
        assert_eq!(split(&rows[0].id), Some((1, None)));

        // A folder folded in the repository's own list is folded here too; its "Changes" header is not shown, so it
        // cannot hide anything. A folded header hides its repository's changes.
        folded_src.insert("unused".into());
        let members2 = vec![
            Member { id: 1, title: "services/api".into(), branch: Some("main".into()), changes: &api, collapsed: Cow::Borrowed(&folded_src), from: "", files_apart: false },
            Member { id: 3, title: "web".into(), branch: Some("feature/cart".into()), changes: &web, collapsed: Cow::Borrowed(&empty), from: "", files_apart: false },
        ];
        let folded = rows_with(&members2, &HashSet::from([header_id(3)]));
        assert_eq!(describe(&folded), ["services/api @main 3", "  src/ 2", "  Unversioned Files 1", "    notes.txt", "web @feature/cart 1"]);
        assert!(!folded[4].expanded);
        // A filter leaves out the repositories it keeps nothing of.
        assert_eq!(describe(&super::rows(&members, true, &HashSet::new(), &"server".into())), ["services/api @main 1", "  src/Server.kt"]);

        // Rows stand for the files of their repository.
        let parts = files_for(&HashSet::from([header_id(3), row_id(1, "d:changes:src")]), &members, &"".into());
        assert_eq!(parts.iter().map(|(id, _)| *id).collect::<Vec<_>>(), [1, 3]);
        assert_eq!(parts[0].1.iter().map(|c| c.path.as_str()).collect::<Vec<_>>(), ["src/Server.kt", "src/Routes.kt"]);
        let unversioned = files_for(&HashSet::from([row_id(1, "g:unversioned")]), &members, &"".into());
        assert_eq!(unversioned.len(), 1);
        assert_eq!(unversioned[0].1[0].path, "notes.txt");
        // Next File goes through the repositories in turn.
        let ordered: Vec<String> = ordered_files(&members, false, &"".into(), None).into_iter().map(|(id, c)| format!("{id}:{}", c.path)).collect();
        assert_eq!(ordered, ["1:src/Routes.kt", "1:src/Server.kt", "1:notes.txt", "3:app.ts"]);
    }

    /// A header of files set apart is as deep as the repository's others, whichever of them there are.
    #[test]
    fn images_alone_set_apart_are_as_deep_as_the_other_files() {
        let changes = [fc("src/Order.swift", ChangeKind::Modified), fc("icon.png", ChangeKind::Modified)];
        let member = Member { id: 1, title: "shop".into(), branch: None, changes: &changes, collapsed: Cow::Owned(HashSet::new()), from: "", files_apart: true };
        let rows = rows(&[member], true, &HashSet::new(), &"".into());
        assert_eq!(rows.iter().map(|r| r.depth).collect::<Vec<_>>(), [0, 1, 1, 2]);
        assert_eq!(rows[2].id, row_id(1, "g:images"));
    }

    fn rows_with(members: &[Member], folded: &HashSet<String>) -> Vec<ChangeRow> {
        rows(members, false, folded, &"".into())
    }
}
