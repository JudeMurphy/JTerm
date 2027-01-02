//! Replace this process before any shell, PTY, GUI or Rust runtime starts.
#![no_std]
#![no_main]

use core::ffi::{c_char, c_int};

// C entry keeps closed descriptors closed and leaves inherited SIGPIPE alone.
#[link(name = "System")]
unsafe extern "C" {
    fn execv(path: *const c_char, argv: *const *const c_char) -> c_int;
    fn __error() -> *mut c_int;
    fn perror(prefix: *const c_char);
    fn write(fd: c_int, data: *const u8, n: usize) -> isize;
    fn abort() -> !;
}

#[panic_handler]
fn panic(_: &core::panic::PanicInfo) -> ! {
    // SAFETY: never unwind across the C entry point.
    unsafe { abort() }
}

#[unsafe(no_mangle)]
unsafe extern "C" fn main(argc: c_int, argv: *const *const c_char) -> c_int {
    const USAGE: &[u8] = b"usage: jterm-exec /absolute/path/to/program [arg ...]\n";
    // SAFETY: Darwin provides argc valid C strings followed by a null pointer.
    // Shifting by one retains the terminator, including for a single program.
    unsafe {
        if argc == 2 && core::ffi::CStr::from_ptr(*argv.add(1)).to_bytes() == b"--version" {
            let version = concat!("jterm-exec ", env!("JTERM_VERSION"), "\n").as_bytes();
            return if write(1, version.as_ptr(), version.len()) == version.len() as isize {
                0
            } else {
                2
            };
        }
        if argc < 2 || **argv.add(1) != b'/' as c_char {
            write(2, USAGE.as_ptr(), USAGE.len());
            return 2;
        }
        let args = argv.add(1);
        execv(*args, args);
        let errno = *__error();
        perror(c"jterm-exec".as_ptr());
        match errno {
            2 | 20 => 127, // Darwin ENOENT or ENOTDIR
            _ => 126,
        }
    }
}
