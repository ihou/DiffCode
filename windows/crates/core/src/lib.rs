//! DiffCode's platform-neutral core: running git and parsing its output, the diff model, syntax colouring,
//! commits (whole and partial), history and the rest. Nothing here touches a window or an OS API beyond
//! files and processes, so all of it is developed and tested on any machine.

pub mod lang;
pub mod util;
pub mod text_codec;
pub mod git;
pub mod proxy;
pub mod wsl;
pub mod ssh;
pub mod host;
pub mod refresh;
pub mod remote;
pub mod remote_config;
pub mod syntax;
pub mod markdown;
pub mod markdown_assets;
pub mod markdown_html;
pub mod math;
pub mod mermaid;
pub mod text_editing;
pub mod diff;
pub mod change_text;
pub mod working_tree;
pub mod gitignore;
pub mod untrack;
pub mod commit;
pub mod staging;
pub mod ai;
pub mod history;
pub mod history_edits;
pub mod ref_edits;
pub mod git_flow;
pub mod commit_places;
pub mod annotations;
pub mod fuzzy;
pub mod code_blocks;
pub mod watcher;
pub mod editor_session;
pub mod external_editor;
