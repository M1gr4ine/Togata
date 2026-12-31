use anyhow::{Result, ensure};

pub(crate) const PACKET: usize = 188;

fn payload(packet: &[u8; PACKET]) -> Option<&[u8]> {
    let control = packet[3] >> 4 & 3;
    let begin = if control == 3 {
        5 + usize::from(packet[4])
    } else {
        4
    };
    (control & 1 != 0 && begin < PACKET).then(|| &packet[begin..])
}

fn video_start(packet: &[u8; PACKET]) -> Option<&[u8]> {
    if packet[1] & 0x40 == 0 {
        return None;
    }
    let data = payload(packet)?;
    match data {
        [0, 0, 1, 0xe0..=0xef, ..] => Some(data),
        _ => None,
    }
}

pub fn verify(bytes: &[u8], whole: bool, first: bool) -> Result<()> {
    ensure!(
        bytes.len() >= PACKET * 3 && (!whole || bytes.len().is_multiple_of(PACKET)),
        "TS 分片不完整。"
    );
    let mut video = false;
    for packet in bytes.as_chunks::<PACKET>().0 {
        let control = packet[3] >> 4 & 3;
        ensure!(
            packet[0] == 0x47
                && packet[1] & 0x80 == 0
                && packet[3] & 0xc0 == 0
                && control != 0
                && (control & 2 == 0 || packet[4] <= 183),
            "分片不是完整的明文 MPEG-TS。"
        );
        if first && !video {
            video = video_start(packet).is_some();
        }
    }
    ensure!(!first || video, "TS 首片未发现视频 PES。");
    Ok(())
}

pub fn pts(bytes: &[u8]) -> Option<i64> {
    let data = bytes.as_chunks::<PACKET>().0.iter().find_map(video_start)?;
    let flags = *data.get(7)?;
    if data[6] & 0xc0 != 0x80 || flags & 0x80 == 0 || *data.get(8)? < 5 {
        return None;
    }
    timestamp(data.get(9..14)?, flags >> 6)
}

fn timestamp(p: &[u8], prefix: u8) -> Option<i64> {
    if p[0] >> 4 != prefix || p[0] & p[2] & p[4] & 1 == 0 {
        return None;
    }
    Some(
        (i64::from(p[0] & 14) << 29)
            | (i64::from(p[1]) << 22)
            | (i64::from(p[2] & 254) << 14)
            | (i64::from(p[3]) << 7)
            | i64::from(p[4] >> 1),
    )
}

const WRAP: i64 = 1 << 33;
const TICKS: i64 = 90_000;

fn shift_timestamp(field: &mut [u8], prefix: u8, delta: i64) {
    let Some(value) = timestamp(field, prefix) else {
        return;
    };
    let t = (value + delta).rem_euclid(WRAP);
    field[0] = (prefix << 4) | ((t >> 29) as u8 & 14) | 1;
    field[1] = (t >> 22) as u8;
    field[2] = (t >> 14) as u8 | 1;
    field[3] = (t >> 7) as u8;
    field[4] = (t << 1) as u8 | 1;
}

fn shift_clock(field: &mut [u8], delta: i64) {
    let base = (i64::from(u32::from_be_bytes(field[..4].try_into().unwrap())) << 1)
        | i64::from(field[4] >> 7);
    let t = (base + delta).rem_euclid(WRAP);
    field[..4].copy_from_slice(&((t >> 1) as u32).to_be_bytes());
    field[4] = (field[4] & 0x7f) | (((t & 1) as u8) << 7);
}

/// Map restarted TS clocks onto the VOD timeline even when the first request
/// after a seek is in the middle of a discontinuity group. Keep A/V skew,
/// decoding order and the sub-tick PCR extension intact.
pub fn align_segment(bytes: &mut [u8], first: i64, start: f64, marked: bool) {
    let Some(actual) = pts(bytes) else {
        return;
    };
    shift_packets(bytes, clock_delta(actual, first, start, marked));
}

pub(crate) fn clock_delta(actual: i64, first: i64, start: f64, marked: bool) -> i64 {
    let expected = first + (start * TICKS as f64).round() as i64;
    let delta = (expected - actual + WRAP / 2).rem_euclid(WRAP) - WRAP / 2;
    // Leave normal frame/EXTINF rounding alone. Without a discontinuity tag
    // only correct large backward jumps, never a later-than-expected clock.
    if delta.abs() < TICKS / 2 || (!marked && delta < (2 * TICKS).max((expected - first) / 50)) {
        return 0;
    }
    delta
}

pub(crate) fn shift_packets(bytes: &mut [u8], delta: i64) {
    if delta == 0 {
        return;
    }
    for packet in bytes.as_chunks_mut::<PACKET>().0 {
        if packet[0] != 0x47 {
            continue;
        }
        if packet[3] & 0x20 != 0 && packet[4] >= 7 {
            let pcr = packet[5] & 0x10 != 0;
            if pcr {
                shift_clock(&mut packet[6..12], delta);
            }
            if packet[5] & 0x08 != 0 && (!pcr || packet[4] >= 13) {
                let offset = if pcr { 12 } else { 6 };
                shift_clock(&mut packet[offset..offset + 6], delta);
            }
        }
        if packet[1] & 0x40 == 0 {
            continue;
        }
        let Some(data) = payload(packet) else {
            continue;
        };
        let offset = PACKET - data.len();
        if !matches!(data, [0, 0, 1, 0xbd | 0xc0..=0xef | 0xfd, ..])
            || data.len() < 14
            || data[6] & 0xc0 != 0x80
            || data[7] & 0x80 == 0
            || data[8] < 5
        {
            continue;
        }
        let prefix = data[7] >> 6;
        let pes = &mut packet[offset..];
        shift_timestamp(&mut pes[9..14], prefix, delta);
        if prefix == 3 && pes[8] >= 10 && pes.len() >= 19 {
            shift_timestamp(&mut pes[14..19], 1, delta);
        }
    }
}

#[derive(Clone, Copy)]
pub struct Video {
    pub width: u32,
    pub height: u32,
    pub codec: &'static str,
}

impl Video {
    pub fn wide(self) -> bool {
        self.width >= 3840 || self.height >= 1440
    }
}

pub fn video(bytes: &[u8]) -> Option<Video> {
    let mut stream = Vec::with_capacity(bytes.len());
    let mut selected = None;
    for packet in bytes.as_chunks::<PACKET>().0 {
        let pid = u16::from_be_bytes([packet[1] & 31, packet[2]]);
        if packet[1] & 0x40 != 0 {
            if let Some(pes) = video_start(packet)
                && let Some(header) = pes.get(8)
                && let Some(data) = pes.get(9 + usize::from(*header)..)
            {
                if selected.is_some_and(|current| current != pid) {
                    continue;
                }
                selected = Some(pid);
                stream.extend_from_slice(data);
            }
        } else if selected == Some(pid)
            && let Some(data) = payload(packet)
        {
            stream.extend_from_slice(data);
        }
    }
    let units = stream
        .windows(3)
        .enumerate()
        .filter_map(|(at, bytes)| (bytes == [0, 0, 1]).then_some(at + 3));
    let mut units = units.peekable();
    while let Some(start) = units.next() {
        let end = units.peek().map_or(stream.len(), |next| next - 3);
        let Some(nal) = stream.get(start..end) else {
            continue;
        };
        let (header, codec, parser) = match nal {
            [0x42, temporal, ..] if temporal & 7 != 0 => {
                (2, "H.265", hevc as fn(&[u8]) -> Option<(u32, u32)>)
            }
            [byte, ..] if byte & 0x9f == 7 => (1, "H.264", avc as fn(&[u8]) -> Option<(u32, u32)>),
            _ => continue,
        };
        let mut previous = [255; 2];
        let mut rbsp = Vec::with_capacity(512);
        for &byte in nal[header..].iter().take(1024) {
            if previous != [0, 0] || byte != 3 {
                rbsp.push(byte);
            }
            previous = [previous[1], byte];
        }
        if let Some((width, height)) = parser(&rbsp)
            && (16..=16384).contains(&width)
            && (16..=16384).contains(&height)
        {
            return Some(Video {
                width,
                height,
                codec,
            });
        }
    }
    None
}

struct Bits<'a> {
    src: &'a [u8],
    bit: usize,
}

impl Bits<'_> {
    fn take(&mut self, count: usize) -> Option<u32> {
        let end = self.bit + count;
        if end > self.src.len() * 8 {
            return None;
        }
        let mut value = 0;
        for bit in self.bit..end {
            value = (value << 1) | u32::from((self.src[bit / 8] >> (7 - bit % 8)) & 1);
        }
        self.bit = end;
        Some(value)
    }

    fn skip(&mut self, count: usize) -> Option<()> {
        self.bit += count;
        (self.bit <= self.src.len() * 8).then_some(())
    }

    fn ue(&mut self) -> Option<u32> {
        let mut zeros = 0;
        while self.take(1)? == 0 {
            zeros += 1;
            if zeros > 20 {
                return None;
            }
        }
        Some((1 << zeros) - 1 + self.take(zeros)?)
    }

    fn se(&mut self) -> Option<i32> {
        let mapped = self.ue()? as i32;
        Some(if mapped & 1 == 0 {
            -mapped / 2
        } else {
            (mapped + 1) / 2
        })
    }
}

fn subsampling(chroma: u32) -> (u32, u32) {
    match chroma {
        1 => (2, 2),
        2 => (2, 1),
        _ => (1, 1),
    }
}

fn avc(data: &[u8]) -> Option<(u32, u32)> {
    let mut bits = Bits { src: data, bit: 0 };
    let profile = bits.take(8)?;
    bits.skip(16)?;
    bits.ue()?;
    let mut chroma = 1;
    if matches!(
        profile,
        44 | 83 | 86 | 100 | 110 | 118 | 122 | 128 | 134 | 135 | 138 | 139 | 144 | 244
    ) {
        chroma = bits.ue()?;
        if chroma > 3 {
            return None;
        }
        let separate = chroma == 3 && bits.take(1)? == 1;
        bits.ue()?;
        bits.ue()?;
        bits.skip(1)?;
        if bits.take(1)? != 0 {
            for list in 0..if chroma == 3 { 12 } else { 8 } {
                if bits.take(1)? == 0 {
                    continue;
                }
                let mut last = 8_i32;
                let mut next = 8_i32;
                for _ in 0..if list < 6 { 16 } else { 64 } {
                    if next != 0 {
                        next = (last + bits.se()?).rem_euclid(256);
                    }
                    if next != 0 {
                        last = next;
                    }
                }
            }
        }
        if separate {
            chroma = 0;
        }
    }
    bits.ue()?;
    match bits.ue()? {
        0 => {
            bits.ue()?;
        }
        1 => {
            bits.skip(1)?;
            bits.se()?;
            bits.se()?;
            let entries = bits.ue()?;
            if entries > 255 {
                return None;
            }
            for _ in 0..entries {
                bits.se()?;
            }
        }
        2 => {}
        _ => return None,
    }
    bits.ue()?;
    bits.skip(1)?;
    let mut width = (bits.ue()? + 1) * 16;
    let mut height = (bits.ue()? + 1) * 16;
    let frames = 2 - bits.take(1)?;
    height *= frames;
    if frames == 2 {
        bits.skip(1)?;
    }
    bits.skip(1)?;
    if bits.take(1)? != 0 {
        let (x, y) = subsampling(chroma);
        width = width.checked_sub(x * (bits.ue()? + bits.ue()?))?;
        height = height.checked_sub(y * frames * (bits.ue()? + bits.ue()?))?;
    }
    Some((width, height))
}

fn hevc(data: &[u8]) -> Option<(u32, u32)> {
    let mut bits = Bits { src: data, bit: 0 };
    bits.skip(4)?;
    let layers = bits.take(3)? as usize;
    if layers > 6 {
        return None;
    }
    bits.skip(97)?;
    let mut flags = [0; 6];
    for flag in &mut flags[..layers] {
        *flag = bits.take(2)?;
    }
    if layers != 0 {
        bits.skip((8 - layers) * 2)?;
    }
    for flag in &flags[..layers] {
        if flag & 2 != 0 {
            bits.skip(88)?;
        }
        if flag & 1 != 0 {
            bits.skip(8)?;
        }
    }
    if bits.ue()? > 15 {
        return None;
    }
    let mut chroma = bits.ue()?;
    if chroma > 3 {
        return None;
    }
    if chroma == 3 && bits.take(1)? == 1 {
        chroma = 0;
    }
    let mut width = bits.ue()?;
    let mut height = bits.ue()?;
    if bits.take(1)? != 0 {
        let (x, y) = subsampling(chroma);
        width = width.checked_sub(x * (bits.ue()? + bits.ue()?))?;
        height = height.checked_sub(y * (bits.ue()? + bits.ue()?))?;
    }
    Some((width, height))
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;

    pub(crate) fn packet(id: u8, time: i64, extension: u16) -> [u8; PACKET] {
        let pes_time = |prefix: u64, ticks: i64| {
            let ticks = ticks as u64;
            ((prefix << 36)
                | (((ticks >> 30) & 7) << 33)
                | (((ticks >> 15) & 0x7fff) << 17)
                | ((ticks & 0x7fff) << 1)
                | 0x0001_0001_0001)
                .to_be_bytes()
        };
        let pcr_base = (time - 9000) as u64;
        let pcr = (pcr_base << 15) | (0x3f << 9) | u64::from(extension);
        let mut data = [0xff; PACKET];
        data[..6].copy_from_slice(&[0x47, 0x41, 0, 0x30, 7, 0x10]);
        data[6..12].copy_from_slice(&pcr.to_be_bytes()[2..]);
        data[12..21].copy_from_slice(&[0, 0, 1, id, 0, 0, 0x80, 0xc0, 10]);
        data[21..26].copy_from_slice(&pes_time(3, time)[3..]);
        data[26..31].copy_from_slice(&pes_time(1, time - 3600)[3..]);
        data
    }

    #[test]
    fn segment_alignment_preserves_inter_packet_timing_across_wrap() {
        let wrap = 0x2_0000_0000;
        for (seconds, elapsed, unmarked_min) in
            [(14.25, 1_282_500, 180_000), (150.0, 13_500_000, 270_000)]
        {
            let offsets = [
                (true, -45_000, true),
                (true, -44_999, false),
                (true, 0, false),
                (true, 44_999, false),
                (true, 45_000, true),
                (false, -unmarked_min, false),
                (false, 0, false),
                (false, unmarked_min - 1, false),
                (false, unmarked_min, true),
            ];
            for first in [
                0,
                1,
                wrap - elapsed - 1,
                wrap - elapsed,
                wrap - elapsed + 1,
                wrap - 1,
            ] {
                let target = first + elapsed;
                for (marked, offset, should_align) in offsets {
                    let start = target - offset;
                    let aligned = if should_align { target } else { start };
                    for (skew, extension) in [(-1920, 0), (0, 93), (1920, 299)] {
                        let segment = |time| {
                            [
                                packet(0xe0, time, extension),
                                packet(0xc0, time + skew, extension),
                            ]
                            .concat()
                        };
                        let mut data = segment(start);
                        align_segment(&mut data, first, seconds, marked);
                        assert!(
                            data == segment(aligned),
                            "first={first}, seconds={seconds}, marked={marked}, offset={offset}, skew={skew}, extension={extension}"
                        );
                    }
                }
            }
        }
    }

    #[test]
    fn alignment_leaves_a_truncated_video_timestamp_unchanged() {
        for available in 4..14 {
            let mut data = packet(0xe0, TICKS, 93);
            let start = PACKET - available;
            data.copy_within(12..12 + available, start);
            data[4] = (start - 5) as u8;
            let original = data;
            align_segment(&mut data, 0, 20.0, true);
            assert_eq!(data, original, "{available} PES bytes");
        }
    }
}
