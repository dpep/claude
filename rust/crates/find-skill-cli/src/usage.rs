//! How often each command is used and what came back. One line per run in a
//! local log: no patterns, names or paths. `FIND_SKILL_USAGE` moves the log,
//! or `off` stops it.

use std::collections::BTreeMap;
use std::io::Write;
use std::path::PathBuf;
use std::time::SystemTime;

use serde::{Deserialize, Serialize};

use crate::output::{self, Mode};

#[derive(Serialize, Deserialize)]
struct Use {
    at: u64,
    #[serde(flatten)]
    what: What,
}

#[derive(Serialize, Deserialize, PartialEq, Eq, PartialOrd, Ord)]
struct What {
    command: String,
    outcome: String,
    caller: String,
}

#[derive(Serialize)]
struct Count {
    #[serde(flatten)]
    what: What,
    uses: u64,
}

fn path() -> Option<PathBuf> {
    match std::env::var("FIND_SKILL_USAGE") {
        Ok(v) if v == "off" => None,
        Ok(v) if !v.is_empty() => Some(v.into()),
        _ => Some(claude_paths::data_dir("find-skill").join("usage.jsonl")),
    }
}

/// Add this run. Counting must never fail an answer.
pub(crate) fn record(command: &str, outcome: &str) {
    let claude = std::env::var_os("CLAUDECODE").is_some_and(|v| !v.is_empty());
    let run = Use {
        at: SystemTime::now()
            .duration_since(SystemTime::UNIX_EPOCH)
            .map_or(0, |d| d.as_secs()),
        what: What {
            command: command.into(),
            outcome: outcome.into(),
            caller: if claude { "claude-code" } else { "other" }.into(),
        },
    };
    let (Some(path), Ok(mut line)) = (path(), serde_json::to_string(&run)) else {
        return;
    };
    line.push('\n');
    if let Some(dir) = path.parent() {
        let _ = std::fs::create_dir_all(dir);
    }
    let log = std::fs::OpenOptions::new()
        .create(true)
        .append(true)
        .open(path);
    if let Ok(mut log) = log {
        let _ = log.write_all(line.as_bytes());
    }
}

/// Print the log's runs, counted, most used first.
pub(crate) fn print(mode: Mode) {
    let text = path().and_then(|p| std::fs::read_to_string(p).ok());
    let mut counts: BTreeMap<What, u64> = BTreeMap::new();
    for line in text.unwrap_or_default().lines() {
        if let Ok(run) = serde_json::from_str::<Use>(line) {
            *counts.entry(run.what).or_default() += 1;
        }
    }
    let mut counts: Vec<Count> = counts
        .into_iter()
        .map(|(what, uses)| Count { what, uses })
        .collect();
    counts.sort_by_key(|c| std::cmp::Reverse(c.uses));
    if mode.structured() {
        output::emit_list(mode, &counts);
    } else if counts.is_empty() {
        println!("no usage recorded");
    } else {
        for Count { what, uses } in &counts {
            println!(
                "{uses:>5}  {:<7} {:<7} {}",
                what.command, what.outcome, what.caller
            );
        }
    }
}
