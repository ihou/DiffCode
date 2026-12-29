//! The tests and the images of a list, each under a header of their own, folded: what is left is what the user reviews, and
//! they are still counted, ticked and committed. A setting, off at first, for the changes, a comparison and a commit's files.

use std::cell::Cell;
use std::collections::HashSet;

use super::change_tree::{self, ChangeRow};
use super::file_filter::FileFilter;
use super::project::{Project, ProjectTab};
use super::App;
use crate::core::apart_kind::{ApartKind, ApartMix};
use crate::core::git::FileChange;

/// How one list has the files that may be set apart.
#[derive(Clone, Debug, Default)]
pub struct FilesApart {
    /// Whether they are under headers of their own: with the setting on, in a list that has other files too.
    pub is_on: bool,
    /// The rows folded in the list, those headers among them unless they were opened.
    pub collapsed: HashSet<String>,
}

impl FilesApart {
    pub fn kind(&self, change: &FileChange) -> Option<ApartKind> {
        self.is_on.then(|| ApartKind::of(change)).flatten()
    }

    /// Whether a file is set apart and folded away: Next File and a list's first pick pass it by.
    pub fn hides(&self, change: &FileChange) -> bool {
        self.kind(change).is_some() && self.collapsed.contains(&format!("g:{}", change_tree::group_in(change, true)))
    }

    /// The files to go through, of all those in a list: without the ones folded away, but for the one picked.
    pub fn reached(&self, files: Vec<FileChange>, picked: Option<&str>) -> Vec<FileChange> {
        let is_reached = |c: &FileChange| !self.hides(c) || picked.is_some_and(|id| ChangeRow::is_for(id, c));
        if !self.is_on || !files.iter().any(is_reached) {
            return files;
        }
        files.into_iter().filter(is_reached).collect()
    }
}

/// What each of a project's lists has to set apart among other files, worked out once for as long as the list is the same.
#[derive(Default)]
pub struct ApartMixes {
    changes: Cell<(u64, ApartMix)>,
    compared: Cell<(u64, ApartMix)>,
    commit: Cell<(u64, ApartMix)>,
}

fn mix(kept: &Cell<(u64, ApartMix)>, version: u64, files: &[FileChange]) -> ApartMix {
    let (of, mix) = kept.get();
    if of == version {
        return mix;
    }
    let mix = ApartMix::of(files);
    kept.set((version, mix));
    mix
}

/// One of a project's lists, for what is folded in it.
#[derive(Clone, Copy, Debug, PartialEq)]
pub enum FileList {
    Changes,
    Compared,
    Commit,
}

impl Project {
    pub fn changes_mix(&self) -> ApartMix {
        mix(&self.apart_mixes.changes, self.listed_version(), self.listed())
    }

    fn compared_mix(&self) -> ApartMix {
        mix(&self.apart_mixes.compared, self.compared_shown().version(), self.compared_shown())
    }

    fn commit_mix(&self) -> ApartMix {
        mix(&self.apart_mixes.commit, self.commit_files.version(), &self.commit_files)
    }

    pub fn apart_in(&self, list: FileList) -> FilesApart {
        self.apart_under(list, &self.filter_over(list))
    }

    /// What is typed over the list: nothing over a commit's files.
    fn filter_over(&self, list: FileList) -> FileFilter {
        if list == FileList::Commit {
            FileFilter::default()
        } else {
            self.file_filter()
        }
    }

    /// `filter`: what is typed over the list they are in, which may be a group's. It is looked for in what is set apart
    /// too: it is open then, whatever it is without it.
    pub fn apart_under(&self, list: FileList, filter: &FileFilter) -> FilesApart {
        let (collapsed, mix) = match list {
            FileList::Changes => (&self.collapsed, self.changes_mix()),
            FileList::Compared => (&self.compare_collapsed, self.compared_mix()),
            FileList::Commit => (&self.commit_collapsed, self.commit_mix()),
        };
        let mut apart = FilesApart { is_on: self.sets_files_apart && mix.is_mixed(), collapsed: collapsed.clone() };
        if apart.is_on && !filter.is_empty() {
            apart.collapsed.retain(|row| change_tree::header_kind(row).is_none());
            apart.collapsed.extend(self.apart_folded_in_search.iter().cloned());
        }
        apart
    }

    /// Whether the list on screen has files to set apart, and so the button for it.
    pub fn shows_mixed_files(&self) -> bool {
        self.mix_on_screen().is_mixed() && (self.tab == ProjectTab::Log || self.comparison.is_some() || !self.shows_only_conflicts())
    }

    /// What the list on screen has.
    pub fn mix_on_screen(&self) -> ApartMix {
        match self.tab {
            ProjectTab::Changes if self.comparison.is_some() => self.compared_mix(),
            ProjectTab::Changes => self.changes_mix(),
            ProjectTab::Log => self.commit_mix(),
        }
    }

    /// The files of a list, top to bottom, those in folded folders too, but not those set apart while they are folded away.
    pub fn in_order(&self, list: FileList, flat: bool) -> Vec<FileChange> {
        let apart = self.apart_in(list);
        let filter = &self.filter_over(list);
        let (files, picked) = match list {
            FileList::Changes => {
                (change_tree::ordered_files_from(self.listed_from(), &self.shown(), flat, filter, true, apart.is_on), &self.selected_change_id)
            }
            FileList::Compared => (
                change_tree::ordered_files_from(self.compared_from(), self.compared_shown(), flat, filter, true, apart.is_on),
                &self.compare_selected_id,
            ),
            FileList::Commit => (
                change_tree::ordered_files_from(self.commit_files_from(), &self.commit_files, flat, filter, false, apart.is_on),
                &self.selected_commit_file_id,
            ),
        };
        apart.reached(files, picked.as_deref())
    }

    // MARK: Folding

    fn folded_in(&mut self, list: FileList) -> &mut HashSet<String> {
        match list {
            FileList::Changes => &mut self.collapsed,
            FileList::Compared => &mut self.compare_collapsed,
            FileList::Commit => &mut self.commit_collapsed,
        }
    }

    /// Folds a row of a list, or opens it.
    pub fn fold(&mut self, row: &str, folded: bool, list: FileList) {
        self.fold_under(row, folded, list, &self.filter_over(list));
    }

    /// A header of files set apart, folded while something is typed over the list, is open again the next time.
    pub fn fold_under(&mut self, row: &str, folded: bool, list: FileList, filter: &FileFilter) {
        let searching = change_tree::header_kind(row).is_some() && !filter.is_empty();
        let rows = if searching { &mut self.apart_folded_in_search } else { self.folded_in(list) };
        if folded {
            rows.insert(row.to_string());
        } else {
            rows.remove(row);
        }
    }

    /// Folds an open row of a folder or a group, or opens a folded one.
    pub fn toggle_fold(&mut self, row: &ChangeRow, list: FileList) {
        if row.file().is_none() {
            self.fold(&row.id, row.expanded, list);
        }
    }

    pub fn unfold_all(&mut self, list: FileList) {
        self.folded_in(list).clear();
        self.apart_folded_in_search.clear();
    }

    /// Opens what hides a file in one of the lists: its folders, and the header it is set apart under.
    pub fn unfold(&mut self, change: &FileChange, list: FileList) {
        let kind = self.apart_under(list, &FileFilter::default()).kind(change);
        let rows = self.folded_in(list);
        for row in change_tree::ancestors(&change.path, rows, kind) {
            rows.remove(&row);
        }
        if kind.is_some() {
            self.apart_folded_in_search.clear();
        }
    }

    fn fold_apart(&mut self) {
        for list in [FileList::Changes, FileList::Compared, FileList::Commit] {
            self.folded_in(list).extend(change_tree::apart_headers());
        }
    }
}

impl App {
    /// The tests and the images under headers of their own, folded in every list, or among the other files again.
    pub fn toggle_files_apart(&mut self) {
        let on = !self.settings.files_apart;
        self.settings.files_apart = on;
        self.settings.save();
        for p in &mut self.projects {
            p.sets_files_apart = on;
            if on {
                p.fold_apart();
            }
        }
        self.git_graph.folded = change_tree::apart_headers();
    }
}

/// The same cases as in `FilesApartTests.swift`.
#[cfg(test)]
mod tests {
    use std::borrow::Cow;
    use std::path::{Path, PathBuf};

    use super::*;
    use crate::app::change_tree::RowKind;
    use crate::app::group_changes::{self, Member};
    use crate::app::listing::FilesByPlace;
    use crate::app::project::{Comparison, ProjectId};
    use crate::app::settings::Settings;
    use crate::core::git::{ChangeKind, RepoStatus, Stage};

    fn fc(path: &str, kind: ChangeKind) -> FileChange {
        FileChange::new(path, None, kind)
    }

    fn changes() -> Vec<FileChange> {
        use ChangeKind::{Modified, Untracked};
        vec![
            fc("src/Order.swift", Modified),
            fc("Tests/OrderTests.swift", Modified),
            fc("Tests/Helpers/Shop.swift", Untracked),
            fc("src/Cart.swift", Modified),
            fc("notes.txt", Untracked),
        ]
    }

    /// The rows without their words, which are in the language of the run: "v changes 2", "  src/ 2".
    fn describe(rows: &[ChangeRow]) -> Vec<String> {
        let text = |row: &ChangeRow| match &row.kind {
            RowKind::Repository { title, count, .. } => format!("@ {title} {count}"),
            RowKind::Group { count, .. } => {
                let id = row.id.rsplit("g:").next().unwrap();
                format!("{} {id} {count}", if row.expanded { "v" } else { ">" })
            }
            RowKind::Directory { name, count } => format!("{name}/ {count}"),
            RowKind::File(c) => format!("{}{}", c.path, if c.is_staged() { " (staged)" } else { "" }),
        };
        rows.iter().map(|row| "  ".repeat(row.depth) + &text(row)).collect()
    }

    fn project_with(changes: Vec<FileChange>, on: bool) -> Project {
        let mut p = Project::new(1, PathBuf::from("/nonexistent-dif/shop"));
        p.status = RepoStatus { changes, ..Default::default() }.into();
        p.sets_files_apart = on;
        p
    }

    fn app_with(dir: &Path, project: Project) -> (App, ProjectId) {
        let mut app = App::new(Settings::load(&dir.join("settings.ini")));
        let id = project.id;
        app.projects.push(project);
        app.selected = Some(id);
        (app, id)
    }

    fn rows(p: &Project) -> Vec<String> {
        let apart = p.apart_in(FileList::Changes);
        describe(&change_tree::rows_from("", &p.shown(), change_tree::of_flat(false), &apart.collapsed, &p.file_filter(), true, apart.is_on))
    }

    fn paths(files: &[FileChange]) -> Vec<&str> {
        files.iter().map(|c| c.path.as_str()).collect()
    }

    fn picked(app: &App) -> Option<String> {
        app.projects[0].selected_change_id.as_deref().map(|id| ChangeRow::path_of(id).to_string())
    }

    #[test]
    fn the_tests_come_last_and_folded() {
        let mut p = project_with(changes(), true);
        let wanted = ["v changes 2", "  src/ 2", "    src/Cart.swift", "    src/Order.swift", "v unversioned 1", "  notes.txt", "> tests 2"];
        assert_eq!(rows(&p), wanted);
        p.fold("g:tests", false, FileList::Changes);
        let open = ["v tests 2", "  Tests/ 2", "    Helpers/ 1", "      Tests/Helpers/Shop.swift", "    Tests/OrderTests.swift"];
        assert_eq!(rows(&p)[6..], open);
    }

    #[test]
    fn the_images_come_after_the_tests() {
        let (logo, shot) = (fc("docs/logo.png", ChangeKind::Untracked), fc("Tests/shot.png", ChangeKind::Modified));
        let mut p = project_with([changes(), vec![logo.clone(), shot.clone()]].concat(), true);
        let wanted = ["v changes 2", "  src/ 2", "    src/Cart.swift", "    src/Order.swift", "v unversioned 1", "  notes.txt", "> tests 3", "> images 1"];
        assert_eq!(rows(&p), wanted);
        // Going to one opens the header it is under, and not the other.
        p.unfold(&logo, FileList::Changes);
        assert_eq!(rows(&p)[6..], ["> tests 3", "v images 1", "  docs/ 1", "    docs/logo.png"]);
        p.unfold(&shot, FileList::Changes);
        assert!(!p.collapsed.contains("g:tests"));

        let images = project_with(vec![changes()[0].clone(), logo.clone()], true);
        assert!(images.shows_mixed_files(), "without a test");
        assert_eq!(rows(&images).last().unwrap(), "> images 1");
        assert!(!project_with(vec![changes()[1].clone(), logo], true).shows_mixed_files(), "nothing would be left to look at");
    }

    #[test]
    fn a_list_of_one_kind_is_left_as_it_is() {
        let all = changes();
        assert_eq!(rows(&project_with(vec![all[0].clone(), all[3].clone()], true))[0], "v changes 2");
        let tests = project_with(vec![all[1].clone(), all[2].clone()], true);
        assert_eq!(rows(&tests)[0], "v changes 1");
        assert!(!tests.shows_mixed_files(), "no button either");
        assert!(project_with(changes(), true).shows_mixed_files());
        let off = project_with(changes(), false);
        assert_eq!(rows(&off)[0], "v changes 3");
        assert!(off.shows_mixed_files(), "the button is what turns it on");
        assert_eq!(off.in_order(FileList::Changes, true).len(), 5, "none is hidden, and Next File goes to each");
    }

    #[test]
    fn a_test_in_conflict_stays_among_the_changes() {
        let mut list = changes();
        list.push(fc("Tests/CartTests.swift", ChangeKind::Conflicted));
        let mut p = project_with(list, true);
        assert_eq!(rows(&p)[0], "v changes 3");
        p.only_conflicts = true;
        assert!(!p.shows_mixed_files(), "nothing to set apart among conflicts");
    }

    /// In the staging-area mode a commit takes what is under Staged, so each half keeps its own tests.
    #[test]
    fn each_list_of_the_staging_area_has_its_tests_at_its_end() {
        let staged = |path: &str, stage: Stage, kind: ChangeKind| FileChange { stage: Some(stage), ..fc(path, kind) };
        let list = [
            staged("a.swift", Stage::Staged, ChangeKind::Modified),
            staged("aTests.swift", Stage::Staged, ChangeKind::Modified),
            staged("bTests.swift", Stage::Staged, ChangeKind::Modified),
            staged("b.swift", Stage::Unstaged, ChangeKind::Modified),
            staged("bTests.swift", Stage::Unstaged, ChangeKind::Modified),
            staged("cTests.swift", Stage::Unstaged, ChangeKind::Untracked),
        ];
        let shown = |folded: &HashSet<String>| describe(&change_tree::rows_from("", &list, change_tree::of_flat(true), folded, &"".into(), true, true));
        let folded = [
            "v staged 3",
            "  a.swift (staged)",
            "  > staged.tests 2",
            "v changes 2",
            "  b.swift",
            "  > changes.tests 1",
            "v unversioned 1",
            "  > unversioned.tests 1",
        ];
        assert_eq!(shown(&change_tree::apart_headers()), folded);
        let open = ["v staged 3", "  a.swift (staged)", "  v staged.tests 2", "    aTests.swift (staged)", "    bTests.swift (staged)"];
        assert_eq!(shown(&HashSet::new())[..5], open);
        let files = |row: &str| -> Vec<String> {
            let found = change_tree::files_for(&HashSet::from([row.to_string()]), &list, true);
            found.iter().map(|c| format!("{}{}", if c.is_staged() { "+" } else { "" }, c.path)).collect()
        };
        assert_eq!(files("g:staged"), ["+a.swift", "+aTests.swift", "+bTests.swift"], "with its tests: they are staged too");
        assert_eq!(files("g:staged.tests"), ["+aTests.swift", "+bTests.swift"]);
        assert_eq!(files("g:changes"), ["b.swift", "bTests.swift"]);
        assert_eq!(files("g:unversioned.tests"), ["cTests.swift"]);

        let images = [("a.swift", Stage::Staged), ("a.png", Stage::Staged), ("aTests.swift", Stage::Staged), ("a.png", Stage::Unstaged)];
        let images = images.map(|(path, stage)| staged(path, stage, ChangeKind::Modified));
        let wanted = [
            "v staged 3",
            "  a.swift (staged)",
            "  v staged.tests 1",
            "    aTests.swift (staged)",
            "  v staged.images 1",
            "    a.png (staged)",
            "v changes 1",
            "  v changes.images 1",
            "    a.png",
        ];
        assert_eq!(describe(&change_tree::rows_from("", &images, change_tree::of_flat(true), &HashSet::new(), &"".into(), true, true)), wanted);
        let under = |row: &str| change_tree::files_for(&HashSet::from([row.to_string()]), &images, true).len();
        assert_eq!((under("g:staged"), under("g:staged.images")), (3, 1));
    }

    /// What is under each header and folder is found the same way for its tick as for the commands.
    #[test]
    fn the_tick_of_every_row_is_of_the_files_the_commands_take() {
        use crate::canvas::Inclusion;
        let check = |list: &[FileChange], splits: &[bool]| {
            for filter in ["", "order"] {
                for &split in splits {
                    let rows = change_tree::rows_from("", list, change_tree::of_flat(false), &HashSet::new(), &filter.into(), split, true);
                    let places = FilesByPlace::new(list, &filter.into(), split, "", true);
                    let shown: Vec<FileChange> = change_tree::passing(list, &filter.into(), "").into_iter().cloned().collect();
                    assert_eq!(rows.iter().filter(|r| r.file().is_some()).count(), shown.len());
                    for row in rows.iter().filter(|r| r.file().is_none()) {
                        let wanted = change_tree::files_for(&HashSet::from([row.id.clone()]), &shown, true);
                        assert!(!wanted.is_empty());
                        let taken = |c: &FileChange| wanted.contains(c);
                        let inside = places.inclusion(Some(&row.id), list, |c| if taken(c) { Inclusion::On } else { Inclusion::Off });
                        assert_eq!(inside, Inclusion::On, "nothing else is under {} with {filter:?}", row.id);
                        for one in &wanted {
                            let but_one = places.inclusion(Some(&row.id), list, |c| if c == one { Inclusion::Off } else { Inclusion::On });
                            assert_ne!(but_one, Inclusion::On, "{} is under {} with {filter:?}", one.path, row.id);
                        }
                        if let RowKind::Group { count, .. } = row.kind {
                            assert_eq!(count, wanted.len(), "{} with {filter:?}", row.id);
                        }
                    }
                }
            }
        };
        let mut list = [changes(), vec![fc("docs/order.png", ChangeKind::Modified), fc("docs/new/cart.png", ChangeKind::Untracked)]].concat();
        check(&list, &[true, false]);
        for (i, change) in list.iter_mut().enumerate() {
            change.stage = Some(if matches!(i, 0 | 1 | 5) { Stage::Staged } else { Stage::Unstaged });
        }
        list.push(FileChange { stage: Some(Stage::Unstaged), ..changes()[1].clone() });
        // Only the list of changes has halves, and it is split.
        check(&list, &[true]);
    }

    #[test]
    fn a_commits_files_have_them_too() {
        let all = changes();
        let mut p = project_with(all.clone(), true);
        p.tab = ProjectTab::Log;
        p.commit_files = all[..2].to_vec().into();
        let apart = p.apart_in(FileList::Commit);
        assert!(apart.is_on);
        assert_eq!(describe(&change_tree::rows_from("", &p.commit_files, change_tree::of_flat(true), &apart.collapsed, &"".into(), false, true)), ["src/Order.swift", "> tests 1"]);
        assert!(p.shows_mixed_files());
        assert_eq!(paths(&p.in_order(FileList::Commit, true)), ["src/Order.swift"]);
        // A folder of the program's files has none of the tests, though a test is in a folder of the same name.
        let under = |row: &str| change_tree::files_for(&HashSet::from([row.to_string()]), &all, true).len();
        assert_eq!((under("d:c:Tests"), under("d:tests:Tests")), (0, 2));
    }

    #[test]
    fn next_file_passes_the_folded_tests_by() {
        let dir = tempfile::tempdir().unwrap();
        let (mut app, _) = app_with(dir.path(), project_with(changes(), true));
        let mut visited = Vec::new();
        while visited.len() < 10 && app.step_file(1) {
            visited.push(picked(&app).unwrap());
        }
        assert_eq!(visited, ["src/Cart.swift", "src/Order.swift", "notes.txt"]);
        assert!(app.projects[0].collapsed.contains("g:tests"), "still folded");
        app.projects[0].fold("g:tests", false, FileList::Changes);
        assert_eq!(app.peek_file(1).as_deref(), Some("Tests/Helpers/Shop.swift"));
        // Folded away with one of them on screen: from there the files before it are a step back.
        app.projects[0].fold("g:tests", true, FileList::Changes);
        app.projects[0].selected_change_id = Some("f:Tests/OrderTests.swift".into());
        assert_eq!((app.peek_file(1), app.peek_file(-1).as_deref()), (None, Some("notes.txt")));
    }

    #[test]
    fn a_comparison_goes_through_its_files_the_same_way() {
        let dir = tempfile::tempdir().unwrap();
        let mut p = project_with(changes(), true);
        p.comparison = Some(Comparison {
            target: "main".into(),
            title: "main".into(),
            fork_point: false,
            base: "0000000".into(),
            other: None,
            stash: None,
        });
        p.compare_changes = vec![changes()[1].clone(), changes()[0].clone()].into();
        assert!(p.shows_mixed_files());
        let (mut app, _) = app_with(dir.path(), p);
        assert_eq!(app.peek_file(1).as_deref(), Some("src/Order.swift"));
        assert!(app.step_file(1));
        assert_eq!(app.peek_file(1), None);
    }

    #[test]
    fn a_test_gone_to_opens_their_header_and_no_other_file_does() {
        let mut p = project_with(changes(), true);
        p.collapsed.insert("d:changes:src".into());
        p.unfold(&changes()[0], FileList::Changes);
        assert_eq!(p.collapsed, change_tree::apart_headers());
        p.unfold(&changes()[1], FileList::Changes);
        assert!(!p.collapsed.contains("g:tests"));
    }

    #[test]
    fn what_is_typed_is_looked_for_in_the_tests_too() {
        let mut p = project_with(changes(), true);
        p.filter.set_text("order");
        let found = ["v changes 1", "  src/ 1", "    src/Order.swift", "v tests 1", "  Tests/ 1", "    Tests/OrderTests.swift"];
        assert_eq!(rows(&p), found);
        assert_eq!(p.in_order(FileList::Changes, false).len(), 2);
        // Folded meanwhile, they stay so while it is typed, and are as they were before afterwards.
        p.fold("g:tests", true, FileList::Changes);
        p.filter.set_text("orde");
        assert_eq!(rows(&p).last().unwrap(), "> tests 1");
        p.collapsed.remove("g:tests");
        p.filter.set_text("  ");
        assert_eq!(rows(&p).last().unwrap(), "    Tests/OrderTests.swift", "nothing is typed");
    }

    #[test]
    fn turned_on_they_are_folded_in_every_list() {
        let dir = tempfile::tempdir().unwrap();
        let (mut app, _) = app_with(dir.path(), project_with(changes(), false));
        app.projects[0].unfold_all(FileList::Changes);
        assert_eq!(rows(&app.projects[0])[0], "v changes 3");
        app.toggle_files_apart();
        assert_eq!(rows(&app.projects[0]).last().unwrap(), "> tests 2");
        assert!(Settings::load(&dir.path().join("settings.ini")).files_apart, "and it is remembered");
        app.toggle_files_apart();
        assert_eq!(rows(&app.projects[0])[0], "v changes 3");
    }

    #[test]
    fn a_groups_list_has_them_under_each_repository() {
        let (all, folded) = (changes(), change_tree::apart_headers());
        let docs = [all[1].clone()];
        let site = [all[0].clone(), all[1].clone()];
        let member = |id: ProjectId, title: &str, changes, files_apart| Member {
            id,
            title: title.into(),
            branch: None,
            changes,
            collapsed: Cow::Borrowed(&folded),
            from: "",
            files_apart,
        };
        let members = [member(1, "shop", &all[..], true), member(2, "docs", &docs[..], false), member(3, "site", &site[..], true)];
        let wanted = [
            "@ shop 5",
            "  src/Cart.swift",
            "  src/Order.swift",
            "  v unversioned 1",
            "    notes.txt",
            "  > tests 2",
            "@ docs 1",
            "  Tests/OrderTests.swift",
            "@ site 2",
            "  src/Order.swift",
            "  > tests 1",
        ];
        assert_eq!(describe(&group_changes::rows(&members, true, &HashSet::new(), &"".into())), wanted);
        let files = group_changes::files_for(&HashSet::from([group_changes::row_id(1, "g:tests")]), &members, &"".into());
        assert_eq!(files.len(), 1);
        assert_eq!(paths(&files[0].1), ["Tests/OrderTests.swift", "Tests/Helpers/Shop.swift"]);
        let order = |picked: Option<&str>| group_changes::ordered_files(&members, true, &"".into(), picked).len();
        assert_eq!((order(None), order(Some("1|f:Tests/Helpers/Shop.swift"))), (5, 6));
    }

    #[test]
    fn a_groups_filter_opens_them_in_each_repository() {
        let dir = tempfile::tempdir().unwrap();
        let (mut app, _) = app_with(dir.path(), project_with(changes(), true));
        app.settings.groups.push(PathBuf::from("/nonexistent-dif"));
        let folded = |app: &App| -> HashSet<String> { app.group_members(Path::new("/nonexistent-dif"))[0].collapsed.clone().into_owned() };
        assert_eq!(folded(&app), change_tree::apart_headers());
        app.group_filter.set_text("order");
        assert_eq!(folded(&app), HashSet::new());
        app.projects[0].fold_under("g:tests", true, FileList::Changes, &"order".into());
        assert_eq!(folded(&app), HashSet::from(["g:tests".to_string()]));
    }
}
