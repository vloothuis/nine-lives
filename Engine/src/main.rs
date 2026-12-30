//! nl-engine: Nine Lives' backup engine, built on rustic_core. It writes plain restic repositories.
//!
//! - `backup` walks the sources completely (a full sweep).
//! - `splice` reads only changed folders and keeps the rest from the parent snapshot.
//! - `size` adds up the sizes of the repository's files.
//! - `sample` picks files from a snapshot for a restore test.
//! - `versions` lists one item in every snapshot that has it.
//!
//! See docs/design/backup-engine.md for the design, the protocol and the threat model.

mod browse;
mod cache;
mod filter;
mod gitignored;
mod lock;
mod output;
mod retry;
mod sample;
mod sftp;
mod splice;
mod store;
mod sweep;
mod versions;
mod walk;

use std::{
    collections::HashSet,
    path::{Component, Path, PathBuf},
    process::ExitCode,
    sync::{Arc, Mutex, OnceLock, Weak, atomic::{AtomicBool, Ordering}},
};

use anyhow::{Context, Result, anyhow, bail};
use rustic_backend::BackendOptions;
use rustic_core::{
    Credentials, IndexedIdsStatus, OpenStatus, Repository, RepositoryBackends, RepositoryOptions,
    repofile::SnapshotFile,
};
use serde_json::json;

use crate::{
    filter::{CACHEDIR_TAG, Marker, PatternList},
    gitignored::GitIgnored,
    lock::{Codec, Limits, Lock},
    output::{Bars, Out},
    store::{Guarded, LocalStore, Store},
    walk::{Filter, Walker},
};

pub type Repo = Repository<IndexedIdsStatus>;

/// An absolute path has no `.` or `..` components.
pub fn is_clean(p: &Path) -> bool {
    !p.components().any(|c| matches!(c, Component::ParentDir | Component::CurDir))
        && !p.to_string_lossy().contains("//")
}

#[derive(Default, Debug)]
struct Args {
    command: String,
    repo: Option<String>,
    ssh: Option<Vec<String>>,
    cache_dir: Option<PathBuf>,
    host: Option<String>,
    tags: Vec<String>,
    parent: Option<String>,
    force: bool,
    changed: Option<PathBuf>,
    excludes: Vec<String>,
    markers: Vec<String>,
    gitignored: Vec<String>,
    one_file_system: bool,
    sources: Vec<PathBuf>,
    watch: Vec<PathBuf>,
    compare_before: Option<i64>,
    repository_id: Option<String>,
}

fn parse_args(raw: Vec<String>) -> Result<Args> {
    let mut it = raw.into_iter();
    let mut a = Args { command: it.next().context("usage: nl-engine backup|splice|size|sample|versions ...")?, ..Args::default() };
    if !matches!(a.command.as_str(), "backup" | "splice" | "size" | "sample" | "versions" | "audit" | "explain" | "browse") {
        bail!("unknown command {}", a.command);
    }
    while let Some(arg) = it.next() {
        let mut val = || it.next().ok_or_else(|| anyhow!("{arg} needs a value"));
        match arg.as_str() {
            "--repository-id" => a.repository_id = Some(val()?),
            "--watch" => a.watch.push(PathBuf::from(val()?)),
            "--compare-before" => a.compare_before = Some(val()?.parse()?),
            "--repo" => a.repo = Some(val()?),
            "--ssh-json" => a.ssh = Some(serde_json::from_str(&val()?).context("--ssh-json must be a JSON array of strings")?),
            "--cache-dir" => a.cache_dir = Some(PathBuf::from(val()?)),
            "--host" => a.host = Some(val()?),
            "--tag" => a.tags.push(val()?),
            "--parent" => a.parent = Some(val()?),
            "--force" => a.force = true,
            "--changed" => a.changed = Some(PathBuf::from(val()?)),
            "--exclude" => a.excludes.push(val()?),
            "--exclude-if-present" => a.markers.push(val()?),
            "--exclude-gitignored" => a.gitignored.push(val()?),
            "--exclude-caches" => a.markers.push(CACHEDIR_TAG.into()),
            "--one-file-system" => a.one_file_system = true,
            "--" => a.sources.extend(it.by_ref().map(PathBuf::from)),
            s if s.starts_with("--") => bail!("unknown argument {s}"),
            s => a.sources.push(PathBuf::from(s)),
        }
    }
    if a.command == "splice" && (a.parent.is_none() || a.changed.is_none()) {
        bail!("splice needs --parent and --changed");
    }
    if a.command == "versions" && a.sources.len() != 1 {
        bail!("versions needs one path");
    }
    if a.command == "splice" && a.force {
        bail!("--force is only for backup");
    }
    Ok(a)
}

struct RepoCodec(Repository<OpenStatus>);

impl Codec for RepoCodec {
    fn encode(&self, data: &[u8]) -> Result<Vec<u8>> {
        self.0.encode_unpacked(data).map_err(|e| anyhow!("{}", e.display_log()))
    }
    fn decode(&self, data: &[u8]) -> Result<Vec<u8>> {
        self.0.decode_unpacked(data).map_err(|e| anyhow!("{}", e.display_log()))
    }
}

/// The lock to remove when a signal arrives.
static LOCK: Mutex<Option<Arc<Lock>>> = Mutex::new(None);
/// Set while the lock is acquired, so a signal must wait until the lock is in `LOCK`.
static ACQUIRING: AtomicBool = AtomicBool::new(false);
/// Set when a signal arrived while the lock was acquired.
static SIGNALED: AtomicBool = AtomicBool::new(false);

/// Removes the lock and exits with 130. Nothing refers to packs written so far, and no snapshot
/// was saved.
fn release_and_exit(l: &Lock) -> ! {
    // Kept until the exit, so no thread starts writing an index or snapshot.
    let _released = l.release();
    std::process::exit(130);
}

fn install_signal_handler() -> Result<()> {
    use signal_hook::consts::{SIGINT, SIGTERM};
    let mut signals = signal_hook::iterator::Signals::new([SIGINT, SIGTERM])?;
    _ = std::thread::spawn(move || {
        if signals.forever().next().is_some() {
            let mut slot = LOCK.lock().unwrap();
            match slot.take() {
                Some(l) => release_and_exit(&l),
                None if !ACQUIRING.load(Ordering::SeqCst) => std::process::exit(130),
                // A lock file may exist already; main releases it once acquire returns.
                None => SIGNALED.store(true, Ordering::SeqCst),
            }
        }
    });
    Ok(())
}

/// Connects to the repository's storage without opening the repository.
fn connect(args: &Args) -> Result<(Arc<dyn rustic_core::WriteBackend>, Arc<dyn Store>)> {
    let repo = args.repo.clone().context("--repo is required")?;
    let (be, store): (Arc<dyn rustic_core::WriteBackend>, Arc<dyn Store>) = match &args.ssh {
        Some(ssh) => sftp::connect(ssh, &repo)?,
        None => {
            if !Path::new(&repo).is_absolute() {
                bail!("--repo must be an absolute path");
            }
            let be = BackendOptions::default().repository(repo.clone()).to_backends()?.repository();
            (be, Arc::new(LocalStore(PathBuf::from(&repo))))
        }
    };
    if be.list(rustic_core::FileType::Config)?.is_empty() {
        return Err(RepoMissing(repo).into());
    }
    Ok((be, store))
}

/// Opened with the password, but without the index.
struct Opened {
    repo: Repository<OpenStatus>,
    store: Arc<dyn Store>,
    codec: RepoCodec,
    /// Set once the repository is locked.
    lock: Arc<OnceLock<Weak<Lock>>>,
}

fn open(args: &Args, out: &Arc<Out>) -> Result<Opened> {
    let password = std::env::var("NL_ENGINE_PASSWORD").context("NL_ENGINE_PASSWORD is not set")?;
    let (be, store) = connect(args)?;
    let raw = be.clone();
    let lock: Arc<OnceLock<Weak<Lock>>> = Arc::default();
    let guarded = Arc::new(Guarded { inner: be, lock: lock.clone() });
    let backends = RepositoryBackends::new(guarded, None);
    let mut opts = RepositoryOptions::default();
    match &args.cache_dir {
        Some(d) => opts.cache_dir = Some(d.clone()),
        None => opts.no_cache = true,
    }
    let repo = Repository::new_with_progress(&opts, &backends, Bars(out.clone()))?.open(&Credentials::password(password))?;
    // A second handle without index or cache, because `repo` is used up when the index is loaded.
    let codec = RepoCodec(
        Repository::new(&RepositoryOptions::default().no_cache(true), &RepositoryBackends::new(raw, None))?
            .open(&Credentials::Masterkey(repo.key()))?,
    );
    Ok(Opened { repo, store, codec, lock })
}

/// Removes cached packs that prune deleted. `packs` was listed while the lock was held.
/// Failures only cost disk space, so they are reported on stderr and never stop the backup.
fn trim_cache(repo_cache: &Path, packs: &HashSet<String>) {
    if let Err(e) = cache::trim(repo_cache, packs) {
        eprintln!("nl-engine: trimming the cache failed: {e}");
    }
}

fn build_filter(args: &Args) -> Result<Filter> {
    PatternList::validate(&args.excludes).map_err(|e| anyhow!(e))?;
    let markers = args.markers.iter().map(|m| Marker::parse(m)).collect::<Result<Vec<_>, _>>().map_err(|e| anyhow!(e))?;
    let gitignored = Arc::new(GitIgnored::new(args.gitignored.clone()).map_err(|e| anyhow!(e))?);
    Ok(Filter { patterns: PatternList::new(&args.excludes), markers, gitignored, one_file_system: args.one_file_system })
}

fn summary(out: &Out, kind: &str, snap: &SnapshotFile, hard_links_changed: bool) {
    let s = snap.summary.clone().unwrap_or_default();
    out.emit(&json!({
        "type": "summary",
        "snapshot_id": snap.id.to_hex().to_string(),
        "parent": snap.parent.map(|p| p.to_hex().to_string()),
        "tree": snap.tree.to_hex().to_string(),
        "kind": if kind == "backup" { "backup" } else { "splice" },
        "files": s.total_files_processed,
        "bytes": s.total_bytes_processed,
        "files_new": s.files_new,
        "files_changed": s.files_changed,
        "data_added": s.data_added,
        "data_added_packed": s.data_added_packed,
        "duration": s.backup_duration,
        "hard_links_changed": hard_links_changed,
    }));
}

/// Prints the total size of the repository's files. Reads only the file list, so it needs no password
/// and no lock.
fn size(args: &Args) -> Result<()> {
    use rustic_core::FileType;
    let (be, _) = connect(args)?;
    let mut bytes: u64 = 0;
    for t in [FileType::Config, FileType::Key, FileType::Snapshot, FileType::Index, FileType::Pack] {
        bytes += be.list_with_size(t)?.iter().map(|&(_, n)| u64::from(n)).sum::<u64>();
    }
    Out::new(false).emit(&json!({"type": "size", "bytes": bytes}));
    Ok(())
}

fn run(args: Args) -> Result<()> {
    if args.command == "size" {
        return size(&args);
    }
    install_signal_handler()?;
    retry::raise_open_file_limit();
    let out = Out::new(args.command == "backup");
    if args.command == "browse" {
        let result = open(&args, &out).and_then(|opened| {
            if let Some(expected) = &args.repository_id
                && expected != opened.repo.config().id.to_hex().as_str() {
                bail!("This repository has changed. Check the backup location before restoring.");
            }
            browse::run(opened.repo, &out, &args.tags)
        });
        if let Err(e) = &result {
            out.emit(&json!({"type":"failure","message":format!("{e:#}")}));
        }
        return result;
    }
    if args.command == "sample" {
        let id = args.parent.as_deref().context("sample needs --parent")?;
        let repo = open(&args, &out)?.repo.to_indexed_ids()?;
        let snap = repo.get_snapshot_from_str(id, |_| true)?;
        out.emit(&json!({"type": "sample", "snapshot_id": snap.id.to_hex().to_string(),
                         "sample": sample::sample(&repo, snap.tree)?}));
        return Ok(());
    }
    if args.command == "versions" {
        let repo = open(&args, &out)?.repo.to_indexed_ids()?;
        return versions::run(&repo, &out, &args.sources[0], &args.tags);
    }
    let filter = Arc::new(build_filter(&args)?);
    let sources = walk::normalize_sources(&args.sources)?;
    let walker = Walker::new(filter, out.clone(), &sources)?;
    if args.command == "explain" {
        let path = args.watch.first().context("missing item to inspect")?;
        let reason = walker.reason(path, &args.excludes)?.or_else(|| {
            walker.blocking_marker(path).map(|name| format!("{name} excludes the other items inside this folder."))
        });
        out.emit(&json!({"type": "explanation", "reason": reason}));
        return Ok(());
    }
    if args.command == "audit" {
        let id = args.parent.as_deref().context("missing snapshot")?;
        let repo = open(&args, &out)?.repo.to_indexed_ids()?;
        let snap = repo.get_snapshot_from_str(id, |_| true)?;
        let rows = splice::audit(&repo, snap.tree, &walker, &args.watch, args.compare_before)?;
        out.emit(&json!({"type": "coverage", "snapshot": snap.id.to_hex().to_string(), "folders": rows}));
        return Ok(());
    }
    let Opened { repo, store, codec, lock: slot } = open(&args, &out)?;

    ACQUIRING.store(true, Ordering::SeqCst);
    let lock = Lock::acquire(store, Arc::new(codec), Limits::from_env())?;
    _ = slot.set(Arc::downgrade(&lock));
    {
        let mut slot = LOCK.lock().unwrap();
        if SIGNALED.load(Ordering::SeqCst) {
            release_and_exit(&lock);
        }
        *slot = Some(lock.clone());
    }
    let result = (|| -> Result<(SnapshotFile, bool)> {
        let packs = lock.start()?;
        if let Some(dir) = &args.cache_dir {
            trim_cache(&dir.join(repo.config().id.to_hex().as_str()), &packs);
        }
        // Loaded under the lock, so it names no data that a prune is about to remove.
        let repo = repo.to_indexed_ids()?;
        if args.command == "backup" {
            let host = args.host.as_deref().context("--host is required")?;
            let done = sweep::run(&repo, walker, &sources, host, &args.tags, args.parent.as_deref(), args.force)?;
            Ok((done.snap, false))
        } else {
            let parent = args.parent.as_deref().expect("checked");
            let done = splice::run(&repo, &walker, parent, args.changed.as_deref().expect("checked"))?;
            Ok((done.snap, done.hard_links_changed))
        }
    })();
    let result = result.map_err(|e| lock.restart_reason().unwrap_or(e));
    if let Some(l) = LOCK.lock().unwrap().take() {
        drop(l.release());
    }
    drop(lock);
    let (snap, hard_links_changed) = result?;
    summary(&out, &args.command, &snap, hard_links_changed);
    Ok(())
}

/// No repository at the given location. Maps to exit code 10, as in restic.
#[derive(Debug)]
struct RepoMissing(String);

impl std::fmt::Display for RepoMissing {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "repository does not exist: {}", self.0)
    }
}

impl std::error::Error for RepoMissing {}

/// rustic returns its errors boxed; anyhow keeps them as they were.
fn rustic_error(e: &anyhow::Error) -> Option<&rustic_core::RusticError> {
    e.downcast_ref::<Box<rustic_core::RusticError>>().map(|b| &**b).or_else(|| e.downcast_ref::<rustic_core::RusticError>())
}

fn main() -> ExitCode {
    let args = match parse_args(std::env::args().skip(1).collect()) {
        Ok(a) => a,
        Err(e) => {
            eprintln!("nl-engine: {e:#}");
            return ExitCode::from(1);
        }
    };
    match run(args) {
        Ok(()) => {
            if output::ERRORS.load(Ordering::Relaxed) > 0 { ExitCode::from(3) } else { ExitCode::SUCCESS }
        }
        Err(e) if lock::must_restart(&e) => {
            eprintln!("nl-engine: {e:#}");
            ExitCode::from(11)
        }
        Err(e) if e.downcast_ref::<RepoMissing>().is_some() => {
            eprintln!("nl-engine: {e:#}");
            ExitCode::from(10)
        }
        // Exit codes as restic's: 12 for a wrong password.
        Err(e) if rustic_error(&e).is_some_and(|r| r.is_incorrect_password()) => {
            eprintln!("nl-engine: wrong password or no key found");
            ExitCode::from(12)
        }
        Err(e) => {
            let msg = match rustic_error(&e) {
                Some(r) => r.display_log(),
                None => format!("{e:#}"),
            };
            eprintln!("nl-engine: {msg}");
            ExitCode::from(1)
        }
    }
}
