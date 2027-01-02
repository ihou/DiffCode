//! Blame, file and line history, comparing with another commit, and the commit graph with its branches and tags.

use std::collections::{HashMap, HashSet};
use std::path::Path;

use crate::diff::{self, join_repo_path, Hunk};
use crate::git::{self, parse_commit, parse_log, parse_name_status, parse_numstat, ChangeKind, Commit, FileChange};
use crate::util::natural_cmp;

// MARK: - Blame

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct BlameEntry {
    pub hash: String,
    pub author: String,
    pub email: String,
    /// Seconds since 1970.
    pub date: i64,
    pub summary: String,
    /// The file's path in this commit (renamed since, it is not the path blamed).
    pub path: String,
    /// The commit before this one that had the file, and its path there (`previous` in the porcelain): where the
    /// lines this commit changed came from. None for the commit that added the file.
    pub previous: Option<(String, String)>,
}

impl BlameEntry {
    pub fn short_hash(&self) -> &str {
        &self.hash[..self.hash.len().min(7)]
    }
}

/// Who last changed each line of a file, from `git blame --porcelain`.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Blame {
    pub entries: Vec<BlameEntry>,
    /// The entry of each line, in order; None for a line that is not committed yet.
    pub lines: Vec<Option<u32>>,
    /// Where each line was in its commit's version of the file (0-based); None for a line that is not committed yet.
    pub origins: Vec<Option<u32>>,
}

pub const UNCOMMITTED_HASH: &str = "0000000000000000000000000000000000000000";

/// `rev` None blames the file in the working tree, where lines not committed yet have no entry.
pub fn blame(path: &str, rev: Option<&str>, dir: &Path) -> git::Result<Blame> {
    let mut args = vec!["blame".to_string(), "--porcelain".into()];
    if let Some(rev) = rev {
        args.push(rev.to_string());
    }
    args.push("--".into());
    args.push(path.to_string());
    Ok(parse_blame(&git::run(dir, args)?))
}

/// Parses `git blame --porcelain`. Each line comes as a header (`<hash> <orig> <final> [<count>]`), the commit's
/// details the first time that commit appears, then the line itself after a tab.
pub fn parse_blame(data: &[u8]) -> Blame {
    let mut blame = Blame::default();
    let mut known: HashMap<&[u8], u32> = HashMap::new();
    let mut current: Option<u32> = None;
    let mut describing = false;
    let mut final_line = 0usize;
    let mut origin_line = 0usize;
    let text = |b: &[u8]| String::from_utf8_lossy(b).into_owned();
    let is_hex = |b: u8| b.is_ascii_digit() || (b'a'..=b'f').contains(&b);

    for line in data.split(|&b| b == b'\n') {
        if line.is_empty() {
            continue;
        }
        if line[0] == b'\t' {
            // The line itself.
            if final_line == 0 {
                continue;
            }
            if blame.lines.len() < final_line {
                blame.lines.resize(final_line, None);
                blame.origins.resize(final_line, None);
            }
            blame.lines[final_line - 1] = current;
            blame.origins[final_line - 1] =
                if current.is_some() && origin_line > 0 { Some(origin_line as u32 - 1) } else { None };
        } else if line.len() >= 41 && line[40] == b' ' && line[..40].iter().all(|&b| is_hex(b)) {
            // Header: hash, line in the original file, line in this one, [lines in the group].
            let hash = &line[..40];
            let mut fields = line[41..].split(|&b| b == b' ');
            let mut number = || {
                fields.next().and_then(|f| std::str::from_utf8(f).ok()).and_then(|f| f.parse().ok()).unwrap_or(0)
            };
            origin_line = number();
            final_line = number();
            if hash == UNCOMMITTED_HASH.as_bytes() {
                current = None;
                describing = false;
            } else if let Some(&index) = known.get(hash) {
                current = Some(index);
                describing = false;
            } else {
                let index = blame.entries.len() as u32;
                known.insert(hash, index);
                blame.entries.push(BlameEntry { hash: text(hash), ..Default::default() });
                current = Some(index);
                describing = true;
            }
        } else if current.is_some_and(|i| !blame.entries[i as usize].path.is_empty()) {
            // A commit's details are given once; its file's name again only when it had more than one.
        } else if let (Some(index), Some(rest)) = (current, line.strip_prefix(b"previous ")) {
            // "previous <hash> <path>": the commit before, and the file's path there.
            if rest.len() > 41 && rest[40] == b' ' {
                blame.entries[index as usize].previous = Some((text(&rest[..40]), unquote_path(&text(&rest[41..]))));
            }
        } else if let (Some(index), Some(rest)) = (current, line.strip_prefix(b"filename ")) {
            blame.entries[index as usize].path = unquote_path(&text(rest));
        } else if describing {
            let Some(index) = current else { continue };
            let entry = &mut blame.entries[index as usize];
            if let Some(rest) = line.strip_prefix(b"author ") {
                entry.author = text(rest);
            } else if let Some(rest) = line.strip_prefix(b"author-mail ") {
                let rest = rest.strip_prefix(b"<").unwrap_or(rest);
                let rest = rest.strip_suffix(b">").unwrap_or(rest);
                entry.email = text(rest);
            } else if let Some(rest) = line.strip_prefix(b"author-time ") {
                entry.date = text(rest).trim().parse().unwrap_or(0);
            } else if let Some(rest) = line.strip_prefix(b"summary ") {
                entry.summary = text(rest);
            }
        }
    }
    blame
}

/// A path as git writes it in the porcelain: as it is, or in double quotes with C escapes when it has a quote, a
/// backslash or a control character in it (the rest stays as it is, `core.quotePath` being off).
pub fn unquote_path(text: &str) -> String {
    let bytes = text.as_bytes();
    if bytes.len() < 2 || bytes[0] != b'"' || bytes[bytes.len() - 1] != b'"' {
        return text.to_string();
    }
    let end = bytes.len() - 1;
    let mut out = Vec::with_capacity(end);
    let mut i = 1;
    while i < end {
        let b = bytes[i];
        if b != b'\\' || i + 1 >= end {
            out.push(b);
            i += 1;
            continue;
        }
        let next = bytes[i + 1];
        if (b'0'..=b'7').contains(&next) {
            // Up to three octal digits: one byte.
            let mut value = 0u32;
            let mut k = i + 1;
            while k < end && k < i + 4 && (b'0'..=b'7').contains(&bytes[k]) {
                value = value * 8 + u32::from(bytes[k] - b'0');
                k += 1;
            }
            out.push(value as u8);
            i = k;
            continue;
        }
        out.push(match next {
            b'n' => b'\n',
            b't' => b'\t',
            b'r' => b'\r',
            b'a' => 0x07,
            b'b' => 0x08,
            b'f' => 0x0C,
            b'v' => 0x0B,
            other => other,
        });
        i += 2;
    }
    String::from_utf8_lossy(&out).into_owned()
}

// MARK: - File and line history

/// `--grep` arguments for a Log search, matched case-insensitively and literally.
pub fn grep_arguments(query: &str) -> Vec<String> {
    let q = query.trim();
    if q.is_empty() {
        Vec::new()
    } else {
        vec!["-i".into(), "--fixed-strings".into(), format!("--grep={q}")]
    }
}

/// Commits that changed `path`, newest first, following it through renames, with the path the file had in each.
/// `scope` is where the history starts: nothing for HEAD, `--all`, or a revision.
pub fn file_history(
    path: &str,
    dir: &Path,
    skip: usize,
    limit: usize,
    query: &str,
    scope: &[String],
) -> git::Result<(Vec<Commit>, HashMap<String, String>)> {
    let search = grep_arguments(query);
    let mut args: Vec<String> = vec![
        "--literal-pathspecs".into(),
        "log".into(),
        format!("--format=%x1e{}", git::LOG_FIELDS),
        "--decorate=full".into(),
        "--follow".into(),
        "--name-only".into(),
        "-z".into(),
    ];
    if search.is_empty() {
        args.push(format!("--skip={skip}"));
        args.push(format!("--max-count={limit}"));
    }
    args.extend(scope.iter().cloned());
    args.push("--".into());
    args.push(path.to_string());
    let (commits, paths) = parse_file_history(&git::cmd(dir, args).ok(&[0, 128]).run()?);
    if search.is_empty() {
        return Ok((commits, paths));
    }
    // `--follow` loses the file at a rename when `--grep` hides the commit that renamed it. So the whole history
    // is read, and git says which of its commits match, looking under every name the file had.
    let mut names: Vec<String> = paths.values().cloned().collect::<HashSet<_>>().into_iter().collect();
    if !names.iter().any(|n| n == path) {
        names.push(path.to_string());
    }
    names.sort();
    let mut args: Vec<String> = vec!["--literal-pathspecs".into(), "log".into(), "--format=%H".into()];
    args.extend(search);
    args.extend(scope.iter().cloned());
    args.push("--".into());
    args.extend(names);
    let out = git::cmd(dir, args).ok(&[0, 128]).run_string()?;
    let matching: HashSet<&str> = out.lines().collect();
    let commits = commits.into_iter().filter(|c| matching.contains(c.hash.as_str())).skip(skip).take(limit).collect();
    Ok((commits, paths))
}

/// Commits that changed anything under the folder `path`, newest first. Git follows renames for one file only, so
/// this is what changed under the folder's present name. `scope` is where the history starts: nothing for HEAD,
/// `--all`, or a revision.
pub fn folder_history(path: &str, dir: &Path, skip: usize, limit: usize, query: &str, scope: &[String]) -> git::Result<Vec<Commit>> {
    let mut args: Vec<String> = vec![
        "--literal-pathspecs".into(),
        "log".into(),
        format!("--format={}", git::LOG_FORMAT),
        "--decorate=full".into(),
        format!("--skip={skip}"),
        format!("--max-count={limit}"),
    ];
    args.extend(grep_arguments(query));
    args.extend(scope.iter().cloned());
    args.push("--".into());
    args.push(path.to_string());
    Ok(parse_log(&git::cmd(dir, args).ok(&[0, 128]).run()?))
}

/// Parses `git log --format=%x1e<fields> --name-only -z`: `\x1e<fields>\0\n<path>\0` per commit.
pub fn parse_file_history(data: &[u8]) -> (Vec<Commit>, HashMap<String, String>) {
    let mut commits = Vec::new();
    let mut paths = HashMap::new();
    for record in data.split(|&b| b == 0x1e).filter(|r| !r.is_empty()) {
        let nul = record.iter().position(|&b| b == 0).unwrap_or(record.len());
        let Some(commit) = parse_commit(&record[..nul]) else { continue };
        if nul < record.len() {
            let mut from = nul + 1;
            while from < record.len() && record[from] == b'\n' {
                from += 1;
            }
            let to = record[from..].iter().position(|&b| b == 0).map(|p| from + p).unwrap_or(record.len());
            if to > from {
                paths.insert(commit.hash.clone(), String::from_utf8_lossy(&record[from..to]).into_owned());
            }
        }
        commits.push(commit);
    }
    (commits, paths)
}

/// Commits that changed some lines of a file (`git log -L`), newest first.
/// `lines` are 1-based, inclusive, in the file as `rev` has it; `path` is its path there. `author` lists only their
/// commits (#58).
#[allow(clippy::too_many_arguments)]
pub fn line_history(
    path: &str,
    lines: (usize, usize),
    rev: &str,
    dir: &Path,
    skip: usize,
    limit: usize,
    query: &str,
    author: Option<&git::LogAuthor>,
) -> git::Result<Vec<Commit>> {
    let mut args: Vec<String> = vec![
        "log".into(),
        format!("--format={}", git::LOG_FORMAT),
        "--decorate=full".into(),
        format!("--skip={skip}"),
        format!("--max-count={limit}"),
        "-s".into(),
        format!("-L{},{}:{}", lines.0, lines.1, path),
    ];
    args.extend(grep_arguments(query));
    args.extend(author.map(git::LogAuthor::log_arguments).unwrap_or_default());
    // A hash or HEAD, never something that reads as an option.
    args.push(rev.to_string());
    Ok(parse_log(&git::cmd(dir, args).ok(&[0, 128]).run()?))
}

/// The history of some lines of a file in the working tree, counted in HEAD (`git log -L` needs lines of a
/// commit). None when HEAD does not have the file or none of the lines.
/// `path` is in the working tree, `head_path` its path in HEAD; `lines` are 0-based, inclusive, as on disk.
pub fn head_lines(path: &str, head_path: &str, lines: (usize, usize), dir: &Path) -> Option<(usize, usize)> {
    let new = crate::host::read(&join_repo_path(dir, path))?;
    let old = git::blob("HEAD", head_path, dir)?;
    let hunks = diff::compute_hunks(Some(&old), Some(&new), false, dir)?;
    old_lines_for_new(lines, &hunks, git::line_count_of(&old))
}

/// One commit, by any name git understands.
pub fn commit(rev: &str, dir: &Path) -> Option<Commit> {
    if rev.starts_with('-') {
        return None;
    }
    let data = git::run(
        dir,
        ["log".to_string(), "-1".into(), format!("--format={}", git::LOG_FORMAT), "--decorate=full".into(), rev.into(), "--".into()],
    )
    .ok()?;
    parse_log(&data).into_iter().next()
}

// MARK: - Comparing with another commit

/// The commit a revision names, or None when it names none.
pub fn resolve_commit(rev: &str, dir: &Path) -> Option<String> {
    let name = rev.trim();
    if name.is_empty() || name.starts_with('-') {
        return None;
    }
    let out = git::run_string(dir, ["rev-parse".to_string(), "--verify".into(), "--quiet".into(), format!("{name}^{{commit}}")])
        .ok()?;
    let hash = out.trim();
    (hash.len() == 40).then(|| hash.to_string())
}

/// Where two lines of history forked: the newest commit both contain.
pub fn merge_base(a: &str, b: &str, dir: &Path) -> Option<String> {
    if a.starts_with('-') || b.starts_with('-') {
        return None;
    }
    let out = git::run_string(dir, ["merge-base", a, b]).ok()?;
    let hash = out.trim();
    (hash.len() == 40).then(|| hash.to_string())
}

/// Everything that differs between commit `base` and the working tree: tracked files as `git diff <base>` sees
/// them (staged or not), and untracked files, which `base` cannot have. With `head`, what differs between the
/// two commits instead.
pub fn compare_files(base: &str, head: Option<&str>, dir: &Path) -> git::Result<Vec<FileChange>> {
    let mut range = vec![base.to_string()];
    if let Some(h) = head {
        range.push(h.to_string());
    }
    let args = |first: &[&str]| -> Vec<String> {
        let mut a: Vec<String> = first.iter().map(|s| s.to_string()).collect();
        a.extend(range.iter().cloned());
        a.push("--".into());
        a
    };
    let (names, stats, others) = std::thread::scope(|s| {
        let stats = s.spawn(|| git::run(dir, args(&["diff", "--numstat", "-z", "-M"])));
        let others = s.spawn(|| {
            if head.is_none() {
                git::run(dir, ["ls-files", "-z", "--others", "--exclude-standard"]).unwrap_or_default()
            } else {
                Vec::new()
            }
        });
        let names = git::run(dir, args(&["diff", "--name-status", "-z", "-M"]));
        (names, stats.join().ok().and_then(|r| r.ok()).unwrap_or_default(), others.join().unwrap_or_default())
    });
    let mut changes = parse_name_status(&names?);
    let stats = parse_numstat(&stats);
    for change in &mut changes {
        if let Some(&(a, d)) = stats.get(&change.path) {
            change.additions = Some(a);
            change.deletions = Some(d);
        }
    }
    let tracked: HashSet<String> = changes.iter().map(|c| c.path.clone()).collect();
    let untracked: Vec<String> = crate::util::split_nul(&others).into_iter().filter(|p| !tracked.contains(p)).collect();
    // On another computer (#13) one command counts every new file's lines.
    let survey = crate::host::survey(dir, &untracked);
    let counts = git::counts_lines_of(untracked.len());
    for path in untracked {
        let mut change = FileChange::new(path.clone(), None, ChangeKind::Untracked);
        let lines = if crate::ssh::is_remote(dir) {
            survey.get(&path).and_then(|s| s.lines)
        } else {
            counts.then(|| git::line_count(&join_repo_path(dir, &path))).flatten()
        };
        if let Some(lines) = lines {
            change.additions = Some(lines);
            change.deletions = Some(0);
        }
        changes.push(change);
    }
    changes.sort_by(|a, b| natural_cmp(&a.path, &b.path));
    Ok(changes)
}

/// The lines of the old text that `lines` of the new text stand for (0-based, inclusive): unchanged lines one for
/// one, changed lines the lines they replaced. None when all of them are new.
/// `hunks` are in order, as `git diff -U0` gives them.
pub fn old_lines_for_new(lines: (usize, usize), hunks: &[Hunk], old_count: usize) -> Option<(usize, usize)> {
    let (lo, hi) = (lines.0 as isize, lines.1 as isize);
    let mut low = isize::MAX;
    let mut high = isize::MIN;
    // The first new line after the hunks so far, and how far its old line is from it.
    let mut cursor: isize = 0;
    let mut delta: isize = 0;
    let unchanged = |end: isize, cursor: isize, delta: isize, low: &mut isize, high: &mut isize| {
        let from = lo.max(cursor);
        let to = hi.min(end);
        if from <= to {
            *low = (*low).min(from + delta);
            *high = (*high).max(to + delta);
        }
    };
    for h in hunks {
        let (ls, lc, rs, rc) = (h.left_start as isize, h.left_count as isize, h.right_start as isize, h.right_count as isize);
        unchanged(rs - 1, cursor, delta, &mut low, &mut high);
        if rc > 0 && lc > 0 && rs <= hi && rs + rc > lo {
            low = low.min(ls);
            high = high.max(ls + lc - 1);
        }
        cursor = rs + rc;
        delta = ls + lc - cursor;
    }
    unchanged(hi, cursor, delta, &mut low, &mut high);
    let low = low.max(0);
    let high = high.min(old_count as isize - 1);
    (low <= high).then_some((low as usize, high as usize))
}

/// The line of the old text where `line` of the new text was (0-based): an unchanged line where it stood, a line of
/// a change where the change starts in the old text (where new lines went in, for lines only added).
/// `hunks` are in order, as `git diff -U0` gives them.
pub fn old_line_for_new(line: usize, hunks: &[Hunk], old_count: usize) -> usize {
    let last = old_count.saturating_sub(1) as isize;
    let line = line as isize;
    let mut delta: isize = 0;
    for h in hunks {
        let (ls, lc, rs, rc) = (h.left_start as isize, h.left_count as isize, h.right_start as isize, h.right_count as isize);
        if line < rs {
            break;
        }
        if line < rs + rc {
            return ls.min(last).max(0) as usize;
        }
        delta = ls + lc - (rs + rc);
    }
    (line + delta).min(last).max(0) as usize
}

/// Where `line` (0-based) of `new` was in `old`, by the diff the viewer shows; None when the two cannot be compared.
pub fn previous_line(line: usize, new: &[u8], old: &[u8], near: &Path) -> Option<usize> {
    let hunks = diff::compute_hunks(Some(old), Some(new), false, near)?;
    Some(old_line_for_new(line, &hunks, git::line_count_of(old)))
}

// MARK: - Commit graph

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Span {
    /// From the top edge of lane `from` into the commit's dot.
    IntoNode,
    /// Straight through the row in lane `from` (`to` is the same lane).
    Through,
    /// From the commit's dot down to the bottom edge of lane `to`.
    OutOfNode,
}

/// A line inside one row. Lanes are columns; `from` is at the top or the middle, `to` at the middle or the bottom.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct GraphSegment {
    pub span: Span,
    pub from: u16,
    pub to: u16,
    pub color: u32,
}

/// One row of the commit graph: the commit, the lane its dot sits in, and the lines that pass through the row.
///
/// Each row draws only its own slice of the lines, from its top edge to its bottom edge, so rows can be
/// rendered lazily and independently and still join up into continuous branches.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct GraphRow {
    pub commit: Commit,
    pub column: u16,
    pub color: u32,
    pub segments: Vec<GraphSegment>,
    /// Lanes this row touches, so the graph column can be sized to the widest row.
    pub width: u16,
}

/// The commits `keep` picks out of `commits` (listed children before parents), each with its parents replaced by its
/// nearest picked ancestors, so the graph of what a search finds still joins up (#78). Git does not do this for
/// `--grep` or `--author`. An ancestor older than `commits` reach is left out.
///
/// At most `limit` commits are returned; the flag says more were picked. Their parents may be picked commits past the
/// limit, whose lines then run off the bottom as they do past the last page.
pub fn graph_filtered(commits: &[Commit], limit: usize, keep: impl Fn(&Commit) -> bool) -> (Vec<Commit>, bool) {
    let picked: HashSet<&str> = commits.iter().filter(|c| keep(c)).map(|c| c.hash.as_str()).collect();
    // For each commit not picked, the picked ones nearest above it. Parents come after their children, so going from
    // the oldest up, a commit's parents are done before it.
    let mut nearest: HashMap<&str, Vec<String>> = HashMap::new();
    let ancestors = |parents: &[String], nearest: &HashMap<&str, Vec<String>>| {
        let mut found: Vec<String> = Vec::new();
        for parent in parents {
            let via: &[String] = if picked.contains(parent.as_str()) { std::slice::from_ref(parent) } else { nearest.get(parent.as_str()).map_or(&[], Vec::as_slice) };
            for hash in via {
                if !found.contains(hash) {
                    found.push(hash.clone());
                    // A merge of many lines would otherwise fan out without end.
                    if found.len() == 8 {
                        return found;
                    }
                }
            }
        }
        found
    };
    for commit in commits.iter().rev().filter(|c| !picked.contains(c.hash.as_str())) {
        let found = ancestors(&commit.parents, &nearest);
        if !found.is_empty() {
            nearest.insert(commit.hash.as_str(), found);
        }
    }
    let mut shown = Vec::new();
    for commit in commits.iter().filter(|c| picked.contains(c.hash.as_str())) {
        if shown.len() == limit {
            return (shown, true);
        }
        shown.push(Commit { parents: ancestors(&commit.parents, &nearest), ..commit.clone() });
    }
    (shown, false)
}

/// What the Git graph's search looks in for `commit` (#78): its message, author and address, lower-cased once.
pub fn search_text(commit: &Commit) -> String {
    format!("{}\n{}\n{}\n{}", commit.subject, commit.body, commit.author, commit.email).to_lowercase()
}

/// Whether the Git graph's search shows `commit` (#78): one `author` wrote (any, when None) whose `text`
/// (`search_text`) holds `needle` (lower-case), or whose hash starts with it.
pub fn graph_matches(commit: &Commit, text: &str, needle: &str, author: Option<&git::LogAuthor>) -> bool {
    if author.is_some_and(|a| !a.wrote(commit)) {
        return false;
    }
    needle.is_empty()
        || (needle.len() >= 4 && needle.chars().all(|c| c.is_ascii_hexdigit()) && commit.hash.starts_with(needle))
        || text.contains(needle)
}

/// Assigns lanes to commits listed children-before-parents (`git log --date-order` or `--topo-order`).
///
/// A lane holds the hash of the commit it is waiting for. A commit takes the lane that waits for it
/// (or a free one when nothing does: a branch tip), hands that lane on to its first parent, and opens
/// lanes for any further parents. Lanes that waited for the same commit merge into its dot: branches off
/// one commit each keep a lane down to it, whatever rows lie between.
/// Lanes are never compacted, so a line that passes a row stays in its column.
pub fn graph_layout(commits: Vec<Commit>) -> Vec<GraphRow> {
    let mut lanes: Vec<Option<String>> = Vec::new();
    let mut colors: Vec<u32> = Vec::new();
    let mut next_color = 0u32;
    let mut rows = Vec::with_capacity(commits.len());

    fn free_lane(lanes: &mut Vec<Option<String>>, colors: &mut Vec<u32>) -> usize {
        if let Some(index) = lanes.iter().position(Option::is_none) {
            return index;
        }
        lanes.push(None);
        colors.push(0);
        lanes.len() - 1
    }

    for commit in commits {
        let before_count = lanes.len();
        let column = match lanes.iter().position(|l| l.as_deref() == Some(commit.hash.as_str())) {
            Some(waiting) => waiting,
            None => {
                let c = free_lane(&mut lanes, &mut colors);
                colors[c] = next_color;
                next_color += 1;
                c
            }
        };
        let color = colors[column];

        let mut segments = Vec::new();
        for (lane, hash) in lanes.iter().enumerate().take(before_count) {
            let Some(hash) = hash else { continue };
            let span = if *hash == commit.hash { Span::IntoNode } else { Span::Through };
            let to = if span == Span::IntoNode { column } else { lane };
            segments.push(GraphSegment { span, from: lane as u16, to: to as u16, color: colors[lane] });
        }

        // Every lane that was waiting for this commit ends here; its own lane carries on to the first parent.
        for lane in lanes.iter_mut() {
            if lane.as_deref() == Some(commit.hash.as_str()) {
                *lane = None;
            }
        }

        if let Some(first) = commit.parents.first() {
            // Another lane may wait for this parent already: this one keeps its own all the same, so the line meets the
            // parent's dot where the branch forks, not beside whichever of its children was listed first.
            lanes[column] = Some(first.clone());
            colors[column] = color;
            segments.push(GraphSegment { span: Span::OutOfNode, from: column as u16, to: column as u16, color });
            for parent in commit.parents.iter().skip(1) {
                let lane = free_lane(&mut lanes, &mut colors);
                lanes[lane] = Some(parent.clone());
                colors[lane] = next_color;
                next_color += 1;
                segments.push(GraphSegment { span: Span::OutOfNode, from: column as u16, to: lane as u16, color: colors[lane] });
            }
        }

        while matches!(lanes.last(), Some(None)) {
            lanes.pop();
            colors.pop();
        }
        let width = before_count.max(lanes.len()).max(column + 1);
        rows.push(GraphRow { commit, column: column as u16, color, segments, width: width as u16 });
    }
    rows
}

// MARK: - Labels on commits

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum RefLabelKind {
    Head,
    Local,
    Remote,
    Tag,
    Other,
}

/// A label on a commit: a branch or tag that points at it, from `git log --decorate=full --format=%D`.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct RefLabel {
    /// The full ref it stands for (refs/heads/x, refs/remotes/origin/x, refs/tags/v1), or "HEAD" when detached.
    pub r#ref: String,
    /// What it shows: x, origin/x, v1.
    pub name: String,
    pub kind: RefLabelKind,
    /// Remotes whose branch of the same name is at the same commit: shown with the local one, "main │ origin" (#36).
    pub remotes: Vec<String>,
}

impl RefLabel {
    fn new(r: &str, kind: RefLabelKind) -> Self {
        let name = ["refs/heads/", "refs/remotes/", "refs/tags/"].iter().find_map(|p| r.strip_prefix(p)).unwrap_or(r);
        RefLabel { r#ref: r.to_string(), name: name.to_string(), kind, remotes: Vec::new() }
    }

    /// The labels for a commit's decorations: local branches first, then tags, then remote branches, so that when not
    /// all fit a branch shows rather than its copy on the remote. A remote branch at the same commit as the local one of
    /// the same name joins its label, and a remote's HEAD (which only says which branch is the remote's default) is left
    /// out.
    pub fn labels(decorations: &[String]) -> Vec<RefLabel> {
        let parsed: Vec<RefLabel> = decorations
            .iter()
            .filter_map(|d| {
                Some(if d == "HEAD" {
                    RefLabel::new("HEAD", RefLabelKind::Head)
                } else if let Some(r) = d.strip_prefix("HEAD -> ") {
                    RefLabel::new(r, RefLabelKind::Head)
                } else if let Some(r) = d.strip_prefix("tag: ") {
                    RefLabel::new(r, RefLabelKind::Tag)
                } else if d.starts_with("refs/remotes/") {
                    if d.ends_with("/HEAD") {
                        return None;
                    }
                    RefLabel::new(d, RefLabelKind::Remote)
                } else {
                    RefLabel::new(d, if d.starts_with("refs/heads/") { RefLabelKind::Local } else { RefLabelKind::Other })
                })
            })
            .collect();
        let mut labels: Vec<RefLabel> = parsed.iter().filter(|l| l.kind != RefLabelKind::Remote).cloned().collect();
        for label in parsed.into_iter().filter(|l| l.kind == RefLabelKind::Remote) {
            let local = label.name.split_once('/').and_then(|(remote, branch)| {
                let i = labels.iter().position(|l| matches!(l.kind, RefLabelKind::Local | RefLabelKind::Head) && l.name == branch)?;
                Some((i, remote.to_string()))
            });
            match local {
                Some((i, remote)) => labels[i].remotes.push(remote),
                None => labels.push(label),
            }
        }
        // A stable sort keeps the order within each rank.
        labels.sort_by_key(|l| match l.kind {
            RefLabelKind::Head | RefLabelKind::Local | RefLabelKind::Other => 0,
            RefLabelKind::Tag => 1,
            RefLabelKind::Remote => 2,
        });
        labels
    }
}

// MARK: - Branches and tags

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum RefKind {
    Local,
    Remote,
    Tag,
}

/// A branch or tag, as `git for-each-ref` reports it.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct GitRef {
    /// Full: refs/heads/main.
    pub name: String,
    /// main, origin/main, v1.0.
    pub short_name: String,
    pub kind: RefKind,
    /// The commit it points at (peeled, for annotated tags).
    pub target: String,
    pub upstream: Option<String>,
    pub ahead: usize,
    pub behind: usize,
    /// The upstream branch no longer exists.
    pub upstream_gone: bool,
    pub is_head: bool,
    /// Seconds since 1970.
    pub date: i64,
}

const REF_FORMAT: &str = "%(refname)%1f%(refname:short)%1f%(objectname)%1f%(*objectname)%1f%(upstream:short)%1f%(upstream:track,nobracket)%1f%(HEAD)%1f%(committerdate:unix)%1f%(symref)%1e";

pub fn refs(dir: &Path) -> git::Result<Vec<GitRef>> {
    let data = git::run(
        dir,
        [
            "for-each-ref".to_string(),
            "--sort=-committerdate".into(),
            format!("--format={REF_FORMAT}"),
            "refs/heads".into(),
            "refs/remotes".into(),
            "refs/tags".into(),
        ],
    )?;
    Ok(parse_refs(&data))
}

/// Local branch names checked out most recently, newest first, from HEAD's reflog.
pub fn recent_branches(dir: &Path) -> Vec<String> {
    let Ok(data) = git::run(dir, ["reflog", "show", "HEAD", "-n", "200", "--format=%gs"]) else {
        return Vec::new();
    };
    parse_recent_checkouts(&data)
}

/// Parses `checkout: moving from <from> to <to>` lines into deduplicated branch names, newest first.
pub fn parse_recent_checkouts(data: &[u8]) -> Vec<String> {
    const PREFIX: &str = "checkout: moving from ";
    let mut seen = HashSet::new();
    let mut names = Vec::new();
    for raw in String::from_utf8_lossy(data).lines() {
        let line = raw.trim();
        let Some(rest) = line.strip_prefix(PREFIX) else { continue };
        let Some((_, to)) = rest.rsplit_once(" to ") else { continue };
        let target = to.trim().strip_prefix("refs/heads/").unwrap_or(to.trim());
        if !target.is_empty() && seen.insert(target.to_string()) {
            names.push(target.to_string());
        }
    }
    names
}

pub fn parse_refs(data: &[u8]) -> Vec<GitRef> {
    let mut refs = Vec::new();
    for record in data.split(|&b| b == 0x1e).filter(|r| !r.is_empty()) {
        let fields: Vec<String> =
            record.split(|&b| b == 0x1f).map(|f| String::from_utf8_lossy(f).trim().to_string()).collect();
        if fields.len() < 9 || fields[0].is_empty() {
            continue;
        }
        // origin/HEAD and the like only point at another ref.
        if !fields[8].is_empty() {
            continue;
        }
        let kind = if fields[0].starts_with("refs/heads/") {
            RefKind::Local
        } else if fields[0].starts_with("refs/remotes/") {
            RefKind::Remote
        } else if fields[0].starts_with("refs/tags/") {
            RefKind::Tag
        } else {
            continue;
        };
        let mut r = GitRef {
            name: fields[0].clone(),
            short_name: fields[1].clone(),
            kind,
            target: if fields[3].is_empty() { fields[2].clone() } else { fields[3].clone() },
            upstream: (!fields[4].is_empty()).then(|| fields[4].clone()),
            ahead: 0,
            behind: 0,
            upstream_gone: false,
            is_head: fields[6] == "*",
            date: fields[7].parse().unwrap_or(0),
        };
        // "ahead 2, behind 1", "ahead 3", "gone"
        for piece in fields[5].split(',') {
            let words: Vec<&str> = piece.split_whitespace().collect();
            if words.first() == Some(&"gone") {
                r.upstream_gone = true;
            }
            if words.len() == 2 {
                if let Ok(count) = words[1].parse() {
                    match words[0] {
                        "ahead" => r.ahead = count,
                        "behind" => r.behind = count,
                        _ => {}
                    }
                }
            }
        }
        refs.push(r);
    }
    refs
}

/// One file of several commits picked together in the Log (#72), and the two revisions its diff is between.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct CombinedFile {
    pub change: FileChange,
    /// After the newest of the picked commits that changed it.
    pub after: String,
    /// Before the oldest of them that changed it: that commit's first parent (None for the first commit of all).
    pub before: Option<String>,
}

/// What several commits picked in the Log changed together (#72); `picked` newest first, as the Log lists them.
///
/// Commits that follow one another, each the first parent of the one above it, are one stretch of history: their
/// changes are what differs across it, as `git diff <oldest>^ <newest>` has them. Commits picked here and there are
/// put together file by file, as the JetBrains IDEs put them: only the files they changed, each from before the first
/// of them that changed it to after the last.
pub fn combined_files(picked: &[Commit], dir: &Path) -> git::Result<Vec<CombinedFile>> {
    let (Some(newest), Some(oldest)) = (picked.first(), picked.last()) else { return Ok(Vec::new()) };
    if picked.windows(2).all(|w| w[0].parents.first() == Some(&w[1].hash)) {
        let before = oldest.parents.first().cloned();
        let changes = compare_files(before.as_deref().unwrap_or(git::EMPTY_TREE), Some(&newest.hash), dir)?;
        return Ok(changes.into_iter().map(|change| CombinedFile { change, after: newest.hash.clone(), before: before.clone() }).collect());
    }
    // Each file they changed, oldest commit first, followed through its renames: the name it had before the first of
    // them and the one after the last, and the two revisions.
    struct Span {
        first: String,
        last: String,
        before: Option<String>,
        after: String,
    }
    let mut spans: Vec<Span> = Vec::new();
    for commit in picked.iter().rev() {
        for change in git::commit_files(commit, dir)? {
            let was = change.old_path.clone().unwrap_or_else(|| change.path.clone());
            match spans.iter_mut().find(|s| s.last == was) {
                Some(span) => {
                    span.last = change.path;
                    span.after = commit.hash.clone();
                }
                None => spans.push(Span { first: was, last: change.path, before: commit.parents.first().cloned(), after: commit.hash.clone() }),
            }
        }
    }
    // Then what git sees between the two revisions of each, one command for the files that share them. A file changed
    // and changed back is not listed, as git sees no difference.
    struct Pair {
        before: Option<String>,
        after: String,
        names: Vec<Vec<String>>,
    }
    let mut pairs: Vec<Pair> = Vec::new();
    for span in spans {
        let names = if span.first == span.last { vec![span.first] } else { vec![span.first, span.last] };
        match pairs.iter_mut().find(|p| p.before == span.before && p.after == span.after) {
            Some(pair) => pair.names.push(names),
            None => pairs.push(Pair { before: span.before, after: span.after, names: vec![names] }),
        }
    }
    let mut files = Vec::new();
    let mut seen = HashSet::new();
    for Pair { before, after, names } in pairs {
        for change in files_between(before.as_deref().unwrap_or(git::EMPTY_TREE), &after, &names, dir)? {
            if seen.insert(change.path.clone()) {
                files.push(CombinedFile { change, after: after.clone(), before: before.clone() });
            }
        }
    }
    files.sort_by(|a, b| a.change.path.cmp(&b.change.path));
    Ok(files)
}

/// What differs between `base` and `head` in the files named (each by its names on the two sides) and no others.
fn files_between(base: &str, head: &str, files: &[Vec<String>], dir: &Path) -> git::Result<Vec<FileChange>> {
    let mut found = Vec::new();
    // A few hundred names to a command, so that a command line stays short enough for Windows; a renamed file's two
    // names go in the same one, for git to see the rename.
    for batch in files.chunks(200) {
        let args = |what: &str| -> Vec<String> {
            let mut a: Vec<String> = ["--literal-pathspecs", "diff", what, "-z", "-M", base, head, "--"].iter().map(|s| s.to_string()).collect();
            a.extend(batch.iter().flatten().cloned());
            a
        };
        let mut changes = parse_name_status(&git::run(dir, args("--name-status"))?);
        let stats = parse_numstat(&git::run(dir, args("--numstat")).unwrap_or_default());
        for change in &mut changes {
            if let Some(&(a, d)) = stats.get(&change.path) {
                change.additions = Some(a);
                change.deletions = Some(d);
            }
        }
        found.extend(changes);
    }
    Ok(found)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn c(hash: &str, parents: &[&str]) -> Commit {
        Commit {
            hash: hash.into(),
            parents: parents.iter().map(|p| p.to_string()).collect(),
            author: String::new(),
            email: String::new(),
            date: 0,
            refs: Vec::new(),
            subject: String::new(),
            body: String::new(),
        }
    }

    #[test]
    fn parses_porcelain_blame() {
        let h1 = "a".repeat(40);
        let data = format!(
            "{h1} 1 1 2\nauthor Ann\nauthor-mail <ann@x>\nauthor-time 100\nsummary First\nfilename f\n\tline one\n\
             {h1} 2 2\n\tline two\n{UNCOMMITTED_HASH} 3 3 1\nauthor Not Committed Yet\n\tline three\n"
        );
        let b = parse_blame(data.as_bytes());
        assert_eq!(b.entries.len(), 1);
        assert_eq!(b.entries[0].author, "Ann");
        assert_eq!(b.entries[0].email, "ann@x");
        assert_eq!(b.entries[0].date, 100);
        assert_eq!(b.lines, vec![Some(0), Some(0), None]);
    }

    #[test]
    fn graph_lanes_for_a_merge() {
        // M merges B into A; both come from R.
        let rows = graph_layout(vec![c("M", &["A", "B"]), c("A", &["R"]), c("B", &["R"]), c("R", &[])]);
        assert_eq!(rows[0].column, 0);
        assert_eq!(rows[1].column, 0);
        assert_eq!(rows[2].column, 1);
        assert_eq!(rows[3].column, 0);
        // B's line keeps its lane down to R, where both end.
        assert!(rows[2].segments.iter().any(|s| s.span == Span::OutOfNode && s.from == 1 && s.to == 1));
        let ends: Vec<u16> = rows[3].segments.iter().filter(|s| s.span == Span::IntoNode).map(|s| s.from).collect();
        assert_eq!(ends, [0, 1]);
        assert_eq!(rows[0].width, 2);
    }

    /// The same commits as in the Mac's test: t and b fork from main, o from older.
    #[test]
    fn a_branch_keeps_its_lane_down_to_the_commit_it_forks_from() {
        let rows = graph_layout(vec![
            c("t", &["main"]),
            c("b2", &["b1"]),
            c("b1", &["main"]),
            c("o2", &["o1"]),
            c("o1", &["older"]),
            c("main", &["older"]),
            c("older", &[]),
        ]);
        assert_eq!(rows.iter().map(|r| r.column).collect::<Vec<_>>(), [0, 1, 1, 2, 2, 0, 0]);
        // Lane 0 waits for main already when b1 is listed: bending into it there would draw b as forking above o2.
        let b = rows[1].color;
        assert!(rows[2].segments.iter().any(|s| s.span == Span::OutOfNode && s.from == 1 && s.to == 1 && s.color == b));
        for row in &rows[3..5] {
            assert!(row.segments.iter().any(|s| s.span == Span::Through && s.from == 1 && s.color == b));
        }
        let ends = |row: &GraphRow| row.segments.iter().filter(|s| s.span == Span::IntoNode).map(|s| s.from).collect::<Vec<_>>();
        assert_eq!(ends(&rows[5]), [0, 1]);
        assert_eq!(ends(&rows[6]), [0, 2]);
    }

    #[test]
    fn parses_refs() {
        let data = b"refs/heads/main\x1fmain\x1fabc\x1f\x1forigin/main\x1fahead 2, behind 1\x1f*\x1f100\x1f\x1e\n\
refs/remotes/origin/HEAD\x1forigin\x1fabc\x1f\x1f\x1f\x1f \x1f100\x1frefs/remotes/origin/main\x1e\n\
refs/tags/v1\x1fv1\x1ftagobj\x1fpeeled\x1f\x1f\x1f \x1f50\x1f\x1e";
        let refs = parse_refs(data);
        assert_eq!(refs.len(), 2);
        assert_eq!((refs[0].ahead, refs[0].behind, refs[0].is_head), (2, 1, true));
        assert_eq!(refs[1].kind, RefKind::Tag);
        assert_eq!(refs[1].target, "peeled");
    }

    #[test]
    fn maps_new_lines_to_old() {
        // old: a b c d ; new: a X c d e  (b → X, e added)
        let hunks = vec![Hunk::lines(1, 1, 1, 1), Hunk::lines(4, 0, 4, 1)];
        assert_eq!(old_lines_for_new((0, 2), &hunks, 4), Some((0, 2)));
        assert_eq!(old_lines_for_new((4, 4), &hunks, 4), None);
        assert_eq!(old_lines_for_new((3, 4), &hunks, 4), Some((3, 3)));
    }

    #[test]
    fn parses_file_history_paths() {
        let h = "b".repeat(40);
        let data = format!("\x1e{h}\x1f\x1fA\x1fa@x\x1f1\x1f\x1fRename\0\nnew/name.kt\0");
        let (commits, paths) = parse_file_history(data.as_bytes());
        assert_eq!(commits.len(), 1);
        assert_eq!(paths.get(&h).map(String::as_str), Some("new/name.kt"));
    }

    fn describe(labels: &[RefLabel]) -> Vec<String> {
        labels
            .iter()
            .map(|l| format!("{} ({:?})", std::iter::once(l.name.as_str()).chain(l.remotes.iter().map(String::as_str)).collect::<Vec<_>>().join(" | "), l.kind))
            .collect()
    }

    fn strings(list: &[&str]) -> Vec<String> {
        list.iter().map(|s| s.to_string()).collect()
    }

    #[test]
    fn a_local_branch_and_its_copy_on_the_remote_make_one_label() {
        let labels = RefLabel::labels(&strings(&[
            "HEAD -> refs/heads/main",
            "refs/remotes/origin/main",
            "refs/remotes/origin/HEAD",
            "tag: refs/tags/v1.0",
            "refs/remotes/origin/feature/cart",
            "refs/heads/feature/cart",
            "refs/remotes/upstream/main",
        ]));
        assert_eq!(describe(&labels), ["main | origin | upstream (Head)", "feature/cart | origin (Local)", "v1.0 (Tag)"]);
        assert_eq!(labels[0].r#ref, "refs/heads/main");
        assert_eq!(labels[2].r#ref, "refs/tags/v1.0");
    }

    #[test]
    fn a_remote_branch_without_its_local_one_keeps_its_own_label() {
        let labels = RefLabel::labels(&strings(&["refs/remotes/origin/fix", "refs/heads/other", "HEAD"]));
        assert_eq!(describe(&labels), ["other (Local)", "HEAD (Head)", "origin/fix (Remote)"]);
        assert_eq!(labels[2].r#ref, "refs/remotes/origin/fix");
        // A tag of the same name is not a branch: the remote branch stays apart.
        assert_eq!(describe(&RefLabel::labels(&strings(&["tag: refs/tags/fix", "refs/remotes/origin/fix"]))), ["fix (Tag)", "origin/fix (Remote)"]);
    }

    /// Several commits picked together (#72): a stretch of history as one difference, commits picked here and there
    /// file by file and without the commits between them.
    #[test]
    fn commits_picked_together_show_what_they_changed_between_them() {
        let root = std::env::temp_dir().join(format!("diffcode-combined-{}", crate::diff::unique_name()));
        std::fs::create_dir_all(&root).unwrap();
        let sh = |args: &[&str]| {
            let out = std::process::Command::new("git").args(args).current_dir(&root).output().unwrap();
            assert!(out.status.success(), "git {args:?}: {}", String::from_utf8_lossy(&out.stderr));
        };
        let write = |name: &str, text: &str| std::fs::write(root.join(name), text).unwrap();
        for args in [
            &["init", "-q", "-b", "main"][..],
            &["config", "user.name", "Test Author"],
            &["config", "user.email", "test@example.com"],
            &["config", "commit.gpgsign", "false"],
            &["config", "core.autocrlf", "false"],
        ] {
            sh(args);
        }
        let mut hashes = Vec::new();
        let mut save = |message: &str| {
            sh(&["add", "-A"]);
            sh(&["commit", "-q", "-m", message]);
            hashes.push(commit("HEAD", &root).unwrap());
        };
        write("a.txt", "1\n");
        write("b.txt", "one\ntwo\nthree\nfour\nfive\n");
        save("c1");
        write("a.txt", "1\n2\n");
        save("c2");
        write("b.txt", "one\ntwo\nthree\nfour\nfive\nsix\n");
        save("c3");
        write("a.txt", "1\n2\n3\n");
        std::fs::rename(root.join("b.txt"), root.join("c.txt")).unwrap();
        save("c4");
        write("d.txt", "d\n");
        save("c5");
        std::fs::remove_file(root.join("d.txt")).unwrap();
        save("c6");
        let [c1, c2, c3, c4, c5, c6] = <[Commit; 6]>::try_from(hashes).unwrap();
        type Row = (String, Option<String>, ChangeKind, Option<usize>, String, Option<String>);
        let show = |picked: &[&Commit]| -> Vec<Row> {
            let picked: Vec<Commit> = picked.iter().map(|c| (*c).clone()).collect();
            combined_files(&picked, &root)
                .unwrap()
                .into_iter()
                .map(|f| (f.change.path, f.change.old_path, f.change.kind, f.change.additions, f.after, f.before))
                .collect()
        };
        // c4 and c3 follow one another: what differs from c2 to c4, c3's line in b.txt included.
        assert_eq!(
            show(&[&c4, &c3]),
            vec![
                ("a.txt".into(), None, ChangeKind::Modified, Some(1), c4.hash.clone(), Some(c2.hash.clone())),
                ("c.txt".into(), Some("b.txt".into()), ChangeKind::Renamed, Some(1), c4.hash.clone(), Some(c2.hash.clone())),
            ]
        );
        // c4 and c2 do not: a.txt from before c2 to after c4, b.txt only as c4 renamed it, without c3's line.
        assert_eq!(
            show(&[&c4, &c2]),
            vec![
                ("a.txt".into(), None, ChangeKind::Modified, Some(2), c4.hash.clone(), Some(c1.hash.clone())),
                ("c.txt".into(), Some("b.txt".into()), ChangeKind::Renamed, Some(0), c4.hash.clone(), Some(c3.hash.clone())),
            ]
        );
        // A file added and removed again by the commits picked is no change at all.
        assert_eq!(show(&[&c6, &c5]), vec![]);
        // Picked apart from the one that added it, its removal is one.
        assert_eq!(
            show(&[&c6, &c2]),
            vec![
                ("a.txt".into(), None, ChangeKind::Modified, Some(1), c2.hash.clone(), Some(c1.hash.clone())),
                ("d.txt".into(), None, ChangeKind::Deleted, Some(0), c6.hash.clone(), Some(c5.hash.clone())),
            ]
        );
        // The first commit of all has nothing before it.
        assert_eq!(show(&[&c2, &c1])[0].5, None);
        let _ = std::fs::remove_dir_all(&root);
    }

    #[test]
    fn a_search_joins_what_it_finds_through_what_it_leaves_out() {
        // m is a merge of b2 into a2; the search finds m, a1 and b1.
        let commits = [c("m", &["a2", "b2"]), c("a2", &["a1"]), c("b2", &["b1"]), c("a1", &["base"]), c("b1", &["base"]), c("base", &[])];
        let keep = ["m", "a1", "b1"];
        let (found, truncated) = graph_filtered(&commits, 100, |c| keep.contains(&c.hash.as_str()));
        assert!(!truncated);
        assert_eq!(found.iter().map(|c| c.hash.as_str()).collect::<Vec<_>>(), ["m", "a1", "b1"]);
        // The merge's lines lead to the nearest commits found on each side; nothing found below them.
        assert_eq!(found[0].parents, ["a1", "b1"]);
        assert!(found[1].parents.is_empty() && found[2].parents.is_empty());
        assert_eq!(graph_layout(found).iter().map(|r| r.column).collect::<Vec<_>>(), [0, 0, 1]);
        // Both sides of a merge leading to one commit join into one line.
        let commits = [c("m", &["a", "b"]), c("a", &["base"]), c("b", &["base"]), c("base", &[])];
        let (found, _) = graph_filtered(&commits, 100, |c| c.hash == "m" || c.hash == "base");
        assert_eq!(found[0].parents, ["base"]);
    }

    #[test]
    fn a_search_stops_at_the_limit_and_leaves_out_what_is_older_than_it_read() {
        let commits = [c("d", &["c"]), c("c", &["b"]), c("b", &["a"]), c("a", &[])];
        let (found, truncated) = graph_filtered(&commits, 2, |_| true);
        assert!(truncated);
        assert_eq!(found.iter().map(|c| c.hash.as_str()).collect::<Vec<_>>(), ["d", "c"]);
        // The last one shown still leads on, past the limit, as the last page of the graph does.
        assert_eq!(found[1].parents, ["b"]);
        let (found, _) = graph_filtered(&[c("b", &["a"]), c("a", &["older"])], 10, |c| c.hash == "b");
        assert!(found[0].parents.is_empty());
    }

    #[test]
    fn the_graph_search_looks_in_messages_authors_and_hashes() {
        let fix = Commit {
            subject: "Fix rounding".into(),
            body: "The total was off by a cent in the checkout.".into(),
            author: "Ada Lovelace".into(),
            email: "ada@example.com".into(),
            ..c("0123abcd", &[])
        };
        let text = search_text(&fix);
        let found = |needle: &str, author: Option<&git::LogAuthor>| graph_matches(&fix, &text, &needle.to_lowercase(), author);
        assert!(found("CHECKOUT", None) && found("lovelace", None) && found("ada@example", None) && found("0123a", None));
        assert!(!found("cart", None) && !found("123a", None));
        let ada = git::LogAuthor { name: "Ada Lovelace".into(), email: "ADA@example.com".into(), commits: 0 };
        let test = git::LogAuthor { name: "Test Author".into(), email: String::new(), commits: 0 };
        assert!(found("", Some(&ada)) && found("cent", Some(&ada)));
        assert!(!found("", Some(&test)));
    }

    /// The Annotate column's menu (#119): each line's place in its commit, the file's path there, and the commit
    /// before it with the file's path in that one.
    #[test]
    fn blame_keeps_each_lines_place_in_its_commit_and_the_commit_before() {
        let (a, b) = ("a".repeat(40), "b".repeat(40));
        let data = format!(
            "{a} 1 1 2\nauthor Ana Lima\nauthor-time 100\nsummary first\nboundary\nfilename old/Cart.kt\n\tone\n\
             {a} 2 2\n\ttwo\n\
             {b} 2 3 1\nauthor Bo Chen\nauthor-time 200\nsummary second\nprevious {a} \"old/Q\\\"uote\\tTab.kt\"\nfilename src/Cart.kt\n\tTHREE\n\
             {UNCOMMITTED_HASH} 4 4 1\nauthor Not Committed Yet\nfilename src/Cart.kt\n\tfour\n\
             {a} 7 5 1\nprevious {b} elsewhere.kt\nfilename elsewhere.kt\n\tfive\n"
        );
        let blame = parse_blame(data.as_bytes());
        assert_eq!(blame.lines, vec![Some(0), Some(0), Some(1), None, Some(0)]);
        assert_eq!(blame.origins, vec![Some(0), Some(1), Some(1), None, Some(6)], "the line in its commit, 0-based");
        assert_eq!(blame.entries[0].path, "old/Cart.kt", "a commit's file named again later keeps its first name");
        assert_eq!(blame.entries[0].previous, None, "the commit that added the file has nothing before it");
        assert_eq!(blame.entries[1].path, "src/Cart.kt");
        assert_eq!(blame.entries[1].previous, Some((a.clone(), "old/Q\"uote\tTab.kt".to_string())), "quoted paths are read back");

        let annotations = crate::annotations::LineAnnotations::from_blame(&blame, 6);
        assert_eq!(annotations.origin_at_line(2), Some(1));
        assert_eq!(annotations.origin_at_line(3), None, "not committed");
        assert_eq!(annotations.origin_at_line(5), None, "past the blame");
        assert_eq!(annotations.entries[1].previous.as_ref().map(|p| p.0.as_str()), Some(a.as_str()));
    }

    #[test]
    fn quoted_paths_are_unquoted() {
        assert_eq!(unquote_path("src/Cart.kt"), "src/Cart.kt");
        assert_eq!(unquote_path("\"a\\\\b\\\"c\""), "a\\b\"c");
        assert_eq!(unquote_path("\"tab\\there\\nnew\""), "tab\there\nnew");
        assert_eq!(unquote_path("\"\\344\\275\\240.kt\""), "你.kt", "octal bytes, as git writes them with quotePath on");
        assert_eq!(unquote_path("\"购物车.kt\""), "购物车.kt");
        assert_eq!(unquote_path("\""), "\"");
    }

    #[test]
    fn a_line_is_found_again_in_the_commit_before() {
        // Unchanged lines keep their place; below lines put in, they move up.
        assert_eq!(old_line_for_new(3, &[], 10), 3);
        let inserted = [Hunk::lines(2, 0, 2, 3)];
        assert_eq!(old_line_for_new(1, &inserted, 10), 1);
        assert_eq!(old_line_for_new(6, &inserted, 10), 3);
        // A line only added: where it went in.
        assert_eq!(old_line_for_new(3, &inserted, 10), 2);
        // A changed line: where its change starts.
        let modified = [Hunk::lines(3, 2, 3, 4)];
        assert_eq!(old_line_for_new(3, &modified, 10), 3);
        assert_eq!(old_line_for_new(6, &modified, 10), 3);
        assert_eq!(old_line_for_new(7, &modified, 10), 5);
        // Below lines taken out.
        assert_eq!(old_line_for_new(1, &[Hunk::lines(1, 3, 1, 0)], 10), 4);
        // Never past the old text.
        assert_eq!(old_line_for_new(5, &[Hunk::lines(4, 0, 4, 2)], 4), 3);
        assert_eq!(old_line_for_new(9, &[], 4), 3);
        assert_eq!(old_line_for_new(0, &[], 0), 0);
    }

    /// Against a real repository: the blame follows the file back through a rename, and a line of a commit is found
    /// in the commit before by the diff the viewer shows.
    #[test]
    fn blame_follows_the_file_back_through_its_rename() {
        let root = std::env::temp_dir().join(format!("diffcode-annotation-menu-{}", crate::diff::unique_name()));
        std::fs::create_dir_all(root.join("old")).unwrap();
        let sh = |args: &[&str]| {
            let out = std::process::Command::new("git").args(args).current_dir(&root).output().unwrap();
            assert!(out.status.success(), "git {args:?}: {}", String::from_utf8_lossy(&out.stderr));
        };
        let write = |name: &str, text: &str| std::fs::write(root.join(name), text).unwrap();
        for args in [
            &["init", "-q", "-b", "main"][..],
            &["config", "user.name", "Test Author"],
            &["config", "user.email", "test@example.com"],
            &["config", "commit.gpgsign", "false"],
            &["config", "core.autocrlf", "false"],
        ] {
            sh(args);
        }
        write("old/Cart.kt", "one\ntwo\nthree\nfour\n");
        sh(&["add", "-A"]);
        sh(&["commit", "-q", "-m", "Add the cart"]);
        write("old/Cart.kt", "one\nnew\ntwo\nTHREE\nfour\n");
        sh(&["commit", "-q", "-am", "Change the cart"]);
        std::fs::create_dir_all(root.join("src")).unwrap();
        sh(&["mv", "old/Cart.kt", "src/Cart.kt"]);
        sh(&["commit", "-q", "-m", "Move the cart"]);
        write("src/Cart.kt", "one\nnew\ntwo\nTHREE\nFOUR\n");
        sh(&["commit", "-q", "-am", "Shout four"]);
        let hash = |rev: &str| commit(rev, &root).unwrap().hash;
        let (add, change, moved, four) = (hash("HEAD~3"), hash("HEAD~2"), hash("HEAD~1"), hash("HEAD"));

        let blame = blame("src/Cart.kt", None, &root).unwrap();
        let hashes: Vec<&str> = blame.lines.iter().map(|l| blame.entries[l.unwrap() as usize].hash.as_str()).collect();
        assert_eq!(hashes, [add.as_str(), change.as_str(), add.as_str(), change.as_str(), four.as_str()]);
        assert_eq!(blame.origins, vec![Some(0), Some(1), Some(1), Some(3), Some(4)]);
        let changed = &blame.entries[blame.lines[3].unwrap() as usize];
        assert_eq!(changed.path, "old/Cart.kt", "named as that commit had it");
        assert_eq!(changed.previous, Some((add.clone(), "old/Cart.kt".to_string())));
        let shouted = &blame.entries[blame.lines[4].unwrap() as usize];
        assert_eq!(shouted.previous, Some((moved.clone(), "src/Cart.kt".to_string())));
        assert_eq!(blame.entries[blame.lines[0].unwrap() as usize].previous, None);

        let new = git::blob(&change, "old/Cart.kt", &root).unwrap();
        let old = git::blob(&add, "old/Cart.kt", &root).unwrap();
        assert_eq!(previous_line(3, &new, &old, &root), Some(2), "\"THREE\" where \"three\" was");
        assert_eq!(previous_line(1, &new, &old, &root), Some(1), "a line only added goes where it went in");
        assert_eq!(previous_line(4, &new, &old, &root), Some(3));
        let _ = std::fs::remove_dir_all(&root);
    }

    #[test]
    fn parse_recent_checkouts_deduplicates_and_ignores_non_checkouts() {
        let log = b"commit: add recent branches\ncheckout: moving from develop to main\ncheckout: moving from feature/team/alpha to develop\ncheckout: moving from master to refs/heads/feature/team/alpha\ncheckout: moving from dev to main\nmerge feature/x: Fast-forward\ncheckout: moving from main to 1a2b3c4d\n";
        assert_eq!(parse_recent_checkouts(log), vec!["main", "develop", "feature/team/alpha", "1a2b3c4d"]);
    }

    /// Work in `Sources` and `Docs`, a file moved out of `Sources`, a branch of its own, and a folder named like the
    /// start of `Sources`.
    fn folder_repository(root: &Path) {
        let git = |args: &[&str]| {
            assert!(std::process::Command::new("git").args(args).current_dir(root).status().unwrap().success(), "git {args:?}");
        };
        let write = |path: &str, text: &str| {
            let full = root.join(path);
            std::fs::create_dir_all(full.parent().unwrap()).unwrap();
            std::fs::write(full, text).unwrap();
        };
        let commit = |message: &str| {
            git(&["add", "-A"]);
            git(&["commit", "-q", "-m", message]);
        };
        for args in [&["init", "-q", "-b", "main"][..], &["config", "user.name", "Test Author"], &["config", "user.email", "test@example.com"],
                     &["config", "commit.gpgsign", "false"], &["config", "core.autocrlf", "false"]] {
            git(args);
        }
        write("Sources/Orbit.swift", "let speed = 1\n");
        write("Docs/Guide.md", "# Guide\n");
        commit("Start the orbit");
        write("Docs/Guide.md", "# Guide\n\nHow to launch.\n");
        commit("Write the guide");
        write("Sources/Orbit.swift", "let speed = 2\n");
        write("Docs/Guide.md", "# Guide\n\nHow to launch, faster.\n");
        commit("Speed up the orbit");
        std::fs::create_dir_all(root.join("Tools")).unwrap();
        git(&["mv", "Sources/Orbit.swift", "Tools/Orbit.swift"]);
        commit("Move the orbit into Tools");
        write("SourcesExtra/Note.md", "note\n");
        commit("Add a note");
        git(&["checkout", "-q", "-b", "side"]);
        write("Sources/Moon.swift", "let phase = 0\n");
        commit("Add the moon");
        git(&["checkout", "-q", "main"]);
    }

    #[test]
    fn a_folders_history_lists_the_commits_that_changed_anything_under_it() {
        let dir = tempfile::tempdir().unwrap();
        folder_repository(dir.path());
        let subjects = |commits: Vec<Commit>| commits.into_iter().map(|c| c.subject).collect::<Vec<_>>();
        let history = |skip, limit, query: &str, scope: &[String]| folder_history("Sources", dir.path(), skip, limit, query, scope).unwrap();
        assert_eq!(subjects(history(0, 50, "", &[])), ["Move the orbit into Tools", "Speed up the orbit", "Start the orbit"]);
        // Searched, paged, and over every branch, as a file's history is.
        assert_eq!(subjects(history(0, 50, "SPEED", &[])), ["Speed up the orbit"]);
        assert_eq!(subjects(history(1, 1, "", &[])), ["Speed up the orbit"]);
        let mut all = subjects(history(0, 50, "", &crate::git::all_branches_scope()));
        all.sort();
        assert_eq!(all, ["Add the moon", "Move the orbit into Tools", "Speed up the orbit", "Start the orbit"]);
    }

    /// What tools, stashes and notes keep under refs of their own is on no branch (#230); what was committed on no branch
    /// in this work tree or another is listed all the same.
    #[test]
    fn all_branches_are_branches_tags_and_every_head() {
        let (dir, other, empty) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
        folder_repository(dir.path());
        let git = |at: &Path, args: &[&str]| {
            let out = std::process::Command::new("git").args(args).current_dir(at).output().unwrap();
            assert!(out.status.success(), "git {args:?}: {}", String::from_utf8_lossy(&out.stderr));
        };
        let here = dir.path();
        for name in ["refs/remotes/origin/topic", "refs/tags/v1", "refs/orca/checkpoints/demo/turn-1"] {
            git(here, &["checkout", "-q", "--detach", "main"]);
            git(here, &["commit", "-q", "--allow-empty", "-m", name]);
            git(here, &["update-ref", name, "HEAD"]);
        }
        git(here, &["checkout", "-q", "--detach", "main"]);
        git(here, &["commit", "-q", "--allow-empty", "-m", "on no branch"]);
        std::fs::write(here.join("Docs/Guide.md"), "# Stashed\n").unwrap();
        git(here, &["stash", "-q"]);
        git(here, &["notes", "add", "-m", "note", "main"]);
        let tree = other.path().join("tree");
        git(here, &["worktree", "add", "-q", "--detach", tree.to_str().unwrap(), "main"]);
        git(&tree, &["commit", "-q", "--allow-empty", "-m", "in another work tree"]);

        let subjects = |at: &Path| {
            let commits = crate::git::log_scope(at, 0, 50, "", &crate::git::all_branches_scope(), None).unwrap();
            commits.into_iter().map(|c| c.subject).collect::<std::collections::BTreeSet<_>>()
        };
        let mut expected: std::collections::BTreeSet<String> = ["Start the orbit", "Write the guide", "Speed up the orbit", "Move the orbit into Tools", "Add a note", "Add the moon"].map(String::from).into();
        expected.extend(["refs/remotes/origin/topic", "refs/tags/v1", "on no branch", "in another work tree"].map(String::from));
        assert_eq!(subjects(here), expected);
        assert_eq!(subjects(&tree), expected);
        git(empty.path(), &["init", "-q"]);
        assert!(subjects(empty.path()).is_empty());
    }

    /// A path with brackets is that path, not a pattern: `app/[id]` is neither `app/i` nor `app/d` (#152).
    #[test]
    fn history_takes_a_path_with_brackets_as_it_is() {
        let dir = tempfile::tempdir().unwrap();
        folder_repository(dir.path());
        let git = |args: &[&str]| {
            let out = std::process::Command::new("git").args(args).current_dir(dir.path()).output().unwrap();
            assert!(out.status.success(), "git {args:?}: {}", String::from_utf8_lossy(&out.stderr));
        };
        let write = |path: &str, text: &str| {
            let full = dir.path().join(path);
            std::fs::create_dir_all(full.parent().unwrap()).unwrap();
            std::fs::write(full, text).unwrap();
        };
        write("app/[id]/page.tsx", "dynamic route\n");
        git(&["add", "-A"]);
        git(&["commit", "-q", "-m", "Add the dynamic route"]);
        write("app/i/page.tsx", "static route\n");
        write("app/d", "beside it\n");
        git(&["add", "-A"]);
        git(&["commit", "-q", "-m", "Add the static route"]);

        let subjects = |commits: Vec<Commit>| commits.into_iter().map(|c| c.subject).collect::<Vec<_>>();
        let file = |query| subjects(file_history("app/[id]/page.tsx", dir.path(), 0, 50, query, &[]).unwrap().0);
        assert_eq!(subjects(folder_history("app/[id]", dir.path(), 0, 50, "", &[]).unwrap()), ["Add the dynamic route"]);
        assert_eq!(file(""), ["Add the dynamic route"]);
        assert_eq!(file("route"), ["Add the dynamic route"], "searched, which looks under every name the file had");
    }
}
