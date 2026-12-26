use super::{BLOCK, Hash, Layout, sha256};
use anyhow::{Context, Result, ensure};
use ring::digest;

fn parent(left: &Hash, right: &Hash) -> Hash {
    let mut ctx = digest::Context::new(&digest::SHA256);
    ctx.update(left);
    ctx.update(right);
    ctx.finish().as_ref().try_into().unwrap()
}

fn padding(width: u32) -> Hash {
    let mut zero = [0; 32];
    for _ in 0..(width / BLOCK as u32).ilog2() {
        zero = parent(&zero, &zero);
    }
    zero
}

pub fn hashes(data: &[u8]) -> Result<Vec<Hash>> {
    ensure!(data.len() % 32 == 0, "V2 哈希长度错误");
    Ok(data
        .chunks_exact(32)
        .map(|b| b.try_into().unwrap())
        .collect())
}

pub fn root(mut level: Vec<Hash>, width: u32) -> Hash {
    debug_assert!(!level.is_empty());
    level.resize(level.len().next_power_of_two(), padding(width));
    while level.len() > 1 {
        for i in 0..level.len() / 2 {
            level[i] = parent(&level[2 * i], &level[2 * i + 1]);
        }
        level.truncate(level.len() / 2);
    }
    level[0]
}

/// Hash requests address a power-of-two range within one file. Asking for
/// every proof layer above that range lets a seek authenticate independently.
#[derive(Default)]
pub struct Window {
    start: u32,
    nodes: Vec<Hash>,
}

impl Window {
    pub fn known(&self, layout: &Layout, index: u32) -> Option<Hash> {
        if layout.count == 1 {
            return Some(layout.root);
        }
        if let Some(layer) = &layout.layer {
            return layer.get(index as usize).copied();
        }
        self.nodes
            .get(index.checked_sub(self.start)? as usize)
            .copied()
    }

    pub fn request(layout: &Layout, index: u32) -> [u8; 48] {
        let width = layout.count.next_power_of_two();
        let count = width.min(512);
        let mut req = [0; 48];
        req[..32].copy_from_slice(&layout.root);
        let base = (layout.piece / BLOCK as u32).ilog2();
        let proof = if count == width { 0 } else { width.ilog2() - 1 };
        for (field, n) in
            req[32..]
                .chunks_exact_mut(4)
                .zip([base, index / count * count, count, proof])
        {
            field.copy_from_slice(&n.to_be_bytes());
        }
        req
    }

    pub fn accept(&mut self, layout: &Layout, index: u32, response: &[u8]) -> Result<()> {
        let request = Self::request(layout, index);
        ensure!(response.starts_with(&request), "V2 哈希响应与请求不一致");
        let width = layout.count.next_power_of_two();
        let count = width.min(512);
        let start = index / count * count;
        let mut nodes = hashes(&response[48..])?;
        ensure!(
            nodes.len() == (count + (width / count).ilog2()) as usize,
            "V2 证明数量异常"
        );
        let proofs = nodes.split_off(count as usize);
        let pad = padding(layout.piece);
        for node in nodes.iter().skip((layout.count - start) as usize) {
            ensure!(node == &pad, "V2 哈希填充异常");
        }
        let mut hash = root(nodes.clone(), layout.piece);
        let mut group = start / count;
        for proof in proofs {
            hash = if group % 2 == 0 {
                parent(&hash, &proof)
            } else {
                parent(&proof, &hash)
            };
            group /= 2;
        }
        ensure!(hash == layout.root, "V2 哈希证明与根不一致");
        self.start = start;
        self.nodes = nodes;
        Ok(())
    }
}

impl Layout {
    pub fn size(&self, index: u32) -> usize {
        (self.bytes - u64::from(self.piece) * u64::from(index)).min(self.piece.into()) as usize
    }

    pub fn verify(&self, index: u32, data: &[u8], expected: Hash) -> Result<()> {
        ensure!(
            index < self.count && data.len() == self.size(index),
            "V2 分片范围异常"
        );
        let mut blocks: Vec<_> = data.chunks(BLOCK).map(sha256).collect();
        // A single short file has its own minimal tree. A short last piece of
        // a larger file still spans a full piece layer subtree.
        if self.count > 1 {
            blocks.resize(self.piece as usize / BLOCK, [0; 32]);
        }
        ensure!(root(blocks, BLOCK as u32) == expected, "V2 分片校验失败");
        if let Some(v1) = &self.hybrid {
            let global = self.first + index;
            let offset = u64::from(global) * u64::from(self.piece);
            let size = (v1.total_bytes - offset).min(self.piece.into()) as usize;
            let mut remaining = size
                .checked_sub(data.len())
                .context("混合种子分片范围异常")?;
            let mut ctx = digest::Context::new(&digest::SHA1_FOR_LEGACY_USE_ONLY);
            ctx.update(data);
            while remaining > 0 {
                let n = remaining.min(BLOCK);
                ctx.update(&[0u8; BLOCK][..n]);
                remaining -= n;
            }
            let begin = global as usize * 20;
            ensure!(
                ctx.finish().as_ref() == &v1.pieces[begin..begin + 20],
                "混合种子 V1 分片校验失败"
            );
        }
        Ok(())
    }
}

#[cfg(test)]
#[test]
fn seek_proof_authenticates_a_late_window_and_its_siblings() -> Result<()> {
    let mut layer: Vec<Hash> = (0..1030u32).map(|i| sha256(&i.to_be_bytes())).collect();
    layer.resize(2048, [0; 32]);
    let layout = Layout {
        wire: librqbit::dht::Id20::default(),
        root: root(layer.clone(), BLOCK as u32),
        count: 1030,
        total: 1030,
        first: 0,
        piece: BLOCK as u32,
        bytes: 1030 * BLOCK as u64,
        layer: None,
        hybrid: None,
    };
    let index = 1029;
    let mut window = Window::default();
    let mut reply = Window::request(&layout, index).to_vec();
    assert_eq!(
        reply[32..],
        [0u32, 1024, 512, 10].map(u32::to_be_bytes).concat()
    );
    reply.extend_from_slice(&layer[1024..1536].concat());
    reply.extend_from_slice(&root(layer[1536..].to_owned(), BLOCK as u32));
    reply.extend_from_slice(&root(layer[..1024].to_owned(), BLOCK as u32));
    let mut wrong = reply.clone();
    *wrong.last_mut().unwrap() ^= 1;
    assert!(window.accept(&layout, index, &wrong).is_err());
    assert!(window.known(&layout, index).is_none());
    window.accept(&layout, index, &reply)?;
    assert_eq!(window.known(&layout, index), Some(layer[index as usize]));
    assert_eq!(window.known(&layout, 1023), None);
    assert!(window.accept(&layout, 0, &reply).is_err());
    Ok(())
}
