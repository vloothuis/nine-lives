//! restic-format lock files, so restic's `prune`, `check` and `unlock` see that the engine works on
//! the repository. rustic itself does not lock.
//!
//! The lock is not exclusive, like the lock of `restic backup`. It is refreshed every five minutes.
//! When a refresh is missed for longer (for example while the Mac slept), another client may have
//! removed the lock and pruned. The engine then takes a new lock and checks that every pack and index
//! file it relies on still exists. If not, it stops at once. See docs/design/survive-sleep.md.

use std::{
    collections::HashSet,
    ffi::CStr,
    sync::{
        Arc, Mutex, MutexGuard, TryLockError,
        atomic::{AtomicBool, Ordering},
    },
    time::{Duration, Instant},
};

use anyhow::{Context, Result, anyhow};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};

use crate::store::Store;

/// restic waits this long after writing its lock before checking for others again.
const WAIT_BEFORE_CHECK: Duration = Duration::from_millis(200);
/// How often locks are listed when one disappears while it is read.
const LOCK_LISTINGS: u32 = 5;
/// How long passing errors are retried, in time awake.
const GIVE_UP: Duration = Duration::from_secs(10 * 60);
/// How long the end of the run waits for a request that uses the lock.
const RELEASE_WAIT: Duration = Duration::from_secs(10);

#[derive(Clone, Copy, Debug)]
pub struct Limits {
    refresh: Duration,
    /// From this age the lock may have been removed. restic calls a lock stale after 30 minutes and
    /// stops refreshing one after 22.5.
    stale: Duration,
    retry: Duration,
}

impl Default for Limits {
    fn default() -> Self {
        Self { refresh: Duration::from_secs(5 * 60), stale: Duration::from_secs(1350), retry: Duration::from_secs(10) }
    }
}

impl Limits {
    /// `NL_ENGINE_LOCK_STALE` (seconds) shortens the times for tests. It cannot make them longer.
    pub fn from_env() -> Self {
        let d = Self::default();
        match std::env::var("NL_ENGINE_LOCK_STALE").ok().and_then(|v| v.parse().ok()).map(Duration::from_secs) {
            Some(s) if s < d.stale => Self { refresh: (s / 4).min(d.refresh), stale: s, retry: (s / 4).min(d.retry) },
            _ => d,
        }
    }
}

/// Time since startup, including the time asleep. Setting the clock does not change it.
fn clock() -> Duration {
    let mut t = libc::timespec { tv_sec: 0, tv_nsec: 0 };
    // SAFETY: a valid pointer; this clock always exists on macOS.
    unsafe { libc::clock_gettime(libc::CLOCK_MONOTONIC_RAW, &raw mut t) };
    // Tests go back in time, which must also work on a computer that has just started.
    let extra = if cfg!(test) { 24 * 60 * 60 } else { 0 };
    Duration::new(t.tv_sec.unsigned_abs() + extra, u32::try_from(t.tv_nsec).unwrap_or_default())
}

#[derive(Debug, Serialize, Deserialize)]
pub struct LockFile {
    pub time: String,
    pub exclusive: bool,
    pub hostname: String,
    pub username: String,
    pub pid: i64,
    #[serde(default, skip_serializing_if = "is_zero")]
    pub uid: u32,
    #[serde(default, skip_serializing_if = "is_zero")]
    pub gid: u32,
}

fn is_zero(v: &u32) -> bool {
    *v == 0
}

/// Shown when another process holds an exclusive lock. Maps to exit code 11.
#[derive(Debug)]
pub struct Locked(pub String);

impl std::fmt::Display for Locked {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "repository is already locked exclusively by {}", self.0)
    }
}

impl std::error::Error for Locked {}

pub fn hostname() -> String {
    let mut buf = [0 as libc::c_char; 256];
    // SAFETY: the buffer is valid and gethostname writes at most its length.
    if unsafe { libc::gethostname(buf.as_mut_ptr(), buf.len()) } != 0 {
        return String::new();
    }
    buf[buf.len() - 1] = 0;
    // SAFETY: the buffer is NUL-terminated.
    unsafe { CStr::from_ptr(buf.as_ptr()) }.to_string_lossy().into_owned()
}

fn username() -> String {
    std::env::var("USER").unwrap_or_default()
}

impl LockFile {
    fn ours() -> Self {
        Self {
            time: rustic_core::jiff::Timestamp::now().to_string(),
            exclusive: false,
            hostname: hostname(),
            username: username(),
            pid: i64::from(std::process::id()),
            // SAFETY: these calls cannot fail.
            uid: unsafe { libc::getuid() },
            gid: unsafe { libc::getgid() },
        }
    }
}

/// Encrypts and decrypts repository files with the repository key.
pub trait Codec: Send + Sync {
    fn encode(&self, data: &[u8]) -> Result<Vec<u8>>;
    fn decode(&self, data: &[u8]) -> Result<Vec<u8>>;
}

/// Files that the run relies on disappeared while the lock was stale. Maps to exit code 11.
#[derive(Debug)]
pub struct Changed(usize);

impl std::fmt::Display for Changed {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "the repository changed while the Mac slept ({} files are gone), so the backup must start again", self.0)
    }
}

impl std::error::Error for Changed {}

/// True for errors that a new start of the run can solve.
pub fn must_restart(e: &anyhow::Error) -> bool {
    e.is::<Locked>() || e.is::<Changed>()
}

/// The lock file that is in the repository now.
#[derive(Default)]
struct Held {
    id: Option<String>,
    /// Taken before the lock file was written.
    since: Duration,
    /// False until the lock was checked against the locks of others.
    sure: bool,
    /// A failed refresh waits until then.
    retry_at: Duration,
}

/// The packs and index files that must exist for the run to be valid.
#[derive(Default)]
struct Files {
    expected: HashSet<String>,
    /// Counts how often the lock was taken again after it was stale.
    round: u64,
    /// Files must be compared before the next index or snapshot.
    compare: bool,
}

pub struct Lock {
    store: Arc<dyn Store>,
    codec: Arc<dyn Codec>,
    limits: Limits,
    /// Held for every change of the lock file, and while an index or snapshot is written.
    gate: Mutex<Held>,
    files: Mutex<Files>,
    stop: AtomicBool,
}

/// Keeps the gate closed.
pub struct Released<'a> {
    _gate: MutexGuard<'a, Held>,
}

fn path(id: &str) -> String {
    format!("locks/{id}")
}

impl Lock {
    /// Locks the repository like `restic backup` does, and starts refreshing the lock. Call `start`
    /// next, and load the index after that: data that was pruned earlier is then never relied on.
    pub fn acquire(store: Arc<dyn Store>, codec: Arc<dyn Codec>, limits: Limits) -> Result<Arc<Self>> {
        let lock = Arc::new(Self::take(store, codec, limits)?);
        let l = lock.clone();
        _ = std::thread::spawn(move || {
            loop {
                std::thread::sleep(l.limits.refresh.min(Duration::from_secs(1)));
                let mut held = l.gate.lock().unwrap();
                if l.stopping() {
                    return;
                }
                if let Err(e) = l.ensure(&mut held) {
                    if l.stopping() {
                        return;
                    }
                    l.fail(&mut held, &e);
                }
            }
        });
        Ok(lock)
    }

    fn take(store: Arc<dyn Store>, codec: Arc<dyn Codec>, limits: Limits) -> Result<Self> {
        let lock = Self { store, codec, limits, gate: Mutex::default(), files: Mutex::default(), stop: AtomicBool::new(false) };
        lock.check_others(None)?;
        let r = {
            let mut held = lock.gate.lock().unwrap();
            lock.write(&mut held)?;
            std::thread::sleep(WAIT_BEFORE_CHECK);
            lock.check_others(held.id.as_deref()).map(|()| held.sure = true)
        };
        if let Err(e) = r {
            drop(lock.release());
            return Err(e);
        }
        Ok(lock)
    }

    fn round(&self) -> u64 {
        self.files.lock().unwrap().round
    }

    /// Adds files that were seen or written since `round`. If the lock was taken again since then, they
    /// may be gone already, so they are compared before the next index or snapshot.
    fn expect(&self, round: u64, names: impl IntoIterator<Item = String>) {
        let mut f = self.files.lock().unwrap();
        f.expected.extend(names);
        f.compare |= f.round != round;
    }

    /// Records the packs that exist now, and returns them.
    pub fn start(&self) -> Result<HashSet<String>> {
        let round = self.round();
        let packs: HashSet<String> = self.store.list_packs()?.into_iter().collect();
        self.expect(round, packs.iter().cloned());
        Ok(packs)
    }

    /// Lists index files with `list` and records them. The run relies on what the index names. A prune
    /// that removes such a pack also replaces the index file, so its name is enough.
    pub fn list_index<T, E>(&self, list: impl FnOnce() -> Result<T, E>, names: impl FnOnce(&T) -> Vec<String>) -> Result<T, E> {
        let round = self.round();
        let found = list()?;
        self.expect(round, names(&found));
        Ok(found)
    }

    /// The reason to start again, if a run failed because its files were pruned.
    pub fn restart_reason(&self) -> Option<anyhow::Error> {
        self.renew(&mut self.gate.lock().unwrap()).err().filter(must_restart)
    }

    fn stopping(&self) -> bool {
        self.stop.load(Ordering::SeqCst)
    }

    /// Fails when another process holds an exclusive lock. An old one counts too: its owner may have
    /// slept and continues when it wakes. `restic unlock` removes old locks, and then the owner stops.
    fn check_others(&self, ours: Option<&str>) -> Result<()> {
        let mut checked = HashSet::new();
        let mut failed: Option<(String, anyhow::Error)> = None;
        'list: for _ in 0..LOCK_LISTINGS {
            let ids = self.store.list("locks")?;
            if let Some((id, e)) = failed.take()
                && ids.contains(&id)
            {
                return Err(e);
            }
            for id in ids {
                if Some(id.as_str()) == ours || checked.contains(&id) {
                    continue;
                }
                let raw = match self.store.read(&path(&id)) {
                    Ok(raw) => raw,
                    // Its owner may have replaced it by a new lock, so list again.
                    Err(e) => {
                        failed = Some((id, e.context("reading a lock file")));
                        continue 'list;
                    }
                };
                // A damaged lock is ignored. restic ignores only empty ones, and refuses to prune beside others.
                if let Ok(plain) = self.codec.decode(&raw)
                    && let Ok(other) = serde_json::from_slice::<LockFile>(&plain)
                    && other.exclusive
                {
                    return Err(Locked(format!("PID {} on {} by {}", other.pid, other.hostname, other.username)).into());
                }
                _ = checked.insert(id);
            }
            return Ok(());
        }
        Err(failed.map_or_else(|| anyhow!("the lock files keep changing"), |(_, e)| e))
    }

    fn list_files(&self) -> Result<HashSet<String>> {
        let mut all: HashSet<String> = self.store.list_packs()?.into_iter().collect();
        all.extend(self.store.list("index")?);
        Ok(all)
    }

    /// Writes a new lock file, then removes the previous one.
    fn write(&self, held: &mut Held) -> Result<()> {
        let since = clock();
        let data = self.codec.encode(&serde_json::to_vec(&LockFile::ours())?)?;
        let id = hex::encode(Sha256::digest(&data));
        self.store.write(&path(&id), &data).context("writing lock file")?;
        held.since = since;
        if let Some(old) = held.id.replace(id) {
            _ = self.store.remove(&path(&old));
        }
        Ok(())
    }

    fn stale(&self, held: &Held) -> bool {
        !held.sure || clock().saturating_sub(held.since) >= self.limits.stale
    }

    /// Makes the lock valid. Retries passing errors, so this can take minutes. An error is final.
    fn ensure(&self, held: &mut Held) -> Result<()> {
        let started = Instant::now();
        loop {
            let Err(e) = self.renew(held) else { return Ok(()) };
            if must_restart(&e) || !self.store.alive() || started.elapsed() >= GIVE_UP {
                return Err(e);
            }
            let wait = Instant::now();
            while wait.elapsed() < self.limits.retry {
                if self.stopping() {
                    return Err(e);
                }
                std::thread::sleep(Duration::from_millis(100).min(self.limits.retry));
            }
        }
    }

    fn renew(&self, held: &mut Held) -> Result<()> {
        if !self.stale(held) {
            let now = clock();
            if now >= held.retry_at && now.saturating_sub(held.since) >= self.limits.refresh {
                let old = held.since;
                match self.write(held) {
                    // The old lock must have been valid until the new one existed.
                    Ok(()) => held.sure = clock().saturating_sub(old) < self.limits.stale,
                    Err(e) if !self.store.alive() => return Err(e),
                    // The old lock is still valid.
                    Err(_) => held.retry_at = clock() + self.limits.retry,
                }
            }
        }
        while self.stale(held) || self.files.lock().unwrap().compare {
            if self.stale(held) {
                held.sure = false;
                self.write(held)?;
                std::thread::sleep(WAIT_BEFORE_CHECK);
                self.check_others(held.id.as_deref())?;
                held.sure = true;
                let mut f = self.files.lock().unwrap();
                f.round += 1;
                f.compare = true;
            }
            let expected = {
                let mut f = self.files.lock().unwrap();
                f.compare = false;
                f.expected.clone()
            };
            let found = self.list_files().inspect_err(|_| self.files.lock().unwrap().compare = true)?;
            let gone = expected.difference(&found).count();
            if gone > 0 {
                return Err(Changed(gone).into());
            }
        }
        Ok(())
    }

    /// Writes a pack with `write`. A prune can remove a pack that was written just before the lock was
    /// taken again, so such a pack is compared before an index names it.
    pub fn write_pack<E>(&self, id: &str, write: impl FnOnce() -> Result<(), E>) -> Result<(), E> {
        let round = self.round();
        write()?;
        self.expect(round, [id.to_string()]);
        Ok(())
    }

    /// Writes an index or snapshot with `write` while the lock is valid. When the lock was stale by the
    /// end, everything is checked again, and `undo` removes the file if that fails. Ends the process when
    /// the lock cannot be made valid: rustic would report the error once per file and continue.
    pub fn write_guarded<E>(&self, index: Option<&str>, write: impl FnOnce() -> Result<(), E>, undo: impl FnOnce()) -> Result<(), E> {
        let mut held = self.gate.lock().unwrap();
        if let Err(e) = self.ensure(&mut held) {
            self.fail(&mut held, &e);
        }
        write()?;
        if let Some(id) = index {
            _ = self.files.lock().unwrap().expected.insert(id.to_string());
        }
        if self.stale(&held)
            && let Err(e) = self.ensure(&mut held)
        {
            undo();
            self.fail(&mut held, &e);
        }
        Ok(())
    }

    /// Removes the lock and ends the process. The gate is held, so nothing is half done.
    fn fail(&self, held: &mut Held, e: &anyhow::Error) -> ! {
        // A signal asked the run to stop first, so it ends as a stopped run.
        let code = if self.stopping() { 130 } else if must_restart(e) { 11 } else { 1 };
        self.stop.store(true, Ordering::SeqCst);
        self.remove(held);
        eprintln!("nl-engine: {e:#}");
        std::process::exit(code);
    }

    fn remove(&self, held: &mut Held) {
        if let Some(id) = held.id.take()
            && self.store.alive()
        {
            _ = self.store.remove(&path(&id));
        }
    }

    /// Stops refreshing and removes the lock file. Errors are ignored: a lock left behind is
    /// stale once this process has exited, and `restic unlock` removes it. While the result is kept, no
    /// index or snapshot can be written.
    pub fn release(&self) -> Option<Released<'_>> {
        self.stop.store(true, Ordering::SeqCst);
        let mut held = self.gate_within(RELEASE_WAIT)?;
        self.remove(&mut held);
        Some(Released { _gate: held })
    }

    fn gate_within(&self, limit: Duration) -> Option<MutexGuard<'_, Held>> {
        let started = Instant::now();
        loop {
            match self.gate.try_lock() {
                Ok(g) => return Some(g),
                Err(TryLockError::WouldBlock) if started.elapsed() < limit => std::thread::sleep(Duration::from_millis(20)),
                Err(_) => return None,
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use std::collections::BTreeMap;

    use anyhow::bail;

    use super::*;

    #[derive(Default)]
    struct Mem {
        files: Mutex<BTreeMap<String, Vec<u8>>>,
        /// This many listings of packs fail.
        failing: Mutex<u32>,
        /// Reading this lock fails. With true, its owner replaces it by `locks/other` at that moment.
        unreadable: Mutex<Option<(String, bool)>>,
    }

    impl Mem {
        fn put(&self, p: &str) {
            _ = self.files.lock().unwrap().insert(p.into(), Vec::new());
        }
        fn drop_file(&self, p: &str) {
            assert!(self.files.lock().unwrap().remove(p).is_some());
        }
        fn put_lock(&self, exclusive: bool, time: &str) {
            let l = LockFile { time: time.into(), exclusive, hostname: "b".into(), username: "u".into(), pid: 1, uid: 0, gid: 0 };
            _ = self.files.lock().unwrap().insert("locks/other".into(), serde_json::to_vec(&l).unwrap());
        }
        fn count(&self, dir: &str) -> usize {
            self.files.lock().unwrap().keys().filter(|k| k.starts_with(dir)).count()
        }
    }

    impl Store for Mem {
        fn list(&self, dir: &str) -> Result<Vec<String>> {
            Ok(self.files.lock().unwrap().keys().filter_map(|k| k.strip_prefix(&format!("{dir}/"))).map(str::to_string).collect())
        }
        fn list_packs(&self) -> Result<Vec<String>> {
            let mut n = self.failing.lock().unwrap();
            if *n > 0 {
                *n -= 1;
                bail!("not ready");
            }
            self.list("data")
        }
        fn read(&self, path: &str) -> Result<Vec<u8>> {
            if let Some((p, replaced)) = self.unreadable.lock().unwrap().clone()
                && p == path
            {
                if replaced {
                    self.drop_file(path);
                    self.put_lock(true, "2020-01-01T00:00:00Z");
                }
                bail!("cannot read");
            }
            self.files.lock().unwrap().get(path).cloned().context("missing")
        }
        fn write(&self, path: &str, data: &[u8]) -> Result<()> {
            _ = self.files.lock().unwrap().insert(path.into(), data.to_vec());
            Ok(())
        }
        fn remove(&self, path: &str) -> Result<()> {
            _ = self.files.lock().unwrap().remove(path);
            Ok(())
        }
    }

    struct Plain;
    impl Codec for Plain {
        fn encode(&self, data: &[u8]) -> Result<Vec<u8>> {
            Ok(data.to_vec())
        }
        fn decode(&self, data: &[u8]) -> Result<Vec<u8>> {
            Ok(data.to_vec())
        }
    }

    fn locked() -> (Arc<Mem>, Lock) {
        let m = Arc::new(Mem::default());
        m.put("data/p1");
        m.put("index/i1");
        let limits = Limits { retry: Duration::from_millis(5), ..Limits::default() };
        let l = Lock::take(m.clone(), Arc::new(Plain), limits).unwrap();
        assert_eq!(l.start().unwrap().len(), 1);
        _ = l.list_index(|| m.list("index"), Clone::clone).unwrap();
        (m, l)
    }

    /// As if the lock was last written this long ago.
    fn age(l: &Lock, by: Duration) {
        l.gate.lock().unwrap().since = clock().saturating_sub(by);
    }

    fn sleep_long(l: &Lock) {
        l.gate.lock().unwrap().since = Duration::ZERO;
        assert!(l.stale(&l.gate.lock().unwrap()));
    }

    impl Lock {
        /// One attempt after a long sleep.
        fn renew_stale(&self) -> Result<()> {
            sleep_long(self);
            self.renew(&mut self.gate.lock().unwrap())
        }
    }

    fn ensure(l: &Lock) -> Result<()> {
        l.ensure(&mut l.gate.lock().unwrap())
    }

    fn pack(m: &Mem, l: &Lock, id: &str) {
        l.write_pack(id, || { m.put(&format!("data/{id}")); Ok::<_, ()>(()) }).unwrap();
    }

    #[test]
    fn refreshes_when_due() {
        let (m, l) = locked();
        let first = l.gate.lock().unwrap().id.clone();
        ensure(&l).unwrap();
        assert_eq!(l.gate.lock().unwrap().id, first);
        age(&l, Duration::from_secs(301));
        ensure(&l).unwrap();
        assert_ne!(l.gate.lock().unwrap().id, first);
        assert_eq!(m.count("locks/"), 1);
        assert_eq!(l.files.lock().unwrap().round, 0);
    }

    #[test]
    fn continues_after_sleep_when_nothing_is_gone() {
        let (m, l) = locked();
        pack(&m, &l, "p2");
        sleep_long(&l);
        m.put("data/from-elsewhere");
        ensure(&l).unwrap();
        assert!(!l.stale(&l.gate.lock().unwrap()));
        assert_eq!(m.count("locks/"), 1);
    }

    #[test]
    fn stops_when_a_file_is_gone() {
        for gone in ["data/p1", "data/p2", "index/i1"] {
            let (m, l) = locked();
            pack(&m, &l, "p2");
            sleep_long(&l);
            m.drop_file(gone);
            assert!(must_restart(&ensure(&l).unwrap_err()), "{gone}");
        }
    }

    #[test]
    fn stops_for_any_exclusive_lock() {
        for time in [rustic_core::jiff::Timestamp::now().to_string(), "2020-01-01T00:00:00Z".into()] {
            let (m, l) = locked();
            m.put_lock(true, &time);
            sleep_long(&l);
            assert!(must_restart(&ensure(&l).unwrap_err()));
            assert!(Lock::take(m, Arc::new(Plain), Limits::default()).is_err());
        }
        let (m, l) = locked();
        m.put_lock(false, "2020-01-01T00:00:00Z");
        sleep_long(&l);
        ensure(&l).unwrap();
    }

    #[test]
    fn retries_a_passing_error() {
        let (m, l) = locked();
        *m.failing.lock().unwrap() = 3;
        sleep_long(&l);
        ensure(&l).unwrap();
        // The comparison is not forgotten when the listing fails.
        *m.failing.lock().unwrap() = 1;
        sleep_long(&l);
        m.drop_file("data/p1");
        assert!(must_restart(&ensure(&l).unwrap_err()));
    }

    #[test]
    fn compares_a_pack_that_was_in_flight() {
        let (m, l) = locked();
        l.write_pack("p2", || {
            sleep_long(&l);
            ensure(&l)
        })
        .unwrap();
        // The pack was written before the sleep and pruned during it.
        assert!(must_restart(&ensure(&l).unwrap_err()));
        assert_eq!(m.count("data/"), 1);
    }

    #[test]
    fn checks_again_after_a_guarded_write() {
        let (m, l) = locked();
        l.write_guarded(Some("i2"), || { m.put("index/i2"); Ok::<_, ()>(()) }, || panic!("no undo")).unwrap();
        assert!(l.files.lock().unwrap().expected.contains("i2"));
        assert_eq!(l.files.lock().unwrap().round, 0);
    }

    #[test]
    fn a_lock_replaced_while_it_is_read_is_found() {
        let (m, l) = locked();
        m.put("locks/old");
        *m.unreadable.lock().unwrap() = Some(("locks/old".into(), true));
        assert!(must_restart(&l.renew_stale().unwrap_err()));
    }

    #[test]
    fn an_unreadable_lock_is_not_ignored() {
        let (m, l) = locked();
        m.put("locks/old");
        *m.unreadable.lock().unwrap() = Some(("locks/old".into(), false));
        let e = l.renew_stale().unwrap_err();
        assert!(!must_restart(&e), "it is tried again");
        *m.unreadable.lock().unwrap() = None;
        l.renew_stale().unwrap();
        // At the start the error ends the run and leaves no lock.
        *m.unreadable.lock().unwrap() = Some(("locks/old".into(), false));
        let before = m.count("locks/");
        assert!(Lock::take(m.clone(), Arc::new(Plain), Limits::default()).is_err());
        assert_eq!(m.count("locks/"), before);
    }

    #[test]
    fn an_index_file_that_came_later_is_expected() {
        let (m, l) = locked();
        m.put("index/i2");
        _ = l.list_index(|| m.list("index"), Clone::clone).unwrap();
        sleep_long(&l);
        m.drop_file("index/i2");
        assert!(must_restart(&l.restart_reason().unwrap()));
    }

    #[test]
    fn a_failed_run_restarts_only_when_files_are_gone() {
        let (_, l) = locked();
        assert!(l.restart_reason().is_none());
        sleep_long(&l);
        assert!(l.restart_reason().is_none());
    }

    #[test]
    fn no_index_is_written_after_release() {
        let (m, l) = locked();
        let released = l.release();
        assert!(released.is_some() && l.gate.try_lock().is_err());
        assert_eq!(m.count("locks/"), 0);
    }

    #[test]
    fn json_matches_restic() {
        let l = LockFile { time: "2024-01-01T00:00:00Z".into(), exclusive: true, hostname: "h".into(), username: "u".into(), pid: 7, uid: 0, gid: 20 };
        assert_eq!(
            serde_json::to_string(&l).unwrap(),
            r#"{"time":"2024-01-01T00:00:00Z","exclusive":true,"hostname":"h","username":"u","pid":7,"gid":20}"#
        );
    }
}
