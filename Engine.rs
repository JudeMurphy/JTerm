//! Bounded terminal input scanner. AppKit and libvterm call these C entry points.
#![no_std]

unsafe extern "C" {
    fn vterm_unicode_width(cp: u32) -> i32;
    fn vterm_unicode_is_combining(cp: u32) -> i32;
    fn abort() -> !;
}

#[panic_handler]
fn panic(_: &core::panic::PanicInfo) -> ! {
    // No unwinding across the C ABI.
    unsafe { abort() }
}

#[inline]
fn printable(b: u8) -> bool {
    b.wrapping_sub(32) < 95
}

#[inline]
fn ascii(bytes: &[u8]) -> usize {
    let (blocks, tail) = bytes.as_chunks::<16>();
    for (i, block) in blocks.iter().enumerate() {
        // SAFETY: Each load is one complete, potentially unaligned block.
        // Both instruction sets are baseline on the respective Mac targets.
        #[cfg(target_arch = "aarch64")]
        unsafe {
            use core::arch::aarch64::*;
            let delta = vsubq_u8(vld1q_u8(block.as_ptr()), vdupq_n_u8(32));
            let bad = vcgtq_u8(delta, vdupq_n_u8(94));
            let mask = vshrn_n_u16::<4>(vreinterpretq_u16_u8(bad));
            let bits = vget_lane_u64::<0>(vreinterpret_u64_u8(mask));
            if bits != 0 {
                return 16 * i + bits.trailing_zeros() as usize / 4;
            }
        }
        #[cfg(target_arch = "x86_64")]
        unsafe {
            use core::arch::x86_64::*;
            let input = _mm_loadu_si128(block.as_ptr().cast());
            let valid = _mm_and_si128(
                _mm_cmpgt_epi8(input, _mm_set1_epi8(31)),
                _mm_cmpgt_epi8(_mm_set1_epi8(127), input),
            );
            let bad = _mm_movemask_epi8(valid) ^ 0xffff;
            if bad != 0 {
                return 16 * i + bad.trailing_zeros() as usize;
            }
        }
        #[cfg(not(any(target_arch = "aarch64", target_arch = "x86_64")))]
        if let Some(n) = block.iter().position(|&b| !printable(b)) {
            return 16 * i + n;
        }
    }
    let mut offset = blocks.len() * 16;
    let mut rest = tail;
    if let Some((first, last)) = tail.split_first_chunk::<8>() {
        // A carry or borrow can only propagate past an already invalid byte.
        let word = u64::from_le_bytes(*first);
        let ones = 0x0101_0101_0101_0101;
        let bad = (word | word.wrapping_sub(32 * ones) | word.wrapping_add(ones)) & (128 * ones);
        if bad != 0 {
            return offset + bad.trailing_zeros() as usize / 8;
        }
        offset += 8;
        rest = last;
    }
    offset
        + rest
            .iter()
            .position(|&b| !printable(b))
            .unwrap_or(rest.len())
}

/// # Safety
/// The caller provides len readable bytes for the duration of this call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ascii_run(data: *const u8, len: usize) -> usize {
    if len == 0 {
        return 0;
    }
    ascii(unsafe { core::slice::from_raw_parts(data, len) })
}

/// Return a mandatory leading scalar for stable pictographs and symbols.
/// Kana, Han and Hangul can have canonical alternatives, so 128 means only
/// that non-ASCII text is necessary. Zero leaves all folding to Foundation.
///
/// # Safety
/// data spans len readable bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn unicode_probe(data: *const u8, len: usize) -> u32 {
    let bytes = unsafe { core::slice::from_raw_parts(data, len) };
    let Ok(query) = core::str::from_utf8(bytes) else {
        return 0;
    };
    query.chars().next().map_or(0, unicode_class)
}

fn unicode_class(c: char) -> u32 {
    match c {
        '\u{2600}'..='\u{2775}' | '\u{1f300}'..='\u{1f3fa}' | '\u{1f400}'..='\u{1faff}' => c as u32,
        '\u{3041}'..='\u{3096}'
        | '\u{30a1}'..='\u{30fa}'
        | '\u{3400}'..='\u{9fff}'
        | '\u{ac00}'..='\u{d7a3}' => 128,
        _ => 0,
    }
}

/// A final UTF-8 continuation byte is necessary, never sufficient for a hit.
/// # Safety
/// data spans len readable bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn unicode_candidate(data: *const u8, len: usize, probe: u32) -> bool {
    let bytes = unsafe { core::slice::from_raw_parts(data, len) };
    if probe == 128 {
        !bytes.is_ascii()
    } else {
        bytes.contains(&(0x80 | (probe as u8 & 63)))
    }
}

const fn ascii_mask(bytes: &[u8]) -> u64 {
    let mut mask = 0;
    let mut i = 0;
    while i < bytes.len() {
        let b = bytes[i];
        if !b.is_ascii() {
            return u64::MAX;
        }
        if b > b' ' {
            mask |= 1 << ((b & 31) | ((b & 64) >> 1));
        }
        i += 1;
    }
    mask
}

/// Necessary ASCII characters for a match, ignoring case and cell padding.
/// SGR bytes and punctuation collisions can only add candidates.
///
/// # Safety
/// data spans len readable bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn search_mask(data: *const u8, len: usize) -> u64 {
    ascii_mask(unsafe { core::slice::from_raw_parts(data, len) })
}

// Try 16 overlapping starts. An intervening SGR can split a match, so
// accept any prefix immediately followed by ESC. Never prune Unicode.
fn possible_fragment(bytes: &[u8], fragment: u32) -> bool {
    let [first, second, third, fourth] = fragment.to_le_bytes();
    let span = if fourth == 0 { 17 } else { 19 };
    if bytes.len() < span || first <= b' ' || second <= b' ' {
        return true;
    }
    let last = bytes.len() - span;
    let mut i = 0;
    loop {
        // SAFETY: the overlapping loads fit in span. The first and last
        // vectors together include every byte in the window.
        #[cfg(target_arch = "aarch64")]
        unsafe {
            use core::arch::aarch64::*;
            let p = bytes.as_ptr().add(i);
            let a = vorrq_u8(vld1q_u8(p), vdupq_n_u8(32));
            let end = vorrq_u8(vld1q_u8(p.add(span - 16)), vdupq_n_u8(32));
            let eq = |v, key| vceqq_u8(v, vdupq_n_u8(key | 32));
            let start = eq(a, first);
            let non_ascii = vorrq_u8(a, end);
            if vmaxvq_u8(vorrq_u8(start, non_ascii)) >= 128 {
                let mut hits = vorrq_u8(
                    eq(end, 27),
                    eq(end, if fourth == 0 { second } else { fourth }),
                );
                if fourth != 0 {
                    let b = vorrq_u8(vld1q_u8(p.add(1)), vdupq_n_u8(32));
                    let c = vorrq_u8(vld1q_u8(p.add(2)), vdupq_n_u8(32));
                    hits = vorrq_u8(eq(c, 27), vandq_u8(eq(c, third), hits));
                    hits = vorrq_u8(eq(b, 27), vandq_u8(eq(b, second), hits));
                }
                if vmaxvq_u8(vorrq_u8(non_ascii, vandq_u8(start, hits))) >= 128 {
                    return true;
                }
            }
        }
        #[cfg(target_arch = "x86_64")]
        unsafe {
            use core::arch::x86_64::*;
            let p = bytes.as_ptr().add(i);
            let a = _mm_or_si128(_mm_loadu_si128(p.cast()), _mm_set1_epi8(32));
            let b = _mm_or_si128(_mm_loadu_si128(p.add(1).cast()), _mm_set1_epi8(32));
            let eq = |v, key: u8| _mm_cmpeq_epi8(v, _mm_set1_epi8((key | 32) as i8));
            let mut hits = eq(b, second);
            let mut end = b;
            if fourth != 0 {
                let c = _mm_or_si128(_mm_loadu_si128(p.add(2).cast()), _mm_set1_epi8(32));
                end = _mm_or_si128(_mm_loadu_si128(p.add(3).cast()), _mm_set1_epi8(32));
                let tail = _mm_or_si128(eq(end, fourth), eq(end, 27));
                let rest = _mm_or_si128(_mm_and_si128(eq(c, third), tail), eq(c, 27));
                hits = _mm_and_si128(hits, rest);
            }
            hits = _mm_and_si128(eq(a, first), _mm_or_si128(hits, eq(b, 27)));
            if _mm_movemask_epi8(_mm_or_si128(_mm_or_si128(a, end), hits)) != 0 {
                return true;
            }
        }
        #[cfg(not(any(target_arch = "aarch64", target_arch = "x86_64")))]
        if bytes[i..i + span].windows(2).any(|s| {
            !s.is_ascii()
                || (s[0].eq_ignore_ascii_case(&first)
                    && (s[1] == 27 || s[1].eq_ignore_ascii_case(&second)))
        }) {
            return true;
        }
        if i == last {
            return false;
        }
        i = (i + 16).min(last);
    }
}

/// Probe a two- or four-byte query fragment packed in little-endian order.
///
/// # Safety
/// data spans len readable bytes. For a nonzero goal, masks points to
/// the table initialized by the same literal_pattern call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn search_row(
    data: *const u8,
    len: usize,
    fragment: u32,
    required: u64,
    masks: *const [u64; 128],
    goal: u64,
) -> bool {
    let bytes = unsafe { core::slice::from_raw_parts(data, len) };
    if !possible_fragment(bytes, fragment) {
        return false;
    }
    if goal != 0 {
        return literal_candidate(bytes, unsafe { &*masks }, goal, required);
    }
    let seen = ascii_mask(bytes);
    if seen != u64::MAX {
        return seen & required == required;
    }
    unicode_letters(bytes, required)
}

// Keep UTF-8 validation and its stack frame off the ordinary ASCII path.
#[inline(never)]
fn unicode_letters(bytes: &[u8], required: u64) -> bool {
    let Ok(text) = core::str::from_utf8(bytes) else {
        return true;
    };
    let mut seen = 0;
    for c in text.chars() {
        seen |= match c {
            '\0'..=' ' => 0,
            '!'..='\x7f' => ascii_mask(&[c as u8]),
            // Include every potential Latin-1 base letter, including ß → ss.
            'À'..='ÿ' => ascii_mask(b"aceinosuy"),
            'Α'..='Ρ' | 'Σ'..='ώ' | '←'..='↙' => 0,
            _ if unicode_class(c) != 0 => 0,
            // Combining marks, Kelvin sign, ligatures and unknowns need Foundation.
            _ => return true,
        };
    }
    seen & required == required
}

/// Build a Shift-And mask once for each search. Each set bit marks a
/// position where the corresponding byte can appear in the query.
/// A zero result leaves the complete comparison to Foundation.
///
/// # Safety
/// query spans size readable bytes. masks points to 128 disjoint writable words.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn literal_pattern(
    query: *const u8,
    size: usize,
    masks: *mut [u64; 128],
) -> u64 {
    let needle = unsafe { core::slice::from_raw_parts(query, size) };
    if !(3..=64).contains(&size) || !needle.iter().all(u8::is_ascii_graphic) {
        return 0;
    }
    let masks = unsafe {
        masks.write([0; 128]);
        &mut *masks
    };
    for (i, &b) in needle.iter().enumerate() {
        masks[b.to_ascii_lowercase() as usize] |= 1 << i;
        masks[b.to_ascii_uppercase() as usize] |= 1 << i;
    }
    1 << (size - 1)
}

/// Stream a saved ASCII line across color boundaries. Each bit tracks a
/// matching prefix ending at this byte, so repeated prefixes can overlap.
/// Concealed cells become spaces and cannot contribute to a graphic query.
/// Extra candidates are harmless because Foundation confirms the visible text.
fn literal_candidate(line: &[u8], masks: &[u64; 128], goal: u64, required: u64) -> bool {
    let mut bytes = line.iter();
    let mut state = 0;
    while let Some(&b) = bytes.next() {
        match b {
            32..=126 => {
                state = ((state << 1) | 1) & masks[b as usize];
                if state & goal != 0 {
                    return true;
                }
            }
            27 if bytes.next() == Some(&b'[') => loop {
                match bytes.next() {
                    Some(b'0'..=b'9' | b';') => (),
                    Some(b'm') => break,
                    _ => return true,
                }
            },
            128..=255 => return unicode_letters(line, required),
            _ => return true,
        }
    }
    false
}

// Retain a validated prefix for adjacent lines with the same styling or
// Unicode label. The borrow lasts for one scan_rows call only.
#[derive(Default)]
struct Prefix<'a> {
    bytes: &'a [u8],
    styles: usize,
}

// Accept only complete, self-contained rows. Anything ambiguous stays with libvterm.
fn simple_line<'a>(bytes: &'a [u8], cols: usize, prefix: &mut Prefix<'a>) -> Option<usize> {
    let mut style_bytes = 0;
    let mut i = 0;
    if !prefix.bytes.is_empty() && bytes.starts_with(prefix.bytes) {
        i = prefix.bytes.len();
        style_bytes = prefix.styles;
    }
    if i < bytes.len() && printable(bytes[i]) {
        i += ascii(&bytes[i..]);
        if bytes[i..].starts_with(b"\r\n") {
            return (i - style_bytes < cols).then_some(i + 2);
        }
    }
    finish_line(bytes, cols, prefix, i, style_bytes)
}

// Avoid carrying the UTF-8 and SGR decoder through complete plain rows.
#[inline(never)]
fn finish_line<'a>(
    bytes: &'a [u8],
    cols: usize,
    prefix: &mut Prefix<'a>,
    mut i: usize,
    mut style_bytes: usize,
) -> Option<usize> {
    let (mut text, mut styled) = (i != 0, false);
    while i < bytes.len() {
        match bytes[i] {
            32..=126 => {
                // Reuse only complete scalars and SGR with a default pen.
                if text && !styled {
                    *prefix = Prefix {
                        bytes: &bytes[..i],
                        styles: style_bytes,
                    };
                }
                text = true;
                i += ascii(&bytes[i..]);
            }
            b'\r' if (text || i == 0) && !styled && bytes.get(i + 1) == Some(&b'\n') => {
                // SGR changes the pen without advancing the cursor. Reserve one
                // column to keep all possible wrapping with the full parser.
                return (i - style_bytes < cols).then_some(i + 2);
            }
            27 if bytes.get(i + 1) == Some(&b'[') => {
                i += 2;
                // A reset or a single color is common in source listings.
                let simple = match &bytes[i..] {
                    [b'm', ..] => Some((1, false)),
                    [n @ b'0'..=b'9', b'm', ..] => Some((2, *n != b'0')),
                    [b'0'..=b'9', b'0'..=b'9', b'm', ..] => Some((3, true)),
                    _ => None,
                };
                if let Some((len, ink)) = simple {
                    styled = ink;
                    style_bytes += len + 2;
                    i += len;
                    continue;
                }
                let start = i;
                let mut digits = 0;
                while i - start < 32 && *bytes.get(i)? != b'm' {
                    match bytes[i] {
                        b';' => digits = 0,
                        b'0'..=b'9' if digits < 3 => digits += 1,
                        _ => return None,
                    }
                    i += 1;
                }
                if bytes.get(i) != Some(&b'm') {
                    return None;
                }
                style_bytes += i - start + 3;
                styled = i != start && &bytes[start..i] != b"0";
                i += 1;
            }
            b @ 0xc2..=0xf4 => {
                let n = if b < 0xe0 {
                    2
                } else if b < 0xf0 {
                    3
                } else {
                    4
                };
                let scalar = core::str::from_utf8(bytes.get(i..i + n)?)
                    .ok()?
                    .chars()
                    .next()?;
                if scalar < '\u{a0}'
                    || (!text && unsafe { vterm_unicode_is_combining(scalar as u32) } != 0)
                {
                    return None;
                }
                text = true;
                i += n;
            }
            _ => return None,
        }
    }
    None
}

/// # Safety
/// data spans len bytes, offsets points to 1025 distinct writable entries,
/// rows >= 2 and cols <= 65535. The two buffers must not overlap.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn scan_rows(
    data: *const u8,
    len: usize,
    cols: usize,
    rows: usize,
    offsets: *mut [usize; 1025],
) -> usize {
    let bytes = unsafe { core::slice::from_raw_parts(data, len) };
    let offsets = unsafe { &mut *offsets };
    offsets[0] = 0;
    let (mut at, mut count, mut last_text) = (0, 0, 0);
    // Allow bounded style overhead, but never exceed the u16 saved-row length.
    // UTF-8 display width cannot exceed the non-SGR byte count.
    let bound = (cols + 1025).min(u16::MAX as usize + 2);
    let mut prefix = Prefix::default();
    for end in &mut offsets[1..] {
        let rest = &bytes[at..];
        let Some(n) = simple_line(&rest[..rest.len().min(bound)], cols, &mut prefix) else {
            break;
        };
        at += n;
        *end = at;
        count += 1;
        if n > 2 {
            last_text = count;
        }
    }
    // Keep the last printable glyph in the parsed tail for REP after blank lines.
    if last_text != 0 && count - last_text >= rows - 1 {
        last_text
    } else {
        count
    }
}

/// Copy saved text without replaying a row through the terminal decoder.
/// Return zero for complex glyphs, possible concealment, controls or a width mismatch.
///
/// # Safety
/// data spans len readable bytes. out spans cols disjoint, writable UTF-16 units.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn plain_row(
    data: *const u8,
    len: usize,
    out: *mut u16,
    cols: usize,
    pad: bool,
) -> usize {
    use core::mem::MaybeUninit;
    let bytes = unsafe { core::slice::from_raw_parts(data, len) };
    let Ok(line) = core::str::from_utf8(bytes) else {
        return 0;
    };
    let text = unsafe { core::slice::from_raw_parts_mut(out.cast::<MaybeUninit<u16>>(), cols) };
    let mut n = 0;
    let mut width = 0;
    let mut chars = line.chars();
    loop {
        let rest = chars.as_str();
        let run = ascii(rest.as_bytes());
        if run > cols - width || run > cols - n {
            return 0;
        }
        for (slot, byte) in text[n..n + run].iter_mut().zip(rest.bytes()) {
            slot.write(u16::from(byte));
        }
        n += run;
        width += run;
        chars = rest[run..].chars();
        let Some(c) = chars.next() else { break };
        width += match c {
            '\x1b' if chars.next() == Some('[') => {
                // Only a whole SGR parameter can enable concealment. Defer
                // 8, 08 and 008 even inside color sequences, but allow 38/48.
                let mut value = 0u16;
                loop {
                    match chars.next() {
                        Some('m' | ';') if value == 8 => return 0,
                        Some('m') => break,
                        Some(';') => value = 0,
                        Some(c @ '0'..='9') if value < 100 => {
                            value = value * 10 + (c as u16 - b'0' as u16);
                        }
                        _ => return 0,
                    }
                }
                continue;
            }
            '\u{a0}'..='\u{fffd}' | '\u{10000}'.. => {
                let cp = c as u32;
                if unsafe { vterm_unicode_is_combining(cp) } != 0 {
                    // One zero-width mark directly after ASCII, as in decomposed
                    // file names. Replay clusters, split styles and padded searches.
                    if pad
                        || run == 0
                        || width == cols
                        || cp == 0xfeff
                        || unsafe { vterm_unicode_width(cp) } != 0
                    {
                        return 0;
                    }
                    0
                } else {
                    match unsafe { vterm_unicode_width(cp) } {
                        w @ 1..=2 if c.len_utf16() <= w as usize => w as usize,
                        _ => return 0,
                    }
                }
            }
            _ => return 0,
        };
        if width > cols || c.len_utf16() > cols - n {
            return 0;
        }
        for &unit in c.encode_utf16(&mut [0; 2]).iter() {
            text[n].write(unit);
            n += 1;
        }
    }
    if !pad {
        return n;
    }
    let end = n + (cols - width);
    text[n..end].fill(MaybeUninit::new(b' ' as u16));
    end
}
