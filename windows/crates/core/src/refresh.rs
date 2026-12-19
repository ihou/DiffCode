//! One refresh of a repository on another computer (#13), asked for in a single ssh.
//!
//! A refresh needs several answers: where git keeps the repository, what changed, how much of each file changed, what
//! each changed file looks like (size, time, lines), whether git is in the middle of something, the message it prepared,
//! and, when the sidebar shows them, the files of the repository and the ones git ignores. Asked one after another,
//! each is a round trip, and on a Windows computer each is a connection of its own.
//!
//! So a Windows computer is asked once: `ssh::run_all` sends one script with one `@@DC` frame per answer, and the
//! script itself carries what one answer says to the next (the git directory the markers are looked for in, the files
//! the survey looks at). A Unix computer keeps its long-lived connections, and is asked as it always was: it pays no
//! login for a round trip, and its shell is one DiffCode can keep talking to.
//!
//! Nothing here is guessed from a clock: a refresh is the work `Project::run_refresh` starts, and its commands are the
//! ones that work needs. Two refreshes are two scripts, never one connection shared between them.

use std::path::{Path, PathBuf};

use crate::git::{self, RepoStatus};
use crate::host;
use crate::remote;
use crate::ssh;

/// What a refresh was asked for: the work one look at a repository needs.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Wanted {
    /// The staging-area mode (#35): the changes split into what is staged and what is not, with the counts of each.
    pub staging: bool,
    /// The files of the repository, for the tree (`Project::load_tree`).
    pub files: bool,
    /// The files git ignores, when the tree shows them.
    pub ignored: bool,
}

/// What one refresh found.
#[derive(Clone, Debug)]
pub struct Answers {
    /// Where git keeps the repository, once known.
    pub git_directory: Option<PathBuf>,
    pub status: git::Result<RepoStatus>,
    /// The message git prepared for the commit that finishes a merge, when one stopped for conflicts.
    pub prepared: Option<String>,
    /// The repository's files, when they were asked for (None when they were not).
    pub files: Option<Vec<String>>,
    /// The files git ignores, when they were asked for (None when they were not).
    pub ignored: Option<Vec<String>>,
}

/// Looks at the repository `dir` there, asking for everything `wanted` needs. Blocks: a refresh runs on a worker thread.
pub fn look(dir: &Path, known: Option<&Path>, wanted: Wanted) -> Answers {
    let at = ssh::location(dir);
    // A Windows computer is asked once, in one script; a Unix one keeps its connections and is asked as before.
    let windows = match &at {
        Some(at) => ssh::is_windows(&at.target).unwrap_or(false),
        None => false,
    };
    if !windows {
        return asked_one_by_one(dir, known, wanted);
    }
    asked_in_one_script(dir, known, wanted)
}

/// The answers, from one script on a Windows computer. A script that could not run leaves the status failing with what
/// ssh said, and every other answer empty: the refresh then says why, as a single failed command did.
fn asked_in_one_script(dir: &Path, known: Option<&Path>, wanted: Wanted) -> Answers {
    let Some(at) = ssh::location(dir) else { return asked_one_by_one(dir, known, wanted) };
    let steps = steps(dir, known, wanted);
    let commands: Vec<String> = steps.iter().map(|(_, command)| command.clone()).collect();
    let replies = match ssh::run_all(&at.target, &commands, None) {
        Ok(replies) => replies,
        Err(error) => {
            // Nothing came back: leave the files and ignored lists as they were (None), so a failed refresh never
            // replaces the tree with an empty one.
            return Answers {
                git_directory: known.map(Path::to_path_buf),
                status: Err(git::Error::Spawn(error.message())),
                prepared: None,
                files: None,
                ignored: None,
            };
        }
    };
    let mut directory = known.map(Path::to_path_buf);
    let mut status: Option<git::Result<RepoStatus>> = None;
    let mut numstat = std::collections::HashMap::new();
    let mut staged = std::collections::HashMap::new();
    let mut unstaged = std::collections::HashMap::new();
    let mut survey = std::collections::HashMap::new();
    let mut prepared = None;
    let mut files = None;
    let mut ignored = None;
    for ((step, _), reply) in steps.iter().zip(&replies) {
        match step {
            Step::Directory => {
                if reply.status == 0 {
                    let said = reply.output_text();
                    let path = said.trim();
                    if !path.is_empty() {
                        directory = Some(git::path_from_git(dir, path));
                    }
                }
            }
            Step::Status => {
                status = Some(if reply.status == 0 { Ok(git::parse_status(&reply.output)) } else { Err(git::remote_failure(reply)) });
            }
            Step::Numstat if reply.status == 0 => numstat = git::parse_numstat(&reply.output),
            Step::Staged if reply.status == 0 => staged = git::parse_numstat(&reply.output),
            Step::Unstaged if reply.status == 0 => unstaged = git::parse_numstat(&reply.output),
            Step::Survey if reply.status == 0 => {
                survey = host::survey_from(&reply.output);
                host::remember(&survey, dir);
            }
            Step::Operation => {
                if let Some(found) = status.as_mut().and_then(|s| s.as_mut().ok()) {
                    found.operation = remote::operation_from_text(&reply.output_text());
                }
            }
            Step::Prepared => {
                if reply.status == 0 {
                    prepared = remote::prepared_from(&String::from_utf8_lossy(&reply.output));
                }
            }
            Step::Files if reply.status == 0 => files = Some(git::parse_files(&reply.output)),
            Step::Ignored if reply.status == 0 => ignored = Some(git::parse_ignored(&reply.output)),
            // A step that failed (or was skipped by its guard): its answer is left out, never filled with an empty
            // list that would read as "there are none".
            _ => {}
        }
    }
    let mut status = match status {
        Some(status) => status,
        // The script ran but never said what changed: a reply of its own was lost, which is worth saying plainly.
        None => Err(git::Error::Spawn(ssh::unexpected_reply().to_string())),
    };
    if let Ok(found) = status.as_mut() {
        fill_counts(found, &numstat, &staged, &unstaged, &survey, dir, wanted.staging);
    }
    Answers { git_directory: directory, status, prepared, files, ignored }
}

/// What a status refresh does with the answers it got: the counts of each change, and the two lists of the staging-area
/// mode. The same whether they came one by one or from one script.
fn fill_counts(
    status: &mut RepoStatus,
    numstat: &std::collections::HashMap<String, (usize, usize)>,
    staged: &std::collections::HashMap<String, (usize, usize)>,
    unstaged: &std::collections::HashMap<String, (usize, usize)>,
    survey: &std::collections::HashMap<String, host::Survey>,
    dir: &Path,
    staging: bool,
) {
    status.is_split = staging;
    if status.changes.is_empty() {
        return;
    }
    git::fill_numstat(status, numstat, survey, dir);
    if staging {
        let (staged_entries, unstaged_entries) = git::staging_entries(&status.changes);
        status.staged = staged_entries;
        status.unstaged = unstaged_entries;
        git::fill_staging(status, staged, unstaged);
        status.split = status.staged.iter().chain(status.unstaged.iter()).cloned().collect();
    }
}

/// A Unix computer, asked as it always was: its connections stay open, so a round trip costs no login, and the shell
/// there is one DiffEditor can keep talking to.
fn asked_one_by_one(dir: &Path, known: Option<&Path>, wanted: Wanted) -> Answers {
    let directory = known.map(Path::to_path_buf).or_else(|| remote::git_directory(dir));
    let status = git::status_with(dir, directory.as_deref(), wanted.staging);
    let prepared = directory.as_deref().and_then(remote::prepared_message);
    let files = wanted.files.then(|| git::list_files(dir));
    let ignored = wanted.ignored.then(|| git::list_ignored(dir));
    Answers { git_directory: directory, status, prepared, files, ignored }
}

/// One answer of a refresh, and the shell line that gives it.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Step {
    Directory,
    Status,
    Names,
    Numstat,
    Staged,
    Unstaged,
    Survey,
    Operation,
    Prepared,
    Files,
    Ignored,
}

/// Runs `command` and keeps its output in a file of the script's own, printing it on: the status the frame reports is
/// the command's own, not `cat`'s.
fn saved(name: &str, command: &str) -> String {
    format!("{command} >\"$__dc_d/{name}\"; __dc_rc=$?; cat \"$__dc_d/{name}\"; exit $__dc_rc")
}

/// The commands of one refresh, in the order the script runs them. What one answer says is kept in a file of the
/// script's own (see `ssh::PRELUDE`) for the answers that need it: the git directory, and the status the survey's
/// files come from.
fn steps(dir: &Path, known: Option<&Path>, wanted: Wanted) -> Vec<(Step, String)> {
    let mut steps = Vec::new();
    // Where git keeps the repository: asked only when it is not known yet, and written down for the rest of the script.
    let directory = known.and_then(ssh::location).map(|at| at.path);
    steps.push((
        Step::Directory,
        match &directory {
            Some(path) => format!("printf '%s\\n' {} >\"$__dc_d/gd\"; cat \"$__dc_d/gd\"", ssh::quote(path)),
            None => saved("gd", &git::git_directory_line(dir)),
        },
    ));
    steps.push((Step::Status, saved("s", &git::status_line(dir))));
    steps.push((Step::Numstat, git::numstat_line(dir)));
    if wanted.staging {
        steps.push((Step::Staged, git::remote_line(dir, &git::args(&["diff", "--cached", "--numstat", "-z", "-M"]))));
        steps.push((Step::Unstaged, git::remote_line(dir, &git::args(&["diff", "--numstat", "-z"]))));
    }
    // The names of the changed files, for the survey that follows: written down once, so that the survey reads a file
    // rather than asking git a second time for what the status already said.
    steps.push((Step::Names, saved("names", &git::changed_list_line(dir))));
    if let Some(script) = host::survey_changed_script(dir) {
        steps.push((Step::Survey, script));
    }
    // What git stopped in the middle of, and the message it prepared: looked for in the git directory the first step
    // wrote down, in this same script.
    steps.push((Step::Operation, format!("cd -- \"$(cat \"$__dc_d/gd\")\" || exit 3\n{}", remote::operation_script())));
    steps.push((Step::Prepared, format!("cd -- \"$(cat \"$__dc_d/gd\")\" || exit 3\n{}", remote::prepared_script("."))));
    if wanted.files {
        steps.push((Step::Files, git::list_files_line(dir)));
    }
    if wanted.ignored {
        steps.push((Step::Ignored, git::list_ignored_line(dir)));
    }
    steps
}

#[cfg(test)]
mod tests {
    use super::*;

    fn remote() -> PathBuf {
        PathBuf::from("ssh://me@server/srv/app")
    }

    #[test]
    fn one_refresh_is_one_script_with_a_frame_for_each_answer() {
        let steps = steps(&remote(), None, Wanted::default());
        let kinds: Vec<Step> = steps.iter().map(|(step, _)| *step).collect();
        assert_eq!(
            kinds,
            vec![
                Step::Directory,
                Step::Status,
                Step::Numstat,
                Step::Names,
                Step::Survey,
                Step::Operation,
                Step::Prepared
            ]
        );
        // The answers the script needs again are kept in files of its own, not asked for twice.
        assert!(steps[0].1.contains("$__dc_d/gd"));
        assert!(steps[1].1.contains("$__dc_d/s"));
        // Nothing in the script reads commands from standard input: it is a script file, run as one.
        for (_, command) in &steps {
            assert!(!command.contains("bash -s"), "{command}");
            assert!(!command.contains(" -s\""), "{command}");
        }
    }

    #[test]
    fn the_tree_and_the_ignored_files_are_asked_for_only_when_wanted() {
        let plain: Vec<Step> = steps(&remote(), None, Wanted::default()).into_iter().map(|(s, _)| s).collect();
        assert!(!plain.contains(&Step::Files) && !plain.contains(&Step::Ignored));
        let tree: Vec<Step> =
            steps(&remote(), None, Wanted { files: true, ignored: true, staging: false }).into_iter().map(|(s, _)| s).collect();
        assert!(tree.contains(&Step::Files) && tree.contains(&Step::Ignored));
        // They come last, so a repository with a great many files costs nothing to a refresh that does not show them.
        assert_eq!(tree[tree.len() - 2..], [Step::Files, Step::Ignored]);
    }

    #[test]
    fn a_staging_area_mode_refresh_asks_for_both_halves() {
        let kinds: Vec<Step> =
            steps(&remote(), None, Wanted { staging: true, files: false, ignored: false }).into_iter().map(|(s, _)| s).collect();
        assert!(kinds.contains(&Step::Staged) && kinds.contains(&Step::Unstaged));
    }

    #[test]
    fn a_known_git_directory_is_written_down_rather_than_asked_for() {
        let known = PathBuf::from("ssh://me@server/srv/app/.git");
        let steps = steps(&remote(), Some(&known), Wanted::default());
        assert_eq!(steps[0].0, Step::Directory);
        assert!(steps[0].1.contains("/srv/app/.git"), "{}", steps[0].1);
        assert!(!steps[0].1.contains("rev-parse"), "{}", steps[0].1);
    }

    #[test]
    fn the_counts_of_a_status_come_from_the_answers_it_was_given() {
        let mut status = RepoStatus::default();
        status.changes.push(git::FileChange::new("a.txt", None, git::ChangeKind::Modified));
        status.changes.push(git::FileChange::new("new.txt", None, git::ChangeKind::Untracked));
        let mut numstat = std::collections::HashMap::new();
        numstat.insert("a.txt".to_string(), (3usize, 1usize));
        let mut survey = std::collections::HashMap::new();
        survey.insert("new.txt".to_string(), host::Survey { size: 12, modified: 0.0, lines: Some(4) });
        fill_counts(&mut status, &numstat, &std::collections::HashMap::new(), &std::collections::HashMap::new(), &survey, &remote(), false);
        assert_eq!(status.changes[0].additions, Some(3));
        assert_eq!(status.changes[0].deletions, Some(1));
        // An untracked file is not in git's diff: its lines come from the survey.
        assert_eq!(status.changes[1].additions, Some(4));
    }

    #[test]
    fn a_saved_answer_keeps_the_commands_own_exit_status() {
        // `git ... >file; cat file` would report cat's status: the command's own has to survive the cat.
        let command = saved("s", "git status --porcelain");
        assert_eq!(command, "git status --porcelain >\"$__dc_d/s\"; __dc_rc=$?; cat \"$__dc_d/s\"; exit $__dc_rc");
        // The steps that keep an answer in a file use it.
        let steps = steps(&remote(), None, Wanted::default());
        assert!(steps[1].1.contains("exit $__dc_rc"), "{}", steps[1].1);
        assert!(steps[3].1.contains("exit $__dc_rc"), "{}", steps[3].1);
    }
}