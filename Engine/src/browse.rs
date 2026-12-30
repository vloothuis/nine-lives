//! A read-only session over stdin/stdout. Only the requested directories are decoded.
//! Keep slim listings by tree ID, so unchanged folders survive a snapshot switch.
use std::{
    collections::{HashMap, VecDeque},
    io::{self, BufRead},
    rc::Rc,
};
use anyhow::{Context, Result, ensure};
use rustic_core::{OpenStatus, Repository, TreeId, repofile::NodeType};
use serde::Deserialize;
use serde_json::{Value, json};

use crate::{Repo, output::Out};

const CACHE_BYTES: usize = 16 * 1024 * 1024;
const MATCH_LIMIT: usize = 300;

#[derive(Deserialize)]
struct Request {
    snapshot: String,
    path: String,
    query: String,
    #[serde(default)]
    alternate: String,
}

struct Item {
    name: String,
    tree: Option<TreeId>,
    link: bool,
    size: u64,
    modified: Option<i64>,
}

struct Listing {
    items: Vec<Item>,
    cost: usize,
}

#[derive(Default)]
struct Cache {
    roots: HashMap<String, TreeId>,
    trees: HashMap<TreeId, Rc<Listing>>,
    order: VecDeque<TreeId>,
    bytes: usize,
}

impl Cache {
    fn get(&mut self, repo: &Repo, id: TreeId) -> Result<Rc<Listing>> {
        if let Some(tree) = self.trees.get(&id) {
            self.order.retain(|t| *t != id);
            self.order.push_back(id);
            return Ok(tree.clone());
        }
        let nodes = repo.get_tree(&id)?.nodes;
        let mut items = Vec::with_capacity(nodes.len());
        let mut cost = 192 + nodes.len() * size_of::<Item>();
        for n in nodes {
            let name = n.name().to_str().context("Unsupported filename in backup")?.to_owned();
            ensure!(!matches!(name.as_str(), "" | "." | "..") && !name.contains(['/', '\0']), "Invalid name in backup");
            cost += name.len();
            items.push(Item {
                name,
                tree: if n.is_dir() { Some(n.subtree.context("Missing directory tree")?) } else { None },
                link: matches!(n.node_type, NodeType::Symlink { .. }),
                size: n.meta.size,
                modified: n.meta.mtime.map(|t| t.as_second()),
            });
        }
        let tree = Rc::new(Listing { items, cost });
        if cost <= CACHE_BYTES {
            while self.bytes + cost > CACHE_BYTES {
                let key = self.order.pop_front().unwrap();
                self.bytes -= self.trees.remove(&key).unwrap().cost;
            }
            self.bytes += cost;
            self.order.push_back(id);
            self.trees.insert(id, tree.clone());
        }
        Ok(tree)
    }
}

fn browse(repo: &Repo, cache: &mut Cache, out: &Out, req: Request) -> Result<()> {
    ensure!(req.snapshot.len() == 64 && req.snapshot.bytes().all(|b| b.is_ascii_hexdigit()), "Invalid snapshot");
    let root = match cache.roots.get(&req.snapshot) {
        Some(id) => *id,
        None => {
            // A cancelled operation may have restarted the session without listing snapshots.
            let snap = repo.get_snapshot_from_str(&req.snapshot, |_| true)?;
            cache.roots.insert(req.snapshot.clone(), snap.tree);
            snap.tree
        }
    };
    let mut at = root;
    if !req.path.is_empty() {
        for name in req.path.split('/') {
            let listing = cache.get(repo, at)?;
            let Some(id) = listing.items.iter().find(|i| i.name == name).and_then(|i| i.tree) else {
                out.emit(&json!({"type":"missing"}));
                return Ok(());
            };
            at = id;
        }
    }

    let needle = req.query.to_lowercase();
    let alternate = req.alternate.to_lowercase();
    let searching = !needle.is_empty();
    let mut stack = Vec::new();
    if searching && !req.path.is_empty() { stack.push((String::new(), root)); }
    stack.push((req.path.clone(), at));
    let mut matches = 0;
    let mut scanned = 0;
    let mut batch: Vec<Value> = vec![];
    let mut last = std::time::Instant::now();
    while let Some((path, id)) = stack.pop() {
        let listing = cache.get(repo, id)?;
        let prefix = if path.is_empty() { String::new() } else { path + "/" };
        for item in &listing.items {
            scanned += 1;
            if searching {
                if let Some(sub) = item.tree {
                    let child = format!("{prefix}{}", item.name);
                    if child != req.path { stack.push((child, sub)); }
                }
                let name = item.name.to_lowercase();
                if !name.contains(&needle) && (alternate.is_empty() || !name.contains(&alternate)) { continue; }
            }
            matches += 1;
            batch.push(json!({"path":format!("{prefix}{}", item.name), "directory":item.tree.is_some(),
                              "link":item.link,"size":item.size,"modified":item.modified}));
            if searching && matches == MATCH_LIMIT {
                out.emit(&json!({"type":"done","entries":batch,"scanned":scanned,"limited":true}));
                return Ok(());
            }
            if batch.len() >= 256 {
                out.emit(&json!({"type":"batch","entries":batch,"scanned":scanned}));
                batch.clear();
            }
        }
        if searching && (last.elapsed().as_millis() >= 200 || matches > 0 && matches == batch.len()) {
            out.emit(&json!({"type":"batch","entries":batch,"scanned":scanned}));
            batch.clear();
            last = std::time::Instant::now();
        }
    }
    out.emit(&json!({"type":"done","entries":batch,"scanned":scanned,"limited":false}));
    Ok(())
}

pub fn run(repo: Repository<OpenStatus>, out: &Out, tags: &[String]) -> Result<()> {
    let mut cache = Cache::default();
    let mut lines = io::stdin().lock().lines();
    let Some(line) = lines.next() else { return Ok(()) };
    let first: Request = serde_json::from_str(&line?)?;
    // Return the dates before loading the tree index. Later folder reads reuse this connection.
    if first.snapshot.is_empty() {
        let snaps = repo.get_matching_snapshots(|s| s.tags.iter().any(|t| tags.contains(t)))?;
        let mut dates = vec![];
        for snap in snaps {
            let id = snap.id.to_hex().to_string();
            dates.push(json!({"id": id, "host": snap.hostname, "millis": snap.time.timestamp().as_millisecond()}));
            cache.roots.insert(id, snap.tree);
        }
        out.emit(&json!({"type":"done","snapshots":dates}));
    }
    let repo = repo.to_indexed_ids()?;
    if !first.snapshot.is_empty() {
        browse(&repo, &mut cache, out, first)?;
    }
    for line in lines {
        let req = serde_json::from_str(&line?)?;
        if let Err(e) = browse(&repo, &mut cache, out, req) {
            out.emit(&json!({"type":"failure","message":format!("{e:#}")}));
        }
    }
    Ok(())
}
