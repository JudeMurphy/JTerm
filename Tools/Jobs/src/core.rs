//! Opt-in JCore v1 ABI. A Core stays on its caller's thread, with one session per project.
use serde_json::Value;
use std::{
    ffi::{CStr, CString, c_char, c_void},
    io,
    os::unix::ffi::OsStrExt,
    path::Path,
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

impl Core {
    /// The startup path must name a trusted JCore library. Loading it executes native code.
    pub fn open(path: &Path) -> io::Result<Self> {
        if !path.is_absolute() {
            return Err(io::Error::other("JCore requires an absolute library path"));
        }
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
