use anyhow::{Result, ensure};

const PACKET: usize = 188;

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
    let p = data.get(9..14)?;
    if p[0] >> 4 != flags >> 6 || p[0] & p[2] & p[4] & 1 == 0 {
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
