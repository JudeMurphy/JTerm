//! Installed JCore v1 ABI. A Core stays on its caller's thread, with one session per project.
#[cfg(test)]
use serde_json::Value;
use std::{
    ffi::{CStr, CString, OsStr, c_char, c_void},
    io,
    os::unix::{ffi::OsStrExt, fs::MetadataExt},
    path::{Path, PathBuf},
};

type Open = unsafe extern "C" fn() -> *mut c_void;
type Read = unsafe extern "C" fn(*mut c_void, *const c_char) -> *mut c_char;
type Free = unsafe extern "C" fn(*mut c_char);
type Close = unsafe extern "C" fn(*mut c_void);

struct Library(*mut c_void);
impl Drop for Library {
    fn drop(&mut self) {
        // SAFETY: The owner drops the session before this library.
        unsafe { libc::dlclose(self.0) };
    }
}

pub enum Core {
    Pending(
        libc::uid_t,
        Option<std::thread::JoinHandle<Option<PathBuf>>>,
    ),
    Loaded(Session),
    Failed,
}

pub struct Session {
    _library: Library,
    session: *mut c_void,
    read: Read,
    free: Free,
    close: Close,
}

const LIBRARY: &str = ".local/lib/libjcore.dylib";

// Resolve the account home independently of HOME, argv, and the project.
fn account_home(uid: libc::uid_t) -> Option<PathBuf> {
    let mut entry = std::mem::MaybeUninit::uninit();
    let mut buf = [0; 16384];
    let mut result = std::ptr::null_mut();
    // SAFETY: getpwuid_r writes into our buffer. Copy pw_dir before dropping it.
    unsafe {
        if libc::getpwuid_r(
            uid,
            entry.as_mut_ptr(),
            buf.as_mut_ptr(),
            buf.len(),
            &mut result,
        ) != 0
            || result.is_null()
            || (*result).pw_dir.is_null()
        {
            return None;
        }
        let bytes = CStr::from_ptr((*result).pw_dir).to_bytes();
        Some(PathBuf::from(OsStr::from_bytes(bytes)))
    }
}

fn installed_path(home: &Path, uid: libc::uid_t) -> Option<PathBuf> {
    let file = home.join(LIBRARY);
    if !home.is_absolute() {
        return None;
    }
    for path in file.ancestors() {
        let meta = path.symlink_metadata().ok()?;
        let expected_type = if path == file {
            meta.is_file() && meta.uid() == uid
        } else {
            meta.is_dir()
        };
        if !expected_type || (meta.uid() != uid && meta.uid() != 0) || meta.mode() & 0o022 != 0 {
            return None;
        }
        if path == home {
            break;
        }
    }
    Some(file)
}

#[cfg(any(test, target_os = "macos"))]
fn preflight(mut check: impl FnMut() -> bool) -> bool {
    // Concurrent first loads can transiently fail. Only recheck the same pinned descriptor.
    (0..3).any(|attempt| {
        if attempt != 0 {
            std::thread::yield_now();
        }
        check()
    })
}

impl Core {
    /// Loading a library executes native code. Only the host names one at startup.
    pub fn discover(chosen: Option<&Path>) -> io::Result<Option<Self>> {
        if let Some(path) = chosen {
            if !path.is_absolute() {
                return Err(io::Error::other("JCore requires an absolute library path"));
            }
            return Self::open(path, false).map(Some);
        }
        // SAFETY: reading process identities has no preconditions.
        let (uid, euid, gid, egid) = unsafe {
            (
                libc::getuid(),
                libc::geteuid(),
                libc::getgid(),
                libc::getegid(),
            )
        };
        // A missing file can skip directory services. HOME never authorizes a load.
        let absent = std::env::var_os("HOME").is_some_and(|home| {
            let home = Path::new(&home);
            home.is_absolute() && matches!(home.join(LIBRARY).try_exists(), Ok(false))
        });
        if absent
            || uid != euid
            || gid != egid
            || std::env::vars_os().any(|(key, _)| key.as_bytes().starts_with(b"DYLD_"))
        {
            return Ok(None);
        }
        Ok(Some(Self::Pending(uid, None)))
    }

    fn installed(home: &Path, uid: libc::uid_t) -> Option<Self> {
        let path = installed_path(home, uid)?;
        Self::open(&path, true).ok()
    }

    fn open(path: &Path, installed: bool) -> io::Result<Self> {
        #[cfg(target_os = "macos")]
        let (_pinned, path, flags) = {
            use std::{
                fs::File,
                os::{fd::AsRawFd, unix::fs::OpenOptionsExt},
            };
            unsafe extern "C" {
                fn dlopen_preflight(path: *const c_char) -> bool;
            }
            // Explicit paths are approved by the host. Automatic selection must
            // also reject symlinks anywhere above the file.
            let nofollow = if installed {
                libc::O_NOFOLLOW_ANY
            } else {
                libc::O_NOFOLLOW
            };
            let file = File::options()
                .read(true)
                .custom_flags(nofollow | libc::O_NONBLOCK | libc::O_NOCTTY)
                .open(path)
                .map_err(|err| io::Error::new(err.kind(), format!("{}: {err}", path.display())))?;
            let meta = file.metadata()?;
            // SAFETY: getuid has no preconditions.
            let uid = unsafe { libc::getuid() };
            if !meta.is_file()
                || (meta.uid() != uid && (installed || meta.uid() != 0))
                || meta.mode() & 0o022 != 0
            {
                return Err(io::Error::other("untrusted JCore library"));
            }
            let fd = CString::new(format!("/dev/fd/{}", file.as_raw_fd()))?;
            // SAFETY: the descriptor stays open through dlopen. Preflight
            // checks the platform and dependencies without calling initializers.
            if !preflight(|| unsafe { dlopen_preflight(fd.as_ptr()) }) {
                return Err(io::Error::other("expected a loadable native JCore library"));
            }
            (file, fd, libc::RTLD_FIRST)
        };
        #[cfg(not(target_os = "macos"))]
        let (path, flags) = {
            if installed {
                return Err(io::Error::other("requires Mach-O preflight"));
            }
            (CString::new(path.as_os_str().as_bytes())?, 0)
        };
        // SAFETY: A trusted JCore v1 library implements these C function signatures.
        // Keep the handle alive until after the session is closed.
        unsafe {
            let handle = libc::dlopen(path.as_ptr(), libc::RTLD_LOCAL | libc::RTLD_NOW | flags);
            if handle.is_null() {
                let err = libc::dlerror();
                return Err(io::Error::other(if err.is_null() {
                    "could not load JCore".to_owned()
                } else {
                    CStr::from_ptr(err).to_string_lossy().into_owned()
                }));
            }
            let library = Library(handle);
            let symbol = |name: &CStr| {
                let addr = libc::dlsym(handle, name.as_ptr());
                if addr.is_null() {
                    Err(io::Error::other(format!("missing JCore symbol {name:?}")))
                } else {
                    Ok(addr)
                }
            };
            let open = std::mem::transmute::<*mut c_void, Open>(symbol(c"jcore_open_v1")?);
            let read = std::mem::transmute::<*mut c_void, Read>(symbol(c"jcore_read_v1")?);
            let free = std::mem::transmute::<*mut c_void, Free>(symbol(c"jcore_free_v1")?);
            let close = std::mem::transmute::<*mut c_void, Close>(symbol(c"jcore_close_v1")?);
            let session = open();
            if session.is_null() {
                return Err(io::Error::other("JCore could not open this directory"));
            }
            Ok(Self::Loaded(Session {
                _library: library,
                session,
                read,
                free,
                close,
            }))
        }
    }

    // Only directory services can overlap a launch. Keep native code on the runner thread.
    pub fn lookup(&mut self) {
        if let Self::Pending(uid, slot @ None) = self {
            let uid = *uid;
            *slot = std::thread::Builder::new()
                .spawn(move || account_home(uid))
                .ok();
        }
    }

    #[cfg(test)]
    pub fn read(&mut self, request: Vec<u8>) -> io::Result<Value> {
        self.decode(request, |bytes| serde_json::from_slice(bytes))
    }

    pub fn decode<T>(
        &mut self,
        request: Vec<u8>,
        decode: impl FnOnce(&[u8]) -> serde_json::Result<T>,
    ) -> io::Result<T> {
        if let Self::Pending(uid, lookup) = self {
            let home = match lookup.take() {
                Some(job) => job.join().ok().flatten(),
                None => account_home(*uid),
            };
            // Cache failure too. Never repeat native initializers after a bad ABI.
            *self = home
                .and_then(|dir| Self::installed(&dir, *uid))
                .unwrap_or(Self::Failed);
        }
        match self {
            Self::Loaded(session) => session.read(request, decode),
            _ => Err(io::Error::other("JCore disabled")),
        }
    }
}

impl Session {
    fn read<T>(
        &mut self,
        request: Vec<u8>,
        decode: impl FnOnce(&[u8]) -> serde_json::Result<T>,
    ) -> io::Result<T> {
        let input = CString::new(request)?;
        // SAFETY: Exclusive access to the live session, one free for each response.
        unsafe {
            let out = (self.read)(self.session, input.as_ptr());
            if out.is_null() {
                return Err(io::Error::other("JCore read failed"));
            }
            let answer = decode(CStr::from_ptr(out).to_bytes());
            (self.free)(out);
            Ok(answer?)
        }
    }
}

impl Drop for Session {
    fn drop(&mut self) {
        // SAFETY: Only this value owns the session. Its library is still loaded.
        unsafe { (self.close)(self.session) }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::{PermissionsExt, symlink};

    #[test]
    fn concurrent_first_read_requires_a_successful_preflight() {
        for (answers, allowed, calls) in [
            ([true, false, false], true, 1),
            ([false, true, false], true, 2),
            ([false, false, true], true, 3),
            ([false, false, false], false, 3),
        ] {
            let mut checks = answers.into_iter();
            assert_eq!(preflight(|| checks.next().unwrap()), allowed);
            assert_eq!(checks.len(), 3 - calls);
        }
    }

    #[test]
    fn only_private_installed_library_is_selected() {
        let root = tempfile::tempdir().unwrap();
        let home = root.path();
        let dir = home.join(".local/lib");
        let file = dir.join("libjcore.dylib");
        let uid = home.metadata().unwrap().uid();
        std::fs::create_dir_all(&dir).unwrap();
        let project = home.join("libjcore.dylib");
        std::fs::write(&project, b"").unwrap();
        assert!(installed_path(home, uid).is_none());
        symlink(&project, &file).unwrap();
        assert!(installed_path(home, uid).is_none());
        std::fs::remove_file(&file).unwrap();
        std::fs::write(&file, b"").unwrap();
        assert_eq!(installed_path(home, uid).as_ref(), Some(&file));
        if uid != 0 {
            assert!(installed_path(home, 0).is_none());
        }
        for path in [&file, &dir] {
            let mut p = path.metadata().unwrap().permissions();
            let mode = p.mode();
            p.set_mode(mode | 0o020);
            std::fs::set_permissions(path, p.clone()).unwrap();
            assert!(installed_path(home, uid).is_none());
            p.set_mode(mode);
            std::fs::set_permissions(path, p).unwrap();
        }
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn installed_v1_works_and_invalid_replacement_falls_back() {
        use std::{fs, process::Command};
        let root = tempfile::tempdir().unwrap();
        let home = root.path().canonicalize().unwrap();
        let uid = home.metadata().unwrap().uid();
        let file = home.join(LIBRARY);
        fs::create_dir_all(file.parent().unwrap()).unwrap();
        assert!(Core::installed(&home, uid).is_none());
        let src = home.join("v1.c");
        fs::write(
            &src,
            r#"
            #include <stdio.h>
            __attribute__((constructor)) static void loaded(void) {
                FILE *f = fopen(MARKER, "a");
                if (f) { fputc('L', f); fclose(f); }
            }
            static int handle;
            void *jcore_open_v1(void) { return &handle; }
            char *jcore_read_v1(void *h, const char *req) { return "true"; }
            void jcore_free_v1(char *s) {}
            void jcore_close_v1(void *h) {}
        "#,
        )
        .unwrap();
        // A loadable library with one missing v1 operation must also fall back.
        let marker = home.join("loaded");
        let build = |args: &[&str]| {
            assert!(
                Command::new("/usr/bin/cc")
                    .arg("-dynamiclib")
                    .arg(format!("-DMARKER=\"{}\"", marker.display()))
                    .args(args)
                    .arg(&src)
                    .arg("-o")
                    .arg(&file)
                    .status()
                    .unwrap()
                    .success()
            );
        };
        build(&["-Djcore_close_v1=wrong_version"]);
        let pending = || {
            let dir = home.clone();
            Core::Pending(uid, Some(std::thread::spawn(move || Some(dir))))
        };
        let mut incompatible = pending();
        assert!(!marker.exists());
        for _ in 0..2 {
            assert!(incompatible.read(b"null".to_vec()).is_err());
        }
        assert_eq!(fs::read(&marker).unwrap(), b"L");
        let error = Core::discover(Some(&file)).err().unwrap();
        assert!(error.to_string().contains("jcore_close_v1"));
        fs::remove_file(&file).unwrap();
        build(&["-arch", "x86_64", "-arch", "arm64"]);
        fs::remove_file(&marker).unwrap();
        let mut core = pending();
        assert!(!marker.exists(), "loaded before first read");
        assert_eq!(core.read(b"null".to_vec()).unwrap(), Value::Bool(true));
        let bad = home.join("bad");
        fs::write(&bad, b"invalid").unwrap();
        fs::rename(bad, file).unwrap();
        assert_eq!(core.read(b"null".to_vec()).unwrap(), Value::Bool(true));
        assert_eq!(fs::read(marker).unwrap(), b"L");
        drop(core);
        assert!(Core::installed(&home, uid).is_none());
    }
}
