//! The conversation with a computer that runs Windows, against the machine itself when it is named in the
//! environment: `DIF_SSH_TEST_WINDOWS` (`me@server`, or an alias from `~/.ssh/config`). Without it there is nothing
//! to test against and every test here returns.
//!
//! A Windows computer has no `/bin/sh`: its ssh hands the command to `cmd.exe` (or to PowerShell), and what starts
//! the shell the conversation goes through is the Git Bash the machine has. Nothing here asks what the computer
//! runs: the first connection tries `exec /bin/sh`, and the failure it gets is what starts the search for Git Bash.
//! So a test that simply uses the computer is a test of that path.

use diffcode_core::ssh::{self, Target};

fn target() -> Option<Target> {
    let host = std::env::var("DIF_SSH_TEST_WINDOWS").ok()?;
    if host.is_empty() {
        return None;
    }
    Target::parse(&host)
}

#[test]
fn a_windows_computer_answers_through_its_git_bash() {
    let Some(target) = target() else { return };
    // The shell starts and the protocol answers: this is the part a Windows computer could not do at all.
    let reply = ssh::run(&target, "echo hello", None).expect("the shell there answers");
    assert_eq!(reply.status, 0, "{}", reply.error_text());
    assert_eq!(reply.output_text().trim(), "hello");
    // A folder named by a drive letter is absolute there, and git names it that way.
    let reply = ssh::run(&target, "cd / && pwd", None).unwrap();
    assert!(ssh::is_absolute_there(reply.output_text().trim()));
    // A command that ends in `exit` must not take the shell with it: it runs in a subshell, so the next command
    // still has a connection to go through. This is the shape of the one that adds a repository.
    let leaving = ssh::run(&target, "[ -d . ] || exit 3; cd -- . || exit 4; echo still-here", None).unwrap();
    assert_eq!(leaving.status, 0, "{}", leaving.error_text());
    assert_eq!(leaving.output_text().trim(), "still-here");
    let after = ssh::run(&target, "echo alive", None).expect("the shell survived `exit`");
    assert_eq!(after.output_text().trim(), "alive");
}

/// A folder there that holds several repositories, as a workspace usually does, is added as all of them.
///
/// `DIF_SSH_TEST_WINDOWS_WORKSPACE` names one (`me@server:E:/work`); the folder must hold at least one repository
/// directly, which is what the test then looks for.
#[test]
fn a_workspace_there_offers_the_repositories_inside_it() {
    let Some(host) = target() else { return };
    let Ok(workspace) = std::env::var("DIF_SSH_TEST_WINDOWS_WORKSPACE") else { return };
    let Some(typed) = ssh::Typed::parse(&workspace) else { panic!("not a folder: {workspace}") };
    assert!(!typed.from_home, "{workspace} must name a path, not a folder in the home one");
    let at = ssh::Location { target: host.clone(), path: typed.path.clone() };
    let found = ssh::nested_repositories(&at, 3);
    assert!(!found.is_empty(), "nothing found in {workspace}");
    for repository in &found {
        // Each is a folder there, named the way git there names it.
        let at = ssh::location(repository).unwrap_or_else(|| panic!("{repository:?}"));
        assert!(at.path.starts_with(&typed.path), "{repository:?}");
        // And git there agrees it is a repository.
        let reply = ssh::run(&host, &format!("cd -- {} && git rev-parse --show-toplevel", ssh::quote(&at.path)), None).unwrap();
        assert_eq!(reply.status, 0, "{repository:?}: {}", reply.error_text());
    }
}


/// One batch on a Windows computer: every command answers with its own status and its own output, in order, with
/// stdout and stderr kept apart, and the batch ends with the connection closed (nothing left running there).
#[test]
fn a_batch_there_answers_each_command_in_one_script() {
    let Some(target) = target() else { return };
    // The first call learns where Git Bash is; the batch runs in one ssh from there on.
    let _ = ssh::run(&target, "echo ready", None).expect("the computer answers");
    let commands: Vec<String> = vec![
        "echo A".into(),
        "echo 中文".into(),
        "echo ERR >&2".into(),
        "exit 7".into(),
        "printf 'it\\'s quoted' ".into(),
    ];
    let replies = ssh::run_all(&target, &commands, None).expect("the batch answers");
    assert_eq!(replies.len(), commands.len());
    assert_eq!((replies[0].status, replies[0].output_text().trim()), (0, "A"));
    assert_eq!((replies[1].status, replies[1].output_text().trim()), (0, "中文"));
    assert_eq!((replies[2].status, replies[2].error_text().trim()), (0, "ERR"));
    assert_eq!(replies[3].status, 7);
    assert_eq!(replies[4].output_text(), "it's quoted");
    // The batch ended normally: the next command runs on a fresh connection.
    assert_eq!(ssh::run(&target, "echo again", None).unwrap().output_text().trim(), "again");
}

/// A refresh-sized batch (30+ commands) completes in one script, in order, and leaves nothing of its own behind.
#[test]
fn a_long_batch_there_runs_in_order() {
    let Some(target) = target() else { return };
    let _ = ssh::run(&target, "echo ready", None).expect("the computer answers");
    let commands: Vec<String> = (0..40).map(|i| format!("echo LINE_{i}")).collect();
    let replies = ssh::run_all(&target, &commands, None).expect("the long batch answers");
    assert_eq!(replies.len(), commands.len());
    for (i, reply) in replies.iter().enumerate() {
        assert_eq!(reply.status, 0, "command {i}: {}", reply.error_text());
        assert_eq!(reply.output_text().trim(), format!("LINE_{i}"));
        assert!(reply.error.is_empty(), "command {i} wrote to stderr");
    }
    // Nothing of the batch is left running there: the next command runs at once.
    assert_eq!(ssh::run(&target, "echo done", None).unwrap().output_text().trim(), "done");
}
