use super::*;
use crate::storage::{StoreState, stage_checkpoint};
use std::{
    io::Write,
    os::unix::fs::{PermissionsExt, symlink},
    path::PathBuf,
    process::Command,
};

fn fixture() -> (tempfile::TempDir, PathBuf, PathBuf, Vec<u8>) {
    let root = tempfile::tempdir().unwrap();
    fs::set_permissions(root.path(), fs::Permissions::from_mode(0o700)).unwrap();
    let target = root.path().join("record.json");
    let temp = root.path().join(".stage.tmp");
    let old = vec![b'a'; MIN_SIZE + BLOCK];
    new_checkpoint_file(&target)
        .unwrap()
        .write_all(&old)
        .unwrap();
    (root, target, temp, old)
}

#[test]
fn compare_the_private_clone_and_reject_an_unstable_read() {
    let (root, target, temp, old) = fixture();
    let source = File::open(&target).unwrap();
    let dir = File::open(root.path()).unwrap();
    let Some(stage) = open_clone(&source, &dir, c".stage.tmp").unwrap() else {
        return;
    }; // non-cloning volume
    // The live file matches the desired bytes; these *stage* bytes do not.
    stage.write_all_at(b"different", BLOCK as u64 - 2).unwrap();
    patch(&stage, &stage.metadata().unwrap(), &old).unwrap();
    assert!(fs::read(&temp).unwrap() == old);
    let before = stage.metadata().unwrap();
    stage.write_all_at(b"changed", 0).unwrap();
    stage.set_modified(SystemTime::UNIX_EPOCH).unwrap();
    assert!(patch(&stage, &before, &old).is_err());
    assert!(fs::read(&target).unwrap() == old);
    assert_eq!(
        open_clone(&source, &dir, c".stage.tmp").unwrap_err().kind(),
        io::ErrorKind::AlreadyExists
    );
    assert!(fs::read(temp).unwrap().starts_with(b"changed"));
}

#[test]
fn nonstandard_metadata_uses_fresh_create_semantics_and_links_are_never_patched() {
    for kind in [
        "hardlink",
        "mode",
        "xattr",
        "acl",
        "inherited-acl",
        "symlink",
    ] {
        let (root, target, temp, old) = fixture();
        let alias = root.path().join("alias");
        match kind {
            "hardlink" => fs::hard_link(&target, &alias).unwrap(),
            "mode" => fs::set_permissions(&target, fs::Permissions::from_mode(0o644)).unwrap(),
            "xattr" => assert!(
                Command::new("/usr/bin/xattr")
                    .args(["-w", "test.checkpoint", "old"])
                    .arg(&target)
                    .status()
                    .unwrap()
                    .success()
            ),
            "acl" => assert!(
                Command::new("/bin/chmod")
                    .args(["+a", "everyone deny execute"])
                    .arg(&target)
                    .status()
                    .unwrap()
                    .success()
            ),
            "inherited-acl" => assert!(
                Command::new("/bin/chmod")
                    .args(["+a", "everyone allow readattr,file_inherit"])
                    .arg(root.path())
                    .status()
                    .unwrap()
                    .success()
            ),
            "symlink" => {
                fs::rename(&target, &alias).unwrap();
                symlink(&alias, &target).unwrap();
            }
            _ => unreachable!(),
        }
        let new = vec![b'z'; MIN_SIZE];
        if kind == "symlink" {
            assert!(stage_checkpoint(&target, &temp, &new).is_err());
            assert!(!temp.exists());
            assert!(fs::read(alias).unwrap() == old);
            continue;
        }
        assert!(
            try_stage(
                &target,
                &fs::symlink_metadata(&target).unwrap(),
                &temp,
                &new
            )
            .unwrap()
            .is_none()
        );
        let full = stage_checkpoint(&target, &temp, &new).unwrap();
        assert_eq!(full.metadata().unwrap().mode() & 0o7777, 0o600);
        assert_eq!(plain_metadata(&full).unwrap(), kind != "inherited-acl");
        assert!(fs::read(&temp).unwrap() == new);
        assert!(fs::read(&target).unwrap() == old);
    }
}

#[test]
fn losing_ownership_or_stage_identity_before_rename_never_publishes() {
    for lose_lock in [true, false] {
        let (root, target, temp, old) = fixture();
        let lock = root.path().join(".lock");
        fs::create_dir(&lock).unwrap();
        let state = StoreState {
            root: root.path().into(),
            identity: lock.metadata().unwrap(),
            closed: false,
        };
        let staged = stage_checkpoint(&target, &temp, &vec![b'z'; MIN_SIZE]).unwrap();
        if lose_lock {
            fs::rename(&lock, root.path().join("old-lock")).unwrap();
            fs::create_dir(&lock).unwrap();
        } else {
            fs::remove_file(&temp).unwrap();
            fs::write(&temp, b"not our stage").unwrap();
        }
        assert!(state.publish_checkpoint(staged, &temp, &target).is_err());
        assert!(fs::read(&target).unwrap() == old);
        if lose_lock {
            assert!(!temp.exists());
        } else {
            assert_eq!(fs::read(temp).unwrap(), b"not our stage");
        }
    }
}

#[test]
fn restrictive_umask_and_partial_growth_failure() {
    // Both umask and RLIMIT_FSIZE affect the entire process; isolate this test.
    const CHILD: &str = "EXEC_TEST_CHECKPOINT_LIMIT_CHILD";
    if std::env::var_os(CHILD).is_none() {
        assert!(Command::new(std::env::current_exe().unwrap())
            .args(["--exact", "storage::checkpoint_clone::tests::restrictive_umask_and_partial_growth_failure", "--nocapture"])
            .env_clear().env(CHILD, "1").status().unwrap().success());
        return;
    }
    let (_root, target, temp, old) = fixture();
    let mut grow = old.clone();
    grow[0] = b'b'; // a permitted write before the disallowed extension
    grow.extend_from_slice(b"more");
    let mask = unsafe { libc::umask(0o200) };
    let staged = stage_checkpoint(&target, &temp, &grow).unwrap();
    assert_eq!(staged.metadata().unwrap().mode() & 0o777, 0o400);
    fs::remove_file(&temp).unwrap();
    unsafe {
        libc::umask(mask);
    }
    let limit = libc::rlimit {
        rlim_cur: old.len() as _,
        rlim_max: old.len() as _,
    };
    unsafe {
        libc::signal(libc::SIGXFSZ, libc::SIG_IGN);
        assert_eq!(libc::setrlimit(libc::RLIMIT_FSIZE, &limit), 0);
    }
    assert!(stage_checkpoint(&target, &temp, &grow).is_err());
    assert!(!temp.exists());
    assert!(fs::read(target).unwrap() == old);
}
