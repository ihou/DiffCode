//! Names the user gives projects in DiffCode (#127). Only what DiffCode shows changes: the folder keeps its name.

use super::dialog::{DialogRequest, DialogStyle};
use super::project::{Project, ProjectId};
use super::{project_tree, App};
use crate::core::lang::l;
use crate::core::lf;
use crate::icons::Icon;

/// The name to keep for what was typed, on one line: None, the folder's own name, for an empty one or for the folder's
/// name itself.
pub fn cleaned(text: &str, folder_name: &str) -> Option<String> {
    let name = text.replace(['\r', '\n', '\t'], " ");
    let name = name.trim();
    (!name.is_empty() && name != folder_name).then(|| name.to_string())
}

impl Project {
    /// Gives the project a name of its own in DiffCode, or with None its folder's back.
    pub fn set_display_name(&mut self, name: Option<String>) {
        self.name = name.clone().unwrap_or_else(|| self.folder_name.clone());
        self.display_name = name;
    }
}

impl App {
    /// Asks for the name the project goes by in DiffCode, with the one it has now picked, ready to be typed over.
    pub fn ask_project_name(&mut self, id: ProjectId) {
        let Some(p) = self.project(id) else { return };
        let (name, folder) = (p.name.clone(), p.folder_name.clone());
        let request = DialogRequest::new(DialogStyle::Info, Icon::Edit, lf!("Rename “{name}”", "重命名“{name}”"), l("Rename", "重命名"))
            .message(lf!(
                "The name it goes by in DiffCode. The folder keeps its name, {folder}; leave the field empty to go back to it.",
                "这是它在 DiffCode 里显示的名字，文件夹本身不改名（{folder}）。留空就恢复成文件夹的名字。"
            ))
            .with_input(folder, &name, |_| None)
            .answer(move |app, answer| app.set_display_name(id, &answer.text));
        self.ask(request);
    }

    /// Gives the project a name of its own in DiffCode, kept across launches; an empty one brings back its folder's.
    pub fn set_display_name(&mut self, id: ProjectId, text: &str) {
        let Some(p) = self.project_mut(id) else { return };
        let name = cleaned(text, &p.folder_name);
        p.set_display_name(name.clone());
        let key = project_tree::key(&p.url);
        match name {
            Some(name) => self.settings.project_names.insert(key, name),
            None => self.settings.project_names.remove(&key),
        };
        self.settings.save();
    }

    /// The name a project had in DiffCode, for one listed (again).
    pub(super) fn apply_display_name(&self, project: &mut Project) {
        let name = self.settings.project_names.get(&project_tree::key(&project.url)).cloned();
        project.set_display_name(name);
    }

    /// Find Action's Rename Project…: the project on screen.
    pub fn rename_current_project(&mut self) {
        if let Some(id) = self.selected {
            self.ask_project_name(id);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::app::settings::Settings;
    use std::path::Path;

    fn app(dir: &Path) -> App {
        let mut app = App::new(Settings::load(&dir.join("settings.ini")));
        app.next_project_id = 1;
        app
    }

    #[test]
    fn what_is_kept_of_what_was_typed() {
        assert_eq!(cleaned("  Shop App ", "shop").as_deref(), Some("Shop App"));
        assert_eq!(cleaned("商城\r\n", "shop").as_deref(), Some("商城"));
        assert_eq!(cleaned("a\tb\nc", "shop").as_deref(), Some("a b c"), "one line, as the settings file keeps it");
        assert_eq!(cleaned("", "shop"), None);
        assert_eq!(cleaned("   ", "shop"), None, "nothing but spaces is no name");
        assert_eq!(cleaned("shop", "shop"), None, "the folder's own name is no name of its own");
        assert_eq!(cleaned("Shop", "shop").as_deref(), Some("Shop"));
    }

    #[test]
    fn a_name_shows_in_place_of_the_folder_is_kept_and_clearing_brings_it_back() {
        let dir = tempfile::tempdir().unwrap();
        let file = dir.path().join("settings.ini");
        std::fs::create_dir_all(dir.path().join("work").join("shop")).unwrap();
        let mut app = app(dir.path());
        let work = app.install(dir.path().join("work"));
        let shop = app.install(dir.path().join("work").join("shop"));
        app.selected = Some(shop);

        app.rename_current_project();
        let input = app.dialog.as_ref().and_then(|d| d.input.as_ref()).expect("asks for the name");
        assert_eq!(input.field.text, "shop", "the name it goes by now");
        assert_eq!((input.field.anchor, input.field.caret), (0, 4), "all of it picked, ready to be typed over");
        app.dialog.as_mut().unwrap().input.as_mut().unwrap().field.set_text("  Shop App ");
        app.answer_dialog(true);
        let p = app.project(shop).unwrap();
        assert_eq!((p.name.as_str(), p.folder_name.as_str(), p.display_name.as_deref()), ("Shop App", "shop", Some("Shop App")));
        assert!(dir.path().join("work").join("shop").is_dir(), "the folder is not touched");
        // Under a folder of repositories it goes by its name, not by its path from there; found by either.
        assert_eq!(app.group_title(shop, dir.path()), "Shop App");
        assert_eq!(app.project_matches("Shop App").into_iter().collect::<Vec<_>>(), [1]);
        app.set_display_name(work, "Base");
        assert_eq!(app.project_matches("work").into_iter().collect::<Vec<_>>(), [0], "still found by its folder's name");
        app.set_display_name(work, "");

        // The next launch: read from the file, and given to the project when it is listed.
        let mut next = App::new(Settings::load(&file));
        assert_eq!(next.settings.project_names.values().collect::<Vec<_>>(), ["Shop App"]);
        let again = next.install(dir.path().join("work").join("shop"));
        assert_eq!(next.project(again).unwrap().name, "Shop App");
        let other = next.install(dir.path().join("work"));
        assert_eq!(next.project(other).unwrap().name, "work");

        app.set_display_name(shop, " ");
        let p = app.project(shop).unwrap();
        assert_eq!((p.name.as_str(), p.display_name.as_deref()), ("shop", None));
        assert!(Settings::load(&file).project_names.is_empty(), "no line left for it");
        assert_eq!(app.group_title(shop, dir.path()), "work/shop", "its path from the group again");
    }

    /// Taken out of the list, its name goes too; a window of one folder's repositories leaves the names alone.
    #[test]
    fn a_removed_project_leaves_no_name() {
        let dir = tempfile::tempdir().unwrap();
        let file = dir.path().join("settings.ini");
        let mut app = app(dir.path());
        let shop = app.install(dir.path().join("shop"));
        app.set_display_name(shop, "Shop App");

        let mut window = App::new(Settings::load(&file));
        window.open_single(crate::app::launch::SingleRepository { folder: dir.path().to_path_buf(), selection: crate::core::git::FolderSelection::Group(Vec::new()) });
        let there = window.install(dir.path().join("shop"));
        assert_eq!(window.project(there).unwrap().name, "Shop App");
        window.remove_project(there);
        assert_eq!(Settings::load(&file).project_names.len(), 1);

        app.remove_project(shop);
        assert!(app.settings.project_names.is_empty());
        assert!(Settings::load(&file).project_names.is_empty());
    }

    /// A top tab's × (#64) takes the names of what it held; its Undo brings them back.
    #[test]
    fn the_undo_of_a_closed_tab_brings_the_names_back() {
        let dir = tempfile::tempdir().unwrap();
        for folder in ["shop/plugins/payments", "blog"] {
            std::fs::create_dir_all(dir.path().join(folder)).unwrap();
        }
        let mut app = app(dir.path());
        let shop = app.install(dir.path().join("shop"));
        let payments = app.install(dir.path().join("shop/plugins/payments"));
        app.install(dir.path().join("blog"));
        app.set_display_name(shop, "Shop App");
        app.set_display_name(payments, "支付");
        app.selected = Some(shop);
        let key = app.tab_key_of(shop).unwrap();
        app.close_tab(&key);
        assert!(app.settings.project_names.is_empty());
        let undo = app.toast.as_mut().and_then(|t| t.action.take()).expect("an Undo in the toast");
        (undo.handler)(&mut app);
        let names: Vec<&str> = app.projects.iter().map(|p| p.name.as_str()).collect();
        assert_eq!(names, ["Shop App", "支付", "blog"]);
        assert_eq!(Settings::load(&dir.path().join("settings.ini")).project_names.len(), 2);
    }
}
