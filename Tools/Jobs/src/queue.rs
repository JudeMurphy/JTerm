//! One macOS kqueue for the job protocol, child output and process signals.
use std::{
    io,
    os::fd::{AsRawFd, FromRawFd, OwnedFd, RawFd},
    os::unix::fs::MetadataExt,
    ptr,
    sync::atomic::{AtomicBool, Ordering},
};

pub struct Queue {
    fd: OwnedFd,
    file_input: bool,
}

fn fd_stat(fd: RawFd) -> io::Result<libc::stat> {
    let mut stat = std::mem::MaybeUninit::uninit();
    // SAFETY: Read fstat's output only after it succeeds.
    if unsafe { libc::fstat(fd, stat.as_mut_ptr()) } != 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(unsafe { stat.assume_init() })
}

fn immediate_input(fd: RawFd) -> io::Result<bool> {
    let stat = fd_stat(fd)?;
    Ok(match stat.st_mode & libc::S_IFMT {
        libc::S_IFREG => true,
        // kqueue rejects /dev/null. Other devices, including TTYs, may block.
        libc::S_IFCHR => {
            std::fs::metadata("/dev/null").is_ok_and(|null| null.rdev() == stat.st_rdev as u64)
        }
        _ => false,
    })
}

pub enum Event {
    Input,
    Data(u32, usize),
    Child,
    Writable,
    Shutdown,
}

static STOP: AtomicBool = AtomicBool::new(false);

pub fn stopping() -> bool {
    STOP.load(Ordering::Relaxed)
}

extern "C" fn stop(_: i32) {
    STOP.store(true, Ordering::Relaxed);
}

impl Queue {
    pub fn new(input: bool) -> io::Result<Self> {
        // SAFETY: A successful kqueue returns a new file descriptor owned here.
        let fd = unsafe { libc::kqueue() };
        if fd < 0 {
            return Err(io::Error::last_os_error());
        }
        let queue = Self {
            fd: unsafe { OwnedFd::from_raw_fd(fd) },
            file_input: input && immediate_input(0)?,
        };
        if unsafe { libc::fcntl(fd, libc::F_SETFD, libc::FD_CLOEXEC) } < 0 {
            return Err(io::Error::last_os_error());
        }
        if input && !queue.file_input {
            queue.register(0, libc::EVFILT_READ, libc::EV_ADD, 0)?;
        }
        // Stop long, quiet jobs when their controller's output pipe disappears.
        if fd_stat(1)?.st_mode & libc::S_IFMT == libc::S_IFIFO {
            queue.register(1, libc::EVFILT_WRITE, libc::EV_ADD | libc::EV_CLEAR, 0)?;
        }
        for signal in [libc::SIGCHLD, libc::SIGINT, libc::SIGTERM, libc::SIGHUP] {
            queue.register(signal, libc::EVFILT_SIGNAL, libc::EV_ADD, 0)?;
            // SAFETY: Darwin's sigaction is fully initialized below. Use no
            // SA_RESTART so termination interrupts writes to a stalled pipe.
            let mut action: libc::sigaction = unsafe { std::mem::zeroed() };
            // Reset an inherited SIGCHLD ignore disposition so child statuses
            // remain waitable. EVFILT_SIGNAL observes default dispositions.
            action.sa_sigaction = if signal == libc::SIGCHLD {
                libc::SIG_DFL
            } else {
                stop as *const () as libc::sighandler_t
            };
            if unsafe { libc::sigaction(signal, &action, ptr::null_mut()) } < 0 {
                return Err(io::Error::last_os_error());
            }
        }
        Ok(queue)
    }

    pub fn watch(&self, out: RawFd, err: Option<RawFd>, id: u32) -> io::Result<()> {
        let token = id as usize * 2;
        let events = [
            Self::change(out, libc::EVFILT_READ, libc::EV_ADD, token),
            Self::change(
                err.unwrap_or(out),
                libc::EVFILT_READ,
                libc::EV_ADD,
                token + 1,
            ),
        ];
        self.submit(&events[..1 + usize::from(err.is_some())])
    }

    pub fn stop_input(&mut self) -> io::Result<()> {
        if self.file_input {
            self.file_input = false;
            return Ok(());
        }
        self.register(0, libc::EVFILT_READ, libc::EV_DELETE, 0)
    }

    fn register(&self, ident: i32, filter: i16, flags: u16, token: usize) -> io::Result<()> {
        self.submit(&[Self::change(ident, filter, flags, token)])
    }

    fn change(ident: i32, filter: i16, flags: u16, token: usize) -> libc::kevent {
        libc::kevent {
            ident: ident as usize,
            filter,
            flags,
            fflags: 0,
            data: 0,
            udata: token as *mut _,
        }
    }

    fn submit(&self, changes: &[libc::kevent]) -> io::Result<()> {
        // SAFETY: One or two live changes, no output. udata holds only integer tokens.
        if unsafe {
            libc::kevent(
                self.fd.as_raw_fd(),
                changes.as_ptr(),
                changes.len() as i32,
                ptr::null_mut(),
                0,
                ptr::null(),
            )
        } < 0
        {
            return Err(io::Error::last_os_error());
        }
        Ok(())
    }

    pub fn wait(&self) -> io::Result<Event> {
        // Darwin does not wake EVFILT_READ at the end of a regular file.
        // Service child events first, then read the next batch through EOF.
        let immediate = libc::timespec {
            tv_sec: 0,
            tv_nsec: 0,
        };
        let timeout = if self.file_input {
            &immediate
        } else {
            ptr::null()
        };
        let mut ev = std::mem::MaybeUninit::uninit();
        loop {
            // SAFETY: No changes. Only read the event after kevent writes one.
            let n = unsafe {
                libc::kevent(
                    self.fd.as_raw_fd(),
                    ptr::null(),
                    0,
                    ev.as_mut_ptr(),
                    1,
                    timeout,
                )
            };
            if n == 0 {
                return Ok(Event::Input);
            }
            if n == 1 {
                break;
            }
            let e = io::Error::last_os_error();
            if n < 0 && e.kind() != io::ErrorKind::Interrupted {
                return Err(e);
            }
        }
        let ev = unsafe { ev.assume_init() };
        if ev.flags & libc::EV_ERROR != 0 {
            return Err(io::Error::from_raw_os_error(ev.data as i32));
        }
        let token = ev.udata as usize;
        Ok(if ev.filter == libc::EVFILT_SIGNAL {
            if ev.ident == libc::SIGCHLD as usize {
                Event::Child
            } else {
                Event::Shutdown
            }
        } else if ev.filter == libc::EVFILT_WRITE {
            if ev.flags & libc::EV_EOF != 0 {
                Event::Shutdown
            } else {
                Event::Writable
            }
        } else if token == 0 {
            Event::Input
        } else {
            Event::Data((token / 2) as u32, token % 2)
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_null_device_is_immediate() {
        let null = std::fs::File::open("/dev/null").unwrap();
        let zero = std::fs::File::open("/dev/zero").unwrap();
        assert!(immediate_input(null.as_raw_fd()).unwrap());
        assert!(!immediate_input(zero.as_raw_fd()).unwrap());
    }
}
