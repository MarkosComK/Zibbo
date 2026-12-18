//! Seeded synthetic order feed (a port of the Zig generator on the `bench`
//! branch) and its binary file format, which the Java harness reads.
//!
//! File (little-endian): "ZBFEED01", u64 op count, u64 load_end,
//! u64 churn_end, then 48-byte ops.

use std::io::{self, Read, Write};
use std::path::Path;

#[derive(Clone, Debug)]
pub struct FeedConfig {
    pub num_symbols: usize,
    pub orders_per_symbol: usize,
    pub churn_ops: usize,
    pub price_levels: usize,
    pub price_tick: i64,
    pub mid_price: i64,
    pub size_min: i64,
    pub size_max: i64,
    pub cancel_rate: f32,
    pub execute_rate: f32,
    pub partial_rate: f32,
    pub replace_rate: f32,
    pub seed: u64,
}

impl Default for FeedConfig {
    fn default() -> Self {
        FeedConfig {
            num_symbols: 10,
            orders_per_symbol: 10_000,
            churn_ops: 200_000,
            price_levels: 200,
            price_tick: 100,
            mid_price: 10_000_000,
            size_min: 1,
            size_max: 1000,
            cancel_rate: 0.30,
            execute_rate: 0.40,
            partial_rate: 0.10,
            replace_rate: 0.05,
            seed: 42,
        }
    }
}

pub const ADD: u8 = 0;
pub const MODIFY: u8 = 1;
pub const REPLACE: u8 = 2;
pub const EXECUTE: u8 = 3;
pub const PARTIAL: u8 = 4;
pub const CANCEL: u8 = 5;
pub const KINDS: [&str; 6] = ["add", "modify", "replace", "execute", "partial", "cancel"];
pub const BUY: u8 = 0;
pub const SELL: u8 = 1;

/// One feed event, 48 bytes, same layout as the Zig `feed.Op`.
#[derive(Clone, Copy, Debug, Default, PartialEq)]
#[repr(C)]
pub struct Op {
    pub order_id: u64,
    pub price: i64,
    pub size: i64,
    pub time: i64,
    pub aux: u64,
    pub kind: u8,
    pub side: u8,
    pub _pad: [u8; 6],
}

pub struct Stream {
    pub ops: Vec<Op>,
    pub load_end: usize,
    pub churn_end: usize,
    pub counts: [u64; 6],
}

// ---- RNG: xoshiro256++ seeded with splitmix64 -------------------------------

pub struct Rng {
    s: [u64; 4],
}

impl Rng {
    pub fn new(seed: u64) -> Rng {
        let mut x = seed;
        let mut next = || {
            x = x.wrapping_add(0x9E37_79B9_7F4A_7C15);
            let mut z = x;
            z = (z ^ (z >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
            z = (z ^ (z >> 27)).wrapping_mul(0x94D0_49BB_1331_11EB);
            z ^ (z >> 31)
        };
        Rng { s: [next(), next(), next(), next()] }
    }
    pub fn next_u64(&mut self) -> u64 {
        let s = &mut self.s;
        let r = s[0].wrapping_add(s[3]).rotate_left(23).wrapping_add(s[0]);
        let t = s[1] << 17;
        s[2] ^= s[0];
        s[3] ^= s[1];
        s[1] ^= s[2];
        s[0] ^= s[3];
        s[2] ^= t;
        s[3] = s[3].rotate_left(45);
        r
    }
    /// Uniform in [0, n) (Lemire's method).
    pub fn below(&mut self, n: u64) -> u64 {
        let mut m = (self.next_u64() as u128) * (n as u128);
        if (m as u64) < n {
            let t = n.wrapping_neg() % n;
            while (m as u64) < t {
                m = (self.next_u64() as u128) * (n as u128);
            }
        }
        (m >> 64) as u64
    }
    pub fn range(&mut self, lo: i64, hi: i64) -> i64 {
        lo + self.below((hi - lo + 1) as u64) as i64
    }
    pub fn f32(&mut self) -> f32 {
        (self.next_u64() >> 40) as f32 / (1u64 << 24) as f32
    }
    pub fn f64(&mut self) -> f64 {
        (self.next_u64() >> 11) as f64 / (1u64 << 53) as f64
    }
    pub fn boolean(&mut self) -> bool {
        self.next_u64() >> 63 == 1
    }
    pub fn shuffle<T>(&mut self, v: &mut [T]) {
        for i in (1..v.len()).rev() {
            let j = self.below(i as u64 + 1) as usize;
            v.swap(i, j);
        }
    }
}

// ---- generator ------------------------------------------------------------------

#[derive(Clone, Copy)]
struct Live {
    id: u64,
    price: i64,
    size: i64,
    side: u8,
}

struct Gen<'a> {
    r: Rng,
    c: &'a FeedConfig,
    next_id: u64,
    time: i64,
    trade_id: u64,
    ops: Vec<Op>,
    counts: [u64; 6],
}

impl Gen<'_> {
    fn tick(&mut self) -> i64 {
        self.time += self.r.range(1, 1000);
        self.time
    }
    // prices cluster near the touch (u^2 skew)
    fn price(&mut self, side: u8) -> i64 {
        let per_side = (self.c.price_levels / 2).max(1);
        let u = self.r.f64();
        let k = ((u * u * per_side as f64) as usize).min(per_side - 1) as i64;
        if side == BUY {
            self.c.mid_price - self.c.price_tick * (1 + k)
        } else {
            self.c.mid_price + self.c.price_tick * (1 + k)
        }
    }
    fn size(&mut self) -> i64 {
        self.r.range(self.c.size_min, self.c.size_max)
    }
    fn push(&mut self, op: Op) {
        self.counts[op.kind as usize] += 1;
        self.ops.push(op);
    }
    fn op(&mut self, kind: u8, o: &Live, price: i64, size: i64, aux: u64) {
        let t = self.tick();
        self.push(Op { order_id: o.id, price, size, time: t, aux, kind, side: o.side, _pad: [0; 6] });
    }
    fn add(&mut self, live: &mut Vec<Live>) {
        let side = if self.r.boolean() { BUY } else { SELL };
        let o = Live { id: self.next_id, price: self.price(side), size: self.size(), side };
        self.next_id += 1;
        live.push(o);
        self.op(ADD, &o, o.price, o.size, 0);
    }
    fn mutate(&mut self, live: &mut Vec<Live>) {
        let pick = self.r.below(live.len() as u64) as usize;
        let mut o = live[pick];
        let u = self.r.f32();
        let c = self.c;
        if u < c.cancel_rate {
            self.op(CANCEL, &o, 0, 0, 0);
            live.swap_remove(pick);
        } else if u < c.cancel_rate + c.execute_rate {
            let full = o.size == 1 || self.r.f32() < 0.75;
            let qty = if full { o.size } else { self.r.range(1, o.size - 1) };
            self.trade_id += 1;
            self.op(EXECUTE, &o, o.price, qty, self.trade_id);
            if full {
                live.swap_remove(pick);
            } else {
                live[pick].size -= qty;
            }
        } else if u < c.cancel_rate + c.execute_rate + c.partial_rate && o.size > 1 {
            let remaining = self.r.range(1, o.size - 1);
            self.op(PARTIAL, &o, 0, remaining, 0);
            live[pick].size = remaining;
        } else if u < c.cancel_rate + c.execute_rate + c.partial_rate + c.replace_rate {
            o.price = self.price(o.side);
            o.size = self.size();
            self.op(REPLACE, &o, o.price, o.size, 0);
            live[pick] = o;
        } else {
            o.size = self.size();
            self.op(MODIFY, &o, 0, o.size, 0);
            live[pick] = o;
        }
    }
}

/// Deterministic for a given (config, book_index): load, churn holding the
/// book near `orders_per_symbol`, then drain to empty.
pub fn generate(c: &FeedConfig, book_index: usize) -> Stream {
    let seed = c.seed ^ (book_index as u64 + 1).wrapping_mul(0x9E37_79B9_7F4A_7C15);
    let mut g = Gen { r: Rng::new(seed), c, next_id: (book_index as u64 + 1) << 40, time: 0, trade_id: 0, ops: Vec::with_capacity(c.orders_per_symbol * 2 + c.churn_ops * 3 / 2), counts: [0; 6] };
    let mut live: Vec<Live> = Vec::with_capacity(c.orders_per_symbol * 2);
    for _ in 0..c.orders_per_symbol {
        g.add(&mut live);
    }
    let load_end = g.ops.len();
    let target = c.orders_per_symbol;
    let (lo, hi) = (target - target / 20, target + target / 20);
    for _ in 0..c.churn_ops {
        let p_add = if live.len() < lo { 0.6 } else if live.len() > hi { 0.2 } else { 0.375 };
        if live.is_empty() || g.r.f32() < p_add {
            g.add(&mut live);
        } else {
            g.mutate(&mut live);
        }
    }
    let churn_end = g.ops.len();
    let mut rest = std::mem::take(&mut live);
    g.r.shuffle(&mut rest);
    for o in rest {
        if g.r.boolean() {
            g.op(CANCEL, &o, 0, 0, 0);
        } else {
            g.trade_id += 1;
            let id = g.trade_id;
            g.op(EXECUTE, &o, o.price, o.size, id);
        }
    }
    Stream { ops: g.ops, load_end, churn_end, counts: g.counts }
}

// ---- file I/O ---------------------------------------------------------------------

pub const MAGIC: &[u8; 8] = b"ZBFEED01";

pub fn write_stream(path: &Path, s: &Stream) -> io::Result<()> {
    let mut w = io::BufWriter::with_capacity(1 << 20, std::fs::File::create(path)?);
    w.write_all(MAGIC)?;
    for v in [s.ops.len() as u64, s.load_end as u64, s.churn_end as u64] {
        w.write_all(&v.to_le_bytes())?;
    }
    for op in &s.ops {
        let mut b = [0u8; 48];
        b[0..8].copy_from_slice(&op.order_id.to_le_bytes());
        b[8..16].copy_from_slice(&op.price.to_le_bytes());
        b[16..24].copy_from_slice(&op.size.to_le_bytes());
        b[24..32].copy_from_slice(&op.time.to_le_bytes());
        b[32..40].copy_from_slice(&op.aux.to_le_bytes());
        b[40] = op.kind;
        b[41] = op.side;
        w.write_all(&b)?;
    }
    w.flush()
}

pub fn read_stream(path: &Path) -> io::Result<Stream> {
    let mut bytes = Vec::new();
    std::fs::File::open(path)?.read_to_end(&mut bytes)?;
    let bad = || io::Error::new(io::ErrorKind::InvalidData, format!("{}: not a Zibbo feed file", path.display()));
    if bytes.len() < 32 || &bytes[0..8] != MAGIC {
        return Err(bad());
    }
    let u = |o: usize| u64::from_le_bytes(bytes[o..o + 8].try_into().unwrap());
    let (n, load_end, churn_end) = (u(8) as usize, u(16) as usize, u(24) as usize);
    if bytes.len() != 32 + n * 48 || load_end > churn_end || churn_end > n {
        return Err(bad());
    }
    let mut ops = Vec::with_capacity(n);
    let mut counts = [0u64; 6];
    for i in 0..n {
        let b = &bytes[32 + i * 48..32 + (i + 1) * 48];
        let g = |o: usize| u64::from_le_bytes(b[o..o + 8].try_into().unwrap());
        let op = Op { order_id: g(0), price: g(8) as i64, size: g(16) as i64, time: g(24) as i64, aux: g(32), kind: b[40], side: b[41], _pad: [0; 6] };
        if op.kind as usize >= 6 {
            return Err(bad());
        }
        counts[op.kind as usize] += 1;
        ops.push(op);
    }
    Ok(Stream { ops, load_end, churn_end, counts })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn stream_round_trips_and_drains_to_empty() {
        let c = FeedConfig { orders_per_symbol: 500, churn_ops: 3000, ..Default::default() };
        let s = generate(&c, 3);
        let mut live = std::collections::HashMap::new();
        for op in &s.ops {
            match op.kind {
                ADD => {
                    live.insert(op.order_id, op.size);
                }
                CANCEL => {
                    live.remove(&op.order_id);
                }
                EXECUTE => {
                    let v = live.get_mut(&op.order_id).unwrap();
                    *v -= op.size;
                    if *v == 0 {
                        live.remove(&op.order_id);
                    }
                }
                _ => {
                    // modify / replace / partial carry the order's new size
                    *live.get_mut(&op.order_id).expect("op on unknown order") = op.size;
                }
            }
        }
        assert!(live.is_empty());
        let dir = std::env::temp_dir().join(format!("zibbo-feed-test-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let p = dir.join("s.bin");
        write_stream(&p, &s).unwrap();
        let back = read_stream(&p).unwrap();
        assert_eq!(back.ops, s.ops);
        assert_eq!((back.load_end, back.churn_end), (s.load_end, s.churn_end));
        std::fs::remove_dir_all(&dir).ok();
    }
}
