"""Record only generated text in a private working directory."""
import errno
import fcntl
import os
import pty
import select
import struct
import termios
from pathlib import Path


def capture(name, args, keys=b""):
    pid, fd = pty.fork()
    if not pid:
        fcntl.ioctl(1, termios.TIOCSWINSZ, struct.pack("HHHH", 24, 80, 0, 0))
        os.execve(args[0], args, dict(TERM="xterm-256color", LESSHISTFILE="-",
                  LESSSECURE="1", LANG="en_US.UTF-8", PATH="/usr/bin:/bin", HOME=os.getcwd()))
    out = bytearray()
    at = 0
    try:
        while True:
            if not select.select([fd], [], [], 10)[0]:
                raise TimeoutError(name)
            try:
                data = os.read(fd, 65536)
            except OSError as e:
                if e.errno == errno.EIO:
                    break
                raise
            if not data:
                break
            out.extend(data)
            if keys and b"END_CAPTURE" in out[at:]:
                os.write(fd, keys[:1])
                keys = keys[1:]
                at = len(out)
    finally:
        os.close(fd)
        status = os.waitpid(pid, 0)[1]
    if status or not out or keys:
        raise RuntimeError(name)
    Path("rec", name).write_bytes(out)


Path("rec").mkdir()
Path("sample.c").write_text("".join(f"int line_{i}(void) {{ return {i}; }}\n" for i in range(600)))
capture("less", ["/usr/bin/less", "-c", "-X", "-S", "-P", "END_CAPTURE", "sample.c"], b"fb"*30+b"q")
capture("vim", ["/usr/bin/vim", "-Nu", "NONE", "-i", "NONE", "-n", "-X", "--noplugin",
                "-c", "set nomore", "-c", "for i in range(1,400,5) | call cursor(i,1) | redraw! | endfor",
                "-c", "qa!", "sample.c"])
# Fixed substitutes avoid recording processes, commit messages and local paths.
Path("rec/top").write_bytes(b"\x1b[H\x1b[2KPID  CPU  MEM\r\n\x1b[K123  2%  8M\r\n"*18)
Path("rec/git").write_bytes(b"".join(b"\033[33m%07x\033[m 2026-12-27\r\n" % i for i in range(200)))
Path("rec/help").write_bytes(b"\033[1mOptions\033[m\r\n  --help    Show usage\r\n"*100)
Path("rec/json").write_bytes(b'["' + b'abcdefghij'*10000 + b'"]')
Path("rec/unicode").write_bytes(("café 日本語 界 "*7+"\r\n").encode()*3000)
