//! Installed JCore v1 ABI. A Core stays on its caller's thread, with one session per project.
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

pub struct Core {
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
            meta.is_file()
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

impl Core {
    /// Loading a library executes native code. Only the host names one at startup.
    pub fn discover(chosen: Option<&Path>) -> io::Result<Option<Self>> {
        if let Some(path) = chosen {
            if !path.is_absolute() {
                return Err(io::Error::other("JCore requires an absolute library path"));
            }
            return Self::open(path).map(Some);
        }
        // SAFETY: reading process identities has no preconditions.
        let (uid, euid) = unsafe { (libc::getuid(), libc::geteuid()) };
        // A missing file can skip directory services. HOME never authorizes a load.
        let absent = std::env::var_os("HOME").is_some_and(|home| {
            let home = Path::new(&home);
            home.is_absolute() && matches!(home.join(LIBRARY).try_exists(), Ok(false))
        });
        let installed = if absent
            || uid != euid
            || std::env::vars_os().any(|(key, _)| key.as_bytes().starts_with(b"DYLD_"))
        {
            None
        } else {
            account_home(uid).and_then(|home| installed_path(&home, uid))
        };
        installed.as_deref().map(Self::open).transpose()
    }

    fn open(path: &Path) -> io::Result<Self> {
        let path = CString::new(path.as_os_str().as_bytes())?;
        // SAFETY: A trusted JCore v1 library implements these C function signatures.
        // Keep the handle alive until after the session is closed.
        unsafe {
            let handle = libc::dlopen(path.as_ptr(), libc::RTLD_LOCAL | libc::RTLD_NOW);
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
            Ok(Self {
                _library: library,
                session,
                read,
                free,
                close,
            })
        }
    }

    pub fn read(&mut self, request: &Value) -> io::Result<Value> {
        let input = CString::new(serde_json::to_vec(request)?)?;
        // SAFETY: Exclusive access to the live session, one free for each response.
        unsafe {
            let out = (self.read)(self.session, input.as_ptr());
            if out.is_null() {
                return Err(io::Error::other("JCore read failed"));
            }
            let answer = serde_json::from_slice(CStr::from_ptr(out).to_bytes());
            (self.free)(out);
            Ok(answer?)
        }
    }
}

impl Drop for Core {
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
}
