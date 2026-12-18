//! Counterpart of dxFeed's `OrderBookModel`: a per-order book for one symbol,
//! fed by a hub subscription.
//!
//! Same responsibilities as the Java model:
//! - per source: snapshot and transaction handling (events wait while a
//!   snapshot or transaction is in progress; a completed snapshot replaces
//!   everything the source had), removals via `REMOVE_EVENT`;
//! - an index of live orders per source (order index -> node);
//! - buy and sell books in price-time priority: every change takes the order
//!   out of the book and puts it back with its new state, as Java does.
//!
//! Different data structures, same capability: Java keeps each side in a
//! balanced tree of individual orders and each source's index in a sorted
//! array. Here each side is a sorted list of price levels, each level a
//! queue of node ids in time priority, and the source index is a compact
//! hash table of node ids; nodes live in chunked storage.
//! Iterating the book still yields every individual order in price-time
//! order.

use crate::event::{flags, same_sym, Order, Scope, Side, Sym};
use crate::hub::{AgentId, Hub};
use crate::slab::Chunked;
use crate::table::IdTable;
use std::sync::{Arc, Mutex};

const NOT_CHANGED: u32 = u32::MAX;

pub struct OrderBookModel {
    state: Arc<Mutex<ModelState>>,
    attached: Option<(Arc<Hub>, AgentId)>,
}

impl Default for OrderBookModel {
    fn default() -> Self {
        Self::new()
    }
}

impl OrderBookModel {
    pub fn new() -> OrderBookModel {
        OrderBookModel { state: Arc::new(Mutex::new(ModelState::default())), attached: None }
    }

    /// Subscribes to `symbol` on the hub (dxFeed: setSymbol + attach).
    pub fn attach(&mut self, hub: &Arc<Hub>, symbol: &str) {
        self.close();
        self.state.lock().unwrap().symbol = Some(crate::event::sym(symbol));
        let st = self.state.clone();
        let id = hub.subscribe(&[symbol], Box::new(move |events: &mut Vec<Order>| st.lock().unwrap().events_received(events)));
        self.attached = Some((hub.clone(), id));
    }

    /// Unsubscribes and frees the book.
    pub fn close(&mut self) {
        if let Some((hub, id)) = self.attached.take() {
            hub.unsubscribe(id);
        }
        *self.state.lock().unwrap() = ModelState::default();
    }

    /// {buy orders, sell orders, buy total size, sell total size}, summed by
    /// walking the books in order, as the Java harness does.
    pub fn book_state(&self) -> [f64; 4] {
        let st = self.state.lock().unwrap();
        let mut s = [0.0; 4];
        st.for_each_book(true, |o| {
            s[0] += 1.0;
            s[2] += o.size;
        });
        st.for_each_book(false, |o| {
            s[1] += 1.0;
            s[3] += o.size;
        });
        s
    }

    /// Orders currently in the books (O(1)).
    pub fn order_count(&self) -> usize {
        let st = self.state.lock().unwrap();
        st.buy.len + st.sell.len
    }

    /// Visits every buy (then sell) order in price-time priority.
    pub fn for_each_order(&self, side: Side, mut f: impl FnMut(&Order)) {
        let st = self.state.lock().unwrap();
        st.for_each_book(side == Side::Buy, &mut f);
    }

    /// Number of batches that changed the book (listeners would fire this often).
    pub fn changes(&self) -> u64 {
        self.state.lock().unwrap().changes
    }
}

impl Drop for OrderBookModel {
    fn drop(&mut self) {
        if let Some((hub, id)) = self.attached.take() {
            hub.unsubscribe(id);
        }
    }
}

#[derive(Default)]
struct ModelState {
    symbol: Option<Sym>,
    sources: Vec<Source>, // sorted by source id; usually one
    nodes: Chunked<Node>,
    free: Vec<u32>,
    changed: Vec<(u32, Option<Order>)>, // node, its new value
    process_now: Vec<Order>,
    buy: Book,
    sell: Book,
    changes: u64,
}

struct Source {
    id: u32,
    index: IdTable, // order index -> node (key read from Node::key)
    snapshot_part: bool,
    snapshot_full: bool,
    tx: bool,
    pending: Vec<Order>,
}

struct Node {
    value: Option<Order>,
    key: i64, // order index, also while the value is still pending
    changed_at: u32,
    in_book: bool,
}

impl ModelState {
    fn for_each_book(&self, buy: bool, f: impl FnMut(&Order)) {
        let book = if buy { &self.buy } else { &self.sell };
        let resolve = |idx: i64| {
            let si = self.sources.binary_search_by_key(&((idx >> 32) as u32), |s| s.id).expect("source");
            self.sources[si].index.get(idx, |n| self.nodes.get(n).key).expect("indexed")
        };
        book.for_each(&self.nodes, resolve, f);
    }

    fn events_received(&mut self, events: &mut Vec<Order>) {
        let Some(symbol) = self.symbol.clone() else {
            events.clear();
            return;
        };
        let mut trim = false;
        for ev in events.drain(..) {
            if !same_sym(&ev.symbol, &symbol) {
                continue;
            }
            let si = self.source_index(ev.source());
            trim |= self.snapshot_and_tx(si, ev);
        }
        if !self.process_now.is_empty() {
            let mut now = std::mem::take(&mut self.process_now);
            for ev in now.drain(..) {
                let si = self.source_index(ev.source());
                self.process_event(si, ev);
            }
            if trim {
                now.shrink_to_fit();
            }
            self.process_now = now;
        }
        self.notify_changed(trim);
    }

    fn source_index(&mut self, id: u32) -> usize {
        match self.sources.binary_search_by_key(&id, |s| s.id) {
            Ok(i) => i,
            Err(i) => {
                self.sources.insert(i, Source { id, index: IdTable::default(), snapshot_part: false, snapshot_full: false, tx: false, pending: Vec::new() });
                i
            }
        }
    }

    /// Returns true when a snapshot just completed (hint to trim buffers).
    fn snapshot_and_tx(&mut self, si: usize, ev: Order) -> bool {
        let f = ev.event_flags;
        let src = &mut self.sources[si];
        src.tx = f & flags::TX_PENDING != 0;
        if f & flags::SNAPSHOT_BEGIN != 0 {
            src.snapshot_part = true;
            src.snapshot_full = false;
            src.pending.clear();
        }
        if src.snapshot_part && is_snapshot_end(&ev) {
            src.snapshot_part = false;
            src.snapshot_full = true;
        }
        if src.tx || src.snapshot_part {
            src.pending.push(ev);
            return false;
        }
        let trim = src.snapshot_full;
        if src.snapshot_full {
            src.snapshot_full = false;
            self.clear_source(si);
        }
        let src = &mut self.sources[si];
        if !src.pending.is_empty() {
            self.process_now.append(&mut src.pending);
            if trim {
                src.pending.shrink_to_fit();
            }
        }
        self.process_now.push(ev);
        trim
    }

    fn clear_source(&mut self, si: usize) {
        let index = std::mem::take(&mut self.sources[si].index);
        for n in index.ids() {
            let slot = self.make_changed(n);
            self.changed[slot].1 = None;
        }
    }

    fn process_event(&mut self, si: usize, mut ev: Order) {
        let remove = ev.event_flags & flags::REMOVE_EVENT != 0;
        let idx = ev.index;
        let nodes = &self.nodes;
        let n = if remove {
            match self.sources[si].index.remove(idx, |n| nodes.get(n).key) {
                Some(n) => n,
                None => return, // removing something we don't have
            }
        } else {
            match self.sources[si].index.get(idx, |n| nodes.get(n).key) {
                Some(n) => n,
                None => {
                    let n = alloc_node(&mut self.nodes, &mut self.free, idx);
                    let nodes = &self.nodes;
                    self.sources[si].index.insert(idx, n, |n| nodes.get(n).key);
                    n
                }
            }
        };
        let slot = self.make_changed(n);
        if remove {
            self.changed[slot].1 = None;
        } else {
            ev.event_flags = 0;
            self.changed[slot].1 = Some(ev);
        }
    }

    #[inline]
    fn make_changed(&mut self, n: u32) -> usize {
        let node = self.nodes.get_mut(n);
        if node.changed_at == NOT_CHANGED {
            node.changed_at = self.changed.len() as u32;
            self.changed.push((n, None));
        }
        node.changed_at as usize
    }

    fn notify_changed(&mut self, trim: bool) {
        if self.changed.is_empty() {
            return;
        }
        let mut changed = std::mem::take(&mut self.changed);
        let mut book_changed = false;
        for (n, new_value) in changed.drain(..) {
            // take the old state out of the book
            let old = {
                let node = self.nodes.get(n);
                if node.in_book {
                    let v = node.value.as_ref().unwrap();
                    Some((is_buy(v), keys(v)))
                } else {
                    None
                }
            };
            if let Some((buy, k)) = old {
                let book = if buy { &mut self.buy } else { &mut self.sell };
                book.remove(n, k, buy, &self.nodes);
                book_changed = true;
            }
            // commit
            let node = self.nodes.get_mut(n);
            node.changed_at = NOT_CHANGED;
            node.in_book = false;
            node.value = new_value;
            match &node.value {
                Some(v) if v.has_size() || v.scope() == Scope::Composite => {
                    let (buy, k) = (is_buy(v), keys(v));
                    node.in_book = true;
                    let book = if buy { &mut self.buy } else { &mut self.sell };
                    book.insert(n, k, buy, &self.nodes);
                    book_changed = true;
                }
                Some(_) => {}
                None => self.free.push(n),
            }
        }
        if trim {
            changed.shrink_to_fit();
        }
        self.changed = changed;
        if self.free.len() == self.nodes.len() {
            // book emptied: give the node storage back
            self.nodes.clear();
            self.free = Vec::new();
        }
        if book_changed {
            self.changes += 1;
        }
    }
}

fn alloc_node(nodes: &mut Chunked<Node>, free: &mut Vec<u32>, key: i64) -> u32 {
    if let Some(n) = free.pop() {
        let node = nodes.get_mut(n);
        node.key = key;
        return n;
    }
    nodes.push(Node { value: None, key, changed_at: NOT_CHANGED, in_book: false })
}

fn is_snapshot_end(ev: &Order) -> bool {
    // modern flags, or the legacy "(int) index == 0" marker the Java model also accepts
    ev.event_flags & (flags::SNAPSHOT_END | flags::SNAPSHOT_SNIP) != 0 || ev.index as i32 == 0
}

fn is_buy(o: &Order) -> bool {
    o.side() == Side::Buy
}

/// Total-order bits of an f64 (ascending).
#[inline]
fn sortable(x: f64) -> u64 {
    let b = x.to_bits();
    if b >> 63 == 1 {
        !b
    } else {
        b | (1 << 63)
    }
}

#[derive(Clone, Copy)]
struct Keys {
    price_asc: u64,
    individual: bool,
    /// aggregated entries only: larger size first
    class: u64,
    time_sequence: i64,
    index: i64,
}

#[inline]
fn keys(o: &Order) -> Keys {
    Keys {
        price_asc: sortable(o.price),
        individual: o.scope() == Scope::Order,
        class: !sortable(o.size),
        time_sequence: o.time_sequence,
        index: o.index,
    }
}

/// Order of aggregated entries within a level: larger size, then time, then index.
#[inline]
fn agg_key(nodes: &Chunked<Node>, n: u32) -> (u64, i64, i64) {
    let k = keys(nodes.get(n).value.as_ref().unwrap());
    (k.class, k.time_sequence, k.index)
}

/// One side of the book: price levels best-first.
#[derive(Default)]
struct Book {
    levels: Vec<Level>,
    len: usize,
}

/// A price level. Aggregated entries (rare) come first; individual orders
/// follow in time priority, their sort keys stored inline so finding one
/// never touches the nodes themselves (that would be a cache miss per step).
struct Level {
    key: u64, // best-first: buy uses the complement of the price bits
    aggregated: Vec<u32>,
    orders: Vec<(i64, i64)>, // (time_sequence, index), ascending
}

impl Book {
    #[inline]
    fn level_key(k: &Keys, buy: bool) -> u64 {
        if buy {
            !k.price_asc
        } else {
            k.price_asc
        }
    }

    fn insert(&mut self, n: u32, k: Keys, buy: bool, nodes: &Chunked<Node>) {
        let lk = Self::level_key(&k, buy);
        let li = match self.levels.binary_search_by_key(&lk, |l| l.key) {
            Ok(i) => i,
            Err(i) => {
                self.levels.insert(i, Level { key: lk, aggregated: Vec::new(), orders: Vec::new() });
                i
            }
        };
        let level = &mut self.levels[li];
        if k.individual {
            let e = (k.time_sequence, k.index);
            match level.orders.last() {
                Some(last) if *last >= e => {
                    let pos = level.orders.partition_point(|x| *x < e);
                    level.orders.insert(pos, e);
                }
                _ => level.orders.push(e), // newest order: append
            }
        } else {
            let key = (k.class, k.time_sequence, k.index);
            let pos = level.aggregated.partition_point(|&m| agg_key(nodes, m) < key);
            level.aggregated.insert(pos, n);
        }
        self.len += 1;
    }

    fn remove(&mut self, n: u32, k: Keys, buy: bool, nodes: &Chunked<Node>) {
        let lk = Self::level_key(&k, buy);
        let Ok(li) = self.levels.binary_search_by_key(&lk, |l| l.key) else { return };
        let level = &mut self.levels[li];
        let removed = if k.individual {
            let e = (k.time_sequence, k.index);
            match level.orders.binary_search(&e) {
                Ok(pos) => {
                    level.orders.remove(pos);
                    true
                }
                Err(_) => false,
            }
        } else {
            let key = (k.class, k.time_sequence, k.index);
            let pos = level.aggregated.partition_point(|&m| agg_key(nodes, m) < key);
            if level.aggregated.get(pos) == Some(&n) {
                level.aggregated.remove(pos);
                true
            } else {
                false
            }
        };
        if removed {
            self.len -= 1;
            if level.orders.is_empty() && level.aggregated.is_empty() {
                self.levels.remove(li);
            }
        }
    }

    /// Visits entries in price-time priority; `resolve` maps an order index
    /// to its node.
    fn for_each(&self, nodes: &Chunked<Node>, resolve: impl Fn(i64) -> u32, mut f: impl FnMut(&Order)) {
        for l in &self.levels {
            for &n in &l.aggregated {
                f(nodes.get(n).value.as_ref().unwrap());
            }
            for &(_, idx) in &l.orders {
                f(nodes.get(resolve(idx)).value.as_ref().unwrap());
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::event::{sym, SOURCE_NTV};

    fn order(symbol: &Sym, idx: u32, side: Side, price: f64, size: f64, t: i64) -> Order {
        let mut o = Order::new(symbol.clone());
        o.set_index(SOURCE_NTV, idx);
        o.set_scope(Scope::Order);
        o.set_side(side);
        o.price = price;
        o.size = size;
        o.set_time_millis(t);
        o
    }
    fn removal(symbol: &Sym, idx: u32) -> Order {
        let mut o = Order::new(symbol.clone());
        o.set_index(SOURCE_NTV, idx);
        o.size = 0.0;
        o.event_flags = flags::REMOVE_EVENT;
        o
    }

    #[test]
    fn book_in_price_time_priority() {
        let hub = Arc::new(Hub::new());
        let mut m = OrderBookModel::new();
        m.attach(&hub, "S");
        let s = sym("S");
        hub.publish(&[
            order(&s, 1, Side::Buy, 100.0, 5.0, 1000),
            order(&s, 2, Side::Buy, 101.0, 3.0, 1001),
            order(&s, 3, Side::Buy, 101.0, 2.0, 1002),
            order(&s, 4, Side::Sell, 103.0, 7.0, 1003),
            order(&s, 5, Side::Sell, 102.0, 1.0, 1004),
        ]);
        let mut bids = vec![];
        m.for_each_order(Side::Buy, |o| bids.push(o.index & 0xFFFF_FFFF));
        assert_eq!(bids, vec![2, 3, 1]);
        let mut asks = vec![];
        m.for_each_order(Side::Sell, |o| asks.push(o.index & 0xFFFF_FFFF));
        assert_eq!(asks, vec![5, 4]);
        assert_eq!(m.book_state(), [3.0, 2.0, 10.0, 8.0]);

        // update moves an order to the back of its level (new time), removal drops it
        hub.publish(&[order(&s, 2, Side::Buy, 101.0, 4.0, 1005), removal(&s, 1)]);
        let mut bids = vec![];
        m.for_each_order(Side::Buy, |o| bids.push(o.index & 0xFFFF_FFFF));
        assert_eq!(bids, vec![3, 2]);
        assert_eq!(m.book_state(), [2.0, 2.0, 6.0, 8.0]);
    }

    #[test]
    fn late_subscriber_gets_snapshot_and_hub_drops_noops() {
        let hub = Arc::new(Hub::new());
        let mut first = OrderBookModel::new();
        first.attach(&hub, "S");
        let s = sym("S");
        hub.publish(&[order(&s, 1, Side::Buy, 100.0, 5.0, 1000), order(&s, 2, Side::Sell, 101.0, 6.0, 1000)]);
        let mut late = OrderBookModel::new();
        late.attach(&hub, "S");
        assert_eq!(late.book_state(), [1.0, 1.0, 5.0, 6.0]);

        let before = first.changes();
        hub.publish(&[order(&s, 1, Side::Buy, 100.0, 5.0, 1000)]); // unchanged
        hub.publish(&[removal(&s, 99)]); // unknown
        assert_eq!(first.changes(), before);
    }

    #[test]
    fn unsubscribing_last_listener_frees_hub_storage() {
        let hub = Arc::new(Hub::new());
        let mut m = OrderBookModel::new();
        m.attach(&hub, "S");
        let s = sym("S");
        hub.publish(&[order(&s, 1, Side::Buy, 100.0, 5.0, 1000)]);
        assert_eq!(hub.stored_records(), 1);
        m.close();
        assert_eq!(hub.stored_records(), 0);
        assert_eq!(m.order_count(), 0);
    }

    #[test]
    fn transactions_are_applied_atomically() {
        let hub = Arc::new(Hub::new());
        let mut m = OrderBookModel::new();
        m.attach(&hub, "S");
        let s = sym("S");
        let mut a = order(&s, 1, Side::Buy, 100.0, 5.0, 1000);
        a.event_flags = flags::TX_PENDING;
        hub.publish(&[a]);
        assert_eq!(m.order_count(), 0, "held while the transaction is pending");
        hub.publish(&[order(&s, 2, Side::Buy, 99.0, 1.0, 1001)]);
        assert_eq!(m.order_count(), 2);
    }
}
