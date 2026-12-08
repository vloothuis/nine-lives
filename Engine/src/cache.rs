//! Removes cached packs that are no longer in the repository.
//!
//! rustic only does this during `check`, and Nine Lives prunes with restic, so without this the cache
//! keeps every tree pack that prune has removed or repacked.

use std::{collections::HashSet, fs, io, path::Path};

/// What a trim removed.
#[derive(Debug, Default, PartialEq, Eq)]
pub struct Trimmed {
    pub files: usize,
    pub bytes: u64,
}

/// Deletes every pack in `<repo_cache>/data/<xx>/` whose name is not in `packs` (lowercase hex IDs).
///
/// Only regular files with a 64-hex name in a matching two-letter folder are touched; links are never
/// followed. An empty `packs` deletes nothing, because a repository always has packs.
pub fn trim(repo_cache: &Path, packs: &HashSet<String>) -> io::Result<Trimmed> {
    let mut done = Trimmed::default();
    if packs.is_empty() {
        return Ok(done);
    }
    let data = repo_cache.join("data");
    let dirs = match fs::read_dir(&data) {
        Ok(d) => d,
        Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(done),
        Err(e) => return Err(e),
    };
    for dir in dirs {
        let dir = dir?;
        let prefix = dir.file_name();
        let Some(prefix) = prefix.to_str().filter(|p| p.len() == 2 && is_hex(p)) else { continue };
        if !dir.file_type()?.is_dir() {
            continue;
        }
        for file in fs::read_dir(dir.path())? {
            let file = file?;
            let name = file.file_name();
            let Some(name) = name.to_str().filter(|n| n.len() == 64 && is_hex(n) && n.starts_with(prefix)) else {
                continue;
            };
            if packs.contains(name) {
                continue;
            }
            let meta = file.metadata()?; // DirEntry::metadata does not follow links.
            if !meta.file_type().is_file() {
                continue;
            }
            match fs::remove_file(file.path()) {
                Ok(()) => {
                    done.files += 1;
                    done.bytes += meta.len();
                }
                Err(e) if e.kind() == io::ErrorKind::NotFound => {}
                Err(e) => return Err(e),
            }
        }
    }
    Ok(done)
}

fn is_hex(s: &str) -> bool {
    s.bytes().all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::path::PathBuf;

    fn temp() -> PathBuf {
        let d = std::env::temp_dir().join(format!("nl-cache-{}-{:?}", std::process::id(), std::thread::current().id()));
        let _ = fs::remove_dir_all(&d);
        fs::create_dir_all(&d).unwrap();
        d
    }

    fn id(c: char) -> String {
        std::iter::repeat_n(c, 64).collect()
    }

    fn put(root: &Path, name: &str, len: usize) -> PathBuf {
        let p = root.join("data").join(&name[..2]).join(name);
        fs::create_dir_all(p.parent().unwrap()).unwrap();
        fs::write(&p, vec![0u8; len]).unwrap();
        p
    }

    #[test]
    fn removes_only_packs_missing_from_the_repository() {
        let root = temp();
        let keep = put(&root, &id('a'), 10);
        let stale = put(&root, &id('b'), 20);
        let other = root.join("data/bb/not-a-pack");
        fs::write(&other, b"x").unwrap();
        let index = root.join("index/cc").join(id('c'));
        fs::create_dir_all(index.parent().unwrap()).unwrap();
        fs::write(&index, b"x").unwrap();

        let packs = HashSet::from([id('a')]);
        assert_eq!(trim(&root, &packs).unwrap(), Trimmed { files: 1, bytes: 20 });
        assert!(keep.exists());
        assert!(!stale.exists());
        assert!(other.exists());
        assert!(index.exists());
        fs::remove_dir_all(&root).unwrap();
    }

    #[test]
    fn empty_list_deletes_nothing() {
        let root = temp();
        let p = put(&root, &id('d'), 5);
        assert_eq!(trim(&root, &HashSet::new()).unwrap(), Trimmed::default());
        assert!(p.exists());
        fs::remove_dir_all(&root).unwrap();
    }

    #[test]
    fn does_not_follow_links() {
        let root = temp();
        let outside = root.join("outside");
        fs::create_dir_all(&outside).unwrap();
        let target = outside.join("victim");
        fs::write(&target, b"x").unwrap();
        let link = root.join("data/ee").join(id('e'));
        fs::create_dir_all(link.parent().unwrap()).unwrap();
        std::os::unix::fs::symlink(&target, &link).unwrap();
        // A linked prefix folder is skipped too.
        std::os::unix::fs::symlink(&outside, root.join("data/ff")).unwrap();
        fs::write(outside.join(id('f')), b"x").unwrap();

        let packs = HashSet::from([id('a')]);
        assert_eq!(trim(&root, &packs).unwrap(), Trimmed::default());
        assert!(target.exists());
        assert!(link.symlink_metadata().is_ok());
        assert!(outside.join(id('f')).exists());
        fs::remove_dir_all(&root).unwrap();
    }

    #[test]
    fn missing_cache_is_fine() {
        let root = temp();
        assert_eq!(trim(&root.join("nope"), &HashSet::from([id('a')])).unwrap(), Trimmed::default());
        fs::remove_dir_all(&root).unwrap();
    }
}
