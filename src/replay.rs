//! A feed stream resolved into full order states, mirroring the Java
//! harness' `DxFeedBench.Replay`: dxFeed events carry an order's complete
//! state, so "modify size to X" is published as the whole new order. Doing
//! this before timing keeps lookups out of the measured loop on both sides.

use crate::event::{flags, Order, Scope, Side, Sym, SOURCE_NTV};
use crate::feed::{self, Stream};
use std::collections::HashMap;
use std::path::Path;

const TIME_BASE_MS: i64 = 1_700_000_000_000;
const PRICE_SCALE: f64 = 1e-4;

pub struct Replay {
    pub symbol: Sym,
    pub n: usize,
    pub load_end: usize,
    pub churn_end: usize,
    pub index: Vec<u32>,
    pub price: Vec<f64>,
    pub size: Vec<f64>,
    pub buy: Vec<bool>,
    pub remove: Vec<bool>,
    pub time_ms: Vec<i64>,
    pub counts: [u64; 6],
    /// Expected book after load / churn / drain: {buy orders, sell orders, buy size, sell size}.
    pub expected: [[f64; 4]; 3],
}

impl Replay {
    pub fn load(symbol: &str, path: &Path) -> std::io::Result<Replay> {
        Ok(Replay::from_stream(symbol, &feed::read_stream(path)?))
    }

    pub fn from_stream(symbol: &str, s: &Stream) -> Replay {
        let n = s.ops.len();
        let mut r = Replay {
            symbol: crate::event::sym(symbol),
            n,
            load_end: s.load_end,
            churn_end: s.churn_end,
            index: Vec::with_capacity(n),
            price: Vec::with_capacity(n),
            size: Vec::with_capacity(n),
            buy: Vec::with_capacity(n),
            remove: Vec::with_capacity(n),
            time_ms: Vec::with_capacity(n),
            counts: s.counts,
            expected: [[0.0; 4]; 3],
        };
        let mut live: HashMap<u64, (i64, i64, u8)> = HashMap::new();
        let snapshot = |live: &HashMap<u64, (i64, i64, u8)>| {
            let mut e = [0.0; 4];
            for &(_, size, side) in live.values() {
                let s = side as usize;
                e[s] += 1.0;
                e[2 + s] += size as f64;
            }
            e
        };
        for (i, op) in s.ops.iter().enumerate() {
            let mut gone = false;
            let st = match op.kind {
                feed::ADD => {
                    live.insert(op.order_id, (op.price, op.size, op.side));
                    live[&op.order_id]
                }
                _ => {
                    let st = live.get_mut(&op.order_id).expect("op on unknown order");
                    match op.kind {
                        feed::MODIFY => st.1 = op.size,
                        feed::REPLACE => {
                            st.0 = op.price;
                            st.1 = op.size;
                        }
                        feed::EXECUTE => {
                            st.1 -= op.size;
                            gone = st.1 == 0;
                        }
                        feed::PARTIAL => {
                            st.1 = op.size;
                            gone = st.1 == 0;
                        }
                        _ => gone = true, // cancel
                    }
                    *st
                }
            };
            // low 32 bits hold the order (+1 keeps (int) index != 0, a legacy snapshot marker)
            let idx = (op.order_id & ((1u64 << 40) - 1)) + 1;
            assert!(idx < 1 << 32, "order index does not fit 32 bits");
            r.index.push(idx as u32);
            r.price.push(st.0 as f64 * PRICE_SCALE);
            r.size.push(if gone { 0.0 } else { st.1 as f64 });
            r.buy.push(st.2 == feed::BUY);
            r.remove.push(gone);
            r.time_ms.push(TIME_BASE_MS + op.time / 1_000_000);
            if gone {
                live.remove(&op.order_id);
            }
            if i + 1 == s.load_end {
                r.expected[0] = snapshot(&live);
            }
            if i + 1 == s.churn_end {
                r.expected[1] = snapshot(&live);
            }
        }
        if s.load_end == 0 {
            r.expected[0] = snapshot(&live);
        }
        if s.churn_end == s.load_end {
            r.expected[1] = r.expected[0];
        }
        r.expected[2] = snapshot(&live);
        r
    }

    pub fn phase_range(&self, phase: usize) -> std::ops::Range<usize> {
        match phase {
            0 => 0..self.load_end,
            1 => self.load_end..self.churn_end,
            _ => self.churn_end..self.n,
        }
    }

    /// Writes event `i` into `o`, exactly the fields the Java publisher sets.
    #[inline]
    pub fn fill(&self, i: usize, o: &mut Order) {
        if !std::sync::Arc::ptr_eq(&o.symbol, &self.symbol) {
            o.symbol = self.symbol.clone();
        }
        o.set_index(SOURCE_NTV, self.index[i]);
        o.set_scope(Scope::Order);
        o.set_side(if self.buy[i] { Side::Buy } else { Side::Sell });
        o.price = self.price[i];
        o.size = self.size[i];
        o.set_time_millis(self.time_ms[i]);
        o.event_flags = if self.remove[i] { flags::REMOVE_EVENT } else { 0 };
    }
}

/// Publishes `range` of a replay in batches through a reusable event pool
/// (the Java side reuses its Order objects the same way).
pub struct Publisher {
    pool: Vec<Order>,
    batch: usize,
}

impl Publisher {
    pub fn new(batch: usize) -> Publisher {
        Publisher { pool: Vec::with_capacity(batch), batch }
    }

    pub fn publish(&mut self, hub: &crate::hub::Hub, r: &Replay, range: std::ops::Range<usize>) {
        let mut i = range.start;
        while i < range.end {
            let end = (i + self.batch).min(range.end);
            self.pool.truncate(end - i);
            while self.pool.len() < end - i {
                self.pool.push(Order::new(r.symbol.clone()));
            }
            for (k, o) in self.pool.iter_mut().enumerate() {
                r.fill(i + k, o);
            }
            hub.publish(&self.pool);
            i = end;
        }
    }
}
