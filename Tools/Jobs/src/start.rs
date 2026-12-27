//! Finds the system functions of a program much faster than the loader does.
//!
//! The loader looks for each imported function in all 40 or so parts of libSystem. That is
//! 50,000 instructions for a name and half of the start of a program that uses 180 of them.
//! Here each name has a jump of its own. Before anything else runs, one pass asks for all
//! addresses, first in the part that holds the function today, then in libSystem as a whole.
//! So a function that moves in another version of macOS costs time and nothing else.
//!
//! A function that is missing in the list is imported as usual. The linker drops the names a
//! program does not use. `starts_with_few_imports` in tests/session.rs guards the result.
use std::{
    arch::global_asm,
    ffi::{c_char, c_void},
};

macro_rules! jumps {
    ($($part:literal: $($name:literal)*;)*) => {
        $($(global_asm!(concat!(
            ".section __TEXT,__text,regular,pure_instructions\n",
            ".private_extern _", $name, "\n.globl _", $name, "\n.p2align 2\n_", $name, ":\n",
            "adrp x16, _jump.", $name, "@PAGE\n",
            "ldr x16, [x16, _jump.", $name, "@PAGEOFF]\n",
            "br x16\n",
            ".section __JUMPS,__jumps\n.p2align 3\n_jump.", $name, ":\n",
            ".quad 0\n.quad Lpart.", $name, "\n.quad Lname.", $name, "\n",
            ".section __TEXT,__cstring,cstring_literals\n",
            "Lpart.", $name, ":\n.asciz \"", $part, "\"\n",
            "Lname.", $name, ":\n.asciz \"", $name, "\"\n",
            ".text\n",
        ));)*)*
    };
}

// `dlopen`, `dlsym`, `mprotect`, `write` and `_exit` fill the table, so they stay imports.
jumps! {
    "/usr/lib/system/libsystem_c.dylib":
        "_NSGetArgc" "_NSGetArgv" "_NSGetEnviron" "__assert_rtn" "__maskrune" "__stack_chk_fail"
        "abort" "bzero" "cfmakeraw" "clock_gettime" "closedir" "confstr" "dirfd" "execvp" "exit"
        "fclose" "fdopen$DARWIN_EXTSN" "fdopendir" "fnmatch" "fork" "fprintf" "fputc" "fputs"
        "freelocale" "fwrite" "getcwd" "getenv" "gethostname" "getloadavg" "gettimeofday"
        "gmtime_r" "isatty" "killpg" "localtime_r" "memcmp" "memcpy" "memmove" "memset"
        "memset_pattern16" "newlocale" "opendir" "pause" "posix_spawnp" "raise" "readdir"
        "realpath$DARWIN_EXTSN" "recv" "send" "sigaction" "sigaddset" "sigaltstack"
        "sigemptyset" "sigfillset" "sigismember" "signal" "snprintf" "strcoll_l" "strerror"
        "strerror_r" "strftime" "strlen" "strncmp" "sysconf" "tcgetattr" "tcgetpgrp" "tcsetattr"
        "tcsetpgrp" "ttyname_r" "unsetenv" "vsnprintf" "waitpid";
    "/usr/lib/system/libsystem_kernel.dylib":
        "__error" "access" "chdir" "chroot" "close" "dup" "dup2" "faccessat" "fchdir" "fchmod"
        "fclonefileat" "fcntl" "fgetattrlist" "fgetxattr" "flistxattr" "flock" "fsetattrlist"
        "fstat" "fstatat" "fstatfs" "getegid" "geteuid" "getgid" "getpgid" "getpid" "getppid"
        "getrlimit" "getrusage" "getuid" "ioctl" "kevent" "kill" "kqueue" "lseek" "lstat"
        "mkdir" "mmap" "munmap" "open" "openat" "pathconf" "pipe" "poll"
        "posix_spawn_file_actions_adddup2" "posix_spawn_file_actions_destroy"
        "posix_spawn_file_actions_init" "posix_spawnattr_destroy" "posix_spawnattr_init"
        "posix_spawnattr_setflags" "posix_spawnattr_setpgroup" "posix_spawnattr_setsigdefault"
        "pread" "proc_pidinfo" "read" "readlink" "renameatx_np" "setgid" "setgroups" "setpgid"
        "setrlimit" "setsid" "setuid" "sigpending" "socketpair" "stat" "umask" "unlink"
        "unlinkat" "waitid" "writev";
    "/usr/lib/system/libsystem_pthread.dylib":
        "pthread_attr_destroy" "pthread_attr_init" "pthread_attr_setstacksize"
        "pthread_cond_broadcast" "pthread_cond_destroy" "pthread_cond_signal"
        "pthread_cond_timedwait" "pthread_cond_timedwait_relative_np" "pthread_cond_wait"
        "pthread_create" "pthread_detach" "pthread_get_stackaddr_np" "pthread_get_stacksize_np"
        "pthread_join" "pthread_kill" "pthread_mutex_destroy" "pthread_mutex_init"
        "pthread_mutex_lock" "pthread_mutex_trylock" "pthread_mutex_unlock"
        "pthread_mutexattr_destroy" "pthread_mutexattr_init" "pthread_mutexattr_settype"
        "pthread_self" "pthread_setname_np" "pthread_sigmask" "pthread_threadid_np"
        "sched_yield";
    "/usr/lib/system/libunwind.dylib":
        "_Unwind_Backtrace" "_Unwind_DeleteException" "_Unwind_GetDataRelBase" "_Unwind_GetIP"
        "_Unwind_GetIPInfo" "_Unwind_GetLanguageSpecificData" "_Unwind_GetRegionStart"
        "_Unwind_GetTextRelBase" "_Unwind_RaiseException" "_Unwind_Resume" "_Unwind_SetGR"
        "_Unwind_SetIP";
    "/usr/lib/system/libdyld.dylib":
        "_NSGetExecutablePath" "_dyld_get_image_header" "_dyld_get_image_name"
        "_dyld_get_image_vmaddr_slide" "_dyld_image_count" "_tlv_atexit" "dlclose" "dlerror"
        "dlopen_preflight";
    "/usr/lib/system/libsystem_malloc.dylib":
        "calloc" "free" "malloc" "posix_memalign" "realloc";
    "/usr/lib/system/libdispatch.dylib":
        "dispatch_release" "dispatch_semaphore_create" "dispatch_semaphore_signal"
        "dispatch_semaphore_wait" "dispatch_time";
    "/usr/lib/system/libsystem_m.dylib":
        "exp2" "log10" "log2" "logf" "pow";
    "/usr/lib/system/libcommonCrypto.dylib":
        "CCRandomGenerateBytes" "CC_SHA256_Final" "CC_SHA256_Init" "CC_SHA256_Update";
    "/usr/lib/system/libsystem_info.dylib":
        "getgrgid_r" "getgrouplist" "getpwnam_r" "getpwuid_r";
    "/usr/lib/system/libcopyfile.dylib":
        "fcopyfile";
}

/// libSystem is always there, so nothing is loaded.
const QUIET: i32 = libc::RTLD_LAZY | libc::RTLD_NOLOAD;
/// `RTLD_FIRST`: look in this part only.
const FIRST_ONLY: i32 = 0x100;

#[repr(C)]
struct Jump {
    to: *mut c_void,
    part: *const c_char,
    name: *const c_char,
}

unsafe extern "C" {
    #[link_name = "\u{1}section$start$__JUMPS$__jumps"]
    static mut FIRST: Jump;
    #[link_name = "\u{1}section$end$__JUMPS$__jumps"]
    static mut END: Jump;
}

/// Fills the table and makes it read-only. It has to run before every other initializer.
pub fn find_functions() {
    let (first, end) = (&raw mut FIRST, &raw mut END);
    let (mut at, mut part, mut handle) = (first, std::ptr::null(), std::ptr::null_mut());
    // SAFETY: the linker puts nothing but `Jump`s between the two symbols, no other thread
    // runs yet, and only imported functions are called.
    unsafe {
        while at < end {
            // Equal strings are one string after linking.
            if (*at).part != part {
                part = (*at).part;
                handle = libc::dlopen(part, QUIET | FIRST_ONLY);
            }
            let to = find(handle, (*at).name);
            if to.is_null() {
                stop((*at).name);
            }
            (*at).to = to;
            at = at.add(1);
        }
        let size = end.byte_offset_from(first) as usize;
        if size > 0 && libc::mprotect(first.cast(), size, libc::PROT_READ) != 0 {
            stop(c"mprotect".as_ptr());
        }
    }
}

/// Asks one part of libSystem, then all of it. Null when the function does not exist.
unsafe fn find(part: *mut c_void, name: *const c_char) -> *mut c_void {
    // SAFETY: the caller gives a handle or null, and a name that ends in NUL.
    unsafe {
        let mut to = std::ptr::null_mut();
        if !part.is_null() {
            to = libc::dlsym(part, name);
        }
        if to.is_null() {
            let all = libc::dlopen(c"/usr/lib/libSystem.B.dylib".as_ptr(), QUIET);
            if !all.is_null() {
                to = libc::dlsym(all, name);
            }
        }
        to
    }
}

/// Like the loader, a program without one of its functions does not start.
#[cold]
unsafe fn stop(mut name: *const c_char) -> ! {
    let text = b"system function not found: ";
    // SAFETY: the name ends in NUL, and only imported functions are called.
    unsafe {
        libc::write(2, text.as_ptr().cast(), text.len());
        while *name != 0 {
            libc::write(2, name.cast(), 1);
            name = name.add(1);
        }
        libc::write(2, c"\n".as_ptr().cast(), 1);
        libc::_exit(127)
    }
}

#[test]
fn a_function_is_found_wherever_it_lives() {
    let part = |path: &std::ffi::CStr| unsafe { libc::dlopen(path.as_ptr(), QUIET | FIRST_ONLY) };
    let (kernel, math) = (
        part(c"/usr/lib/system/libsystem_kernel.dylib"),
        part(c"/usr/lib/system/libsystem_m.dylib"),
    );
    assert!(!kernel.is_null() && !math.is_null());
    let open = unsafe { libc::dlsym(libc::RTLD_DEFAULT, c"open".as_ptr()) };
    // In its part, in another part and in a part that this macOS does not have.
    for part in [kernel, math, part(c"/usr/lib/system/none.dylib")] {
        assert_eq!(unsafe { find(part, c"open".as_ptr()) }, open);
        assert!(unsafe { find(part, c"no_such_function".as_ptr()) }.is_null());
    }
    // The table is full and can no longer change.
    let (mut at, end) = (&raw const FIRST, &raw const END);
    assert!(at < end);
    while at < end {
        unsafe {
            let real = libc::dlsym(libc::RTLD_DEFAULT, (*at).name);
            assert_eq!((*at).to, real, "{:?}", std::ffi::CStr::from_ptr((*at).name));
            at = at.add(1);
        }
    }
    let child = unsafe { libc::fork() };
    if child == 0 {
        unsafe {
            (&raw mut (*(&raw mut FIRST)).to).write_volatile(std::ptr::null_mut());
            libc::_exit(0)
        }
    }
    let mut status = 0;
    assert_eq!(unsafe { libc::waitpid(child, &mut status, 0) }, child);
    assert!(libc::WIFSIGNALED(status), "the table is writable");
}
