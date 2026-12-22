//! One item through all snapshots, for Nine Lives' list of versions. Only reads, and takes no lock.

use std::{
    collections::HashMap,
    ffi::OsString,
    path::{Component, Path},
};

use anyhow::{Result, bail};
use rustic_core::{
    TreeId,
    repofile::{Node, NodeType},
};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};

use crate::{Repo, is_clean, output::{ERRORS, Out}};

/// Finds an item below a root tree. Keeps only what it found in each tree, not the tree itself: snapshots
/// share most trees, and a folder can hold many items.
struct Finder<'a> {
    repo: &'a Repo,
    names: Vec<OsString>,
    /// The entry for `names[level]` in a tree.
    seen: HashMap<(TreeId, usize), Option<Node>>,
}

impl Finder<'_> {
    fn find(&mut self, root: TreeId) -> Result<Option<Node>> {
        let mut id = root;
        for level in 0..self.names.len() {
            let node = match self.seen.get(&(id, level)) {
                Some(n) => n.clone(),
                None => {
                    let n = self.repo.get_tree(&id)?.nodes.into_iter().find(|n| *n.name() == *self.names[level]);
                    _ = self.seen.insert((id, level), n.clone());
                    n
                }
            };
            let Some(node) = node else { return Ok(None) };
            if level + 1 == self.names.len() {
                return Ok(Some(node));
            }
            let Some(sub) = node.subtree else { return Ok(None) };
            id = sub;
        }
        Ok(None)
    }
}

/// The kind of an item, and an ID that is the same for the same content.
fn identity(n: &Node) -> (&'static str, String) {
    match &n.node_type {
        NodeType::File => {
            let mut h = Sha256::new();
            for id in n.content.iter().flatten() {
                h.update(id.to_hex().as_str());
            }
            ("file", hex::encode(h.finalize()))
        }
        NodeType::Dir => ("dir", n.subtree.map(|t| t.to_hex().to_string()).unwrap_or_default()),
        NodeType::Symlink { .. } => ("symlink", hex::encode(Sha256::digest(n.node_type.to_link().as_os_str().as_encoded_bytes()))),
        _ => ("other", String::new()),
    }
}

fn line(snapshot: &str, time: &str, n: &Node) -> Value {
    let (kind, id) = identity(n);
    json!({
        "type": "version", "snapshot": snapshot, "time": time, "kind": kind, "id": id,
        "size": n.meta.size, "mtime": n.meta.mtime.as_ref().map(ToString::to_string),
    })
}

/// Prints a line for each snapshot with one of `tags` that holds `path`, oldest first. A snapshot whose
/// trees cannot be read gives a warning, a line `unreadable` and exit code 3.
pub fn run(repo: &Repo, out: &Out, path: &Path, tags: &[String]) -> Result<()> {
    if !path.is_absolute() || !is_clean(path) {
        bail!("the path must be absolute, without ..");
    }
    let names: Vec<OsString> = path.components().filter_map(|c| if let Component::Normal(n) = c { Some(n.to_owned()) } else { None }).collect();
    if names.is_empty() {
        bail!("the path must name an item");
    }
    let mut snaps = repo.get_matching_snapshots(|s| tags.is_empty() || s.tags.iter().any(|t| tags.contains(t)))?;
    snaps.sort_by(|a, b| a.time.cmp(&b.time));
    let mut finder = Finder { repo, names, seen: HashMap::new() };
    for s in &snaps {
        let id = s.id.to_hex().to_string();
        match finder.find(s.tree) {
            Ok(Some(n)) => out.emit(&line(&id, &s.time.timestamp().to_string(), &n)),
            Ok(None) => {}
            Err(e) => {
                _ = ERRORS.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
                out.warning(format!("snapshot {id} could not be read: {e:#}"));
                out.emit(&json!({"type": "unreadable", "snapshot": id}));
            }
        }
    }
    out.emit(&json!({"type": "done", "snapshots": snaps.len()}));
    Ok(())
}
