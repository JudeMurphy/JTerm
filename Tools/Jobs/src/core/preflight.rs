//! Inspect the native slice without running initializers. dyld also checks
//! loadability. Only the four direct exports used by the host are required.
use std::{fs::File, os::unix::fs::FileExt};

#[cfg(target_arch = "aarch64")]
const CPU: u32 = 0x0100_000c;
#[cfg(target_arch = "x86_64")]
const CPU: u32 = 0x0100_0007;

fn word(bytes: &[u8], offset: usize) -> Option<u32> {
    Some(u32::from_le_bytes(
        bytes.get(offset..offset + 4)?.try_into().ok()?,
    ))
}

fn region(file: &File, offset: u64, size: u32) -> Option<Vec<u8>> {
    // Bound allocations even for corrupt load commands.
    if size > 1024 * 1024 {
        return None;
    }
    let mut buf = vec![0; size as usize];
    file.read_exact_at(&mut buf, offset).ok()?;
    Some(buf)
}

fn native(file: &File) -> Option<(u64, u64)> {
    let len = file.metadata().ok()?.len();
    let head = region(file, 0, 8)?;
    let stride = match word(&head, 0)?.swap_bytes() {
        0xcafe_babe => 20,
        0xcafe_babf => 32,
        _ => return Some((0, len)),
    };
    let rows = region(file, 8, word(&head, 4)?.swap_bytes().checked_mul(stride)?)?;
    let mut matches = rows
        .chunks_exact(stride as usize)
        .filter(|row| word(row, 0) == Some(CPU.swap_bytes()));
    let row = matches.next()?;
    // Reject ambiguous subtypes instead of guessing which one dyld will pick.
    if matches.next().is_some() {
        return None;
    }
    let (offset, size) = if stride == 20 {
        (
            u64::from(word(row, 8)?.swap_bytes()),
            u64::from(word(row, 12)?.swap_bytes()),
        )
    } else {
        (
            u64::from_be_bytes(row[8..16].try_into().ok()?),
            u64::from_be_bytes(row[16..24].try_into().ok()?),
        )
    };
    (offset.checked_add(size)? <= len).then_some((offset, size))
}

fn wide(bytes: &[u8], offset: usize) -> Option<u64> {
    Some(u64::from_le_bytes(
        bytes.get(offset..offset + 8)?.try_into().ok()?,
    ))
}

// A same-named data symbol is not a callable entry point. The trie stores
// addresses relative to the image base, not file offsets.
fn code_range(cmd: &[u8]) -> Option<std::ops::Range<u64>> {
    if cmd.get(8..15)? != b"__TEXT\0" || word(cmd, 60)? & 4 == 0 || wide(cmd, 40)? != 0 {
        return None;
    }
    let base = wide(cmd, 24)?;
    let (sections, trailing) = cmd.get(72..)?.as_chunks::<80>();
    if !trailing.is_empty() || sections.len() != word(cmd, 64)? as usize {
        return None;
    }
    for section in sections {
        if &section[..7] == b"__text\0" && word(section, 64)? & 0x8000_0000 != 0 {
            let start = wide(section, 32)?.checked_sub(base)?;
            let end = start.checked_add(wide(section, 40)?)?;
            return (end <= wide(cmd, 48)?).then_some(start..end);
        }
    }
    None
}

fn exports(file: &File) -> Option<(Vec<u8>, std::ops::Range<u64>)> {
    let (base, size) = native(file)?;
    let header = region(file, base, 32)?;
    if word(&header, 0)? != 0xfeed_facf || word(&header, 4)? != CPU || word(&header, 12)? != 6 {
        return None; // MH_MAGIC_64, native CPU, MH_DYLIB
    }
    let len = word(&header, 20)?;
    if 32 + u64::from(len) > size {
        return None;
    }
    let commands = region(file, base + 32, len)?;
    let mut rest = commands.as_slice();
    let mut range = None;
    let mut code = None;
    for _ in 0..word(&header, 16)? {
        let n = word(rest, 4)? as usize;
        if n < 8 {
            return None;
        }
        let (cmd, tail) = rest.split_at_checked(n)?;
        rest = tail;
        let field = match word(cmd, 0)? {
            0x19 => {
                // LC_SEGMENT_64
                if let Some(text) = code_range(cmd)
                    && code.replace(text).is_some()
                {
                    return None;
                }
                continue;
            }
            0x8000_0033 => 8,         // LC_DYLD_EXPORTS_TRIE
            0x8000_0022 | 0x22 => 40, // LC_DYLD_INFO[_ONLY]
            _ => continue,
        };
        let offset = u64::from(word(cmd, field)?);
        let count = word(cmd, field + 4)?;
        if range.is_some() || offset + u64::from(count) > size {
            return None;
        }
        range = Some((base + offset, count));
    }
    let (offset, count) = range?;
    Some((region(file, offset, count)?, code?))
}

// Mach-O export trie offsets and terminal sizes use unsigned LEB128.
fn number(bytes: &mut &[u8]) -> Option<usize> {
    let mut n = 0;
    for shift in (0..63).step_by(7) {
        let (&b, tail) = bytes.split_first()?;
        *bytes = tail;
        n |= usize::from(b & 127) << shift;
        if b < 128 {
            return Some(n);
        }
    }
    None
}

fn direct(trie: &[u8], mut name: &[u8]) -> Option<u64> {
    let mut node = trie;
    'lookup: loop {
        let size = number(&mut node)?;
        let (mut terminal, children) = node.split_at_checked(size)?;
        if name.is_empty() {
            // Regular export, neither re-export nor stub/resolver.
            if number(&mut terminal)? != 0 {
                return None;
            }
            let address = number(&mut terminal)? as u64;
            return terminal.is_empty().then_some(address);
        }
        let (&count, mut edges) = children.split_first()?;
        for _ in 0..count {
            let len = edges.iter().position(|&b| b == 0)?;
            if len == 0 {
                return None;
            }
            let label = &edges[..len];
            edges = &edges[len + 1..];
            let child = number(&mut edges)?;
            if let Some(suffix) = name.strip_prefix(label) {
                name = suffix;
                node = trie.get(child..)?;
                continue 'lookup;
            }
        }
        return None;
    }
}

pub(super) fn compatible(file: &File) -> bool {
    exports(file).is_some_and(|(trie, code)| {
        [
            "_jcore_open_v1",
            "_jcore_read_v1",
            "_jcore_free_v1",
            "_jcore_close_v1",
        ]
        .iter()
        .all(|s| direct(&trie, s.as_bytes()).is_some_and(|address| code.contains(&address)))
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn direct_export_requires_an_exact_bounded_path() {
        let trie = b"\0\x01v1\0\x06\x02\0\x42\0";
        assert_eq!(direct(trie, b"v1"), Some(0x42));
        for name in ["", "v", "v10", "v2"] {
            assert!(direct(trie, name.as_bytes()).is_none());
        }
        for bad in [
            b"\0\x01v1\0\0".as_slice(),
            b"\0\x01\0\0",
            b"\0\x01v1\0\x7f",
            b"\0\x01v1\0\x06\x02\x08\x42\0",
            &[0xff; 16],
        ] {
            assert!(direct(bad, b"v1").is_none());
        }
    }
}
