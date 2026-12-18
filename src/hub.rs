//! In-process hub: the counterpart of QD's Collector with the History
//! contract that dxFeed uses for indexed events such as Order.
//!
//! - The publisher converts events into records (`record::encode`).
//! - Per subscribed symbol, the hub keeps the latest record of every live
//!   order (so a new subscriber gets a snapshot), drops removals of unknown
//!   orders and updates that change nothing (as QD does), and copies each
//!   record into the buffer of every agent subscribed to that symbol.
//! - Data for a symbol is kept only while someone is subscribed to it.
//! - After the batch, agents with pending records get them as events
//!   (`record::decode`) through their listener, outside the hub lock.
//!
//! The hub is thread-safe (one mutex), like QD's collector; the benchmarks
//! use it from one thread, as the Java side does with its synchronous
//! executor, so the lock is uncontended on both sides.

use crate::event::{flags, Order, Sym};
use crate::fxhash::FxHashMap;
use crate::record::{self, OrderRecord};
use crate::slab::Chunked;
use crate::table::IdTable;
use std::sync::{Arc, Mutex};

/// Receives each delivered batch; it may take the events (drain the vec).
pub type Listener = Box<dyn FnMut(&mut Vec<Order>) + Send>;

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub struct AgentId(u32);

pub struct Hub {
    state: Mutex<State>,
}

/// Id -> name tables, shared copy-on-write with deliveries (cloning the
/// Arc is all a delivery costs; a new symbol copies the table only if a
/// delivery still holds the old one).
#[derive(Default, Clone)]
struct Names {
    symbols: Vec<Sym>,
    mmids: Vec<Sym>, // id 0 = none
}

#[derive(Default)]
struct State {
    symbol_ids: FxHashMap<Sym, u32>,
    mmid_ids: FxHashMap<Sym, u32>,
    names: Arc<Names>,
    stores: Vec<Store>,
    agents: Vec<Option<Agent>>,
    ready: Vec<u32>,
    spare_deliveries: Vec<Delivery>,
}

/// Latest record of every live order for one symbol: records packed densely
/// in chunked storage plus an index -> position table (removal moves the
/// last record into the hole).
#[derive(Default)]
struct Store {
    records: Chunked<OrderRecord>,
    pos: IdTable,
    agents: Vec<u32>,
}

struct Agent {
    symbols: Vec<u32>,
    pending: Vec<(u32, OrderRecord)>, // (symbol id, record)
    listener: Option<Listener>,
    queued: bool,
}

struct Delivery {
    agent: u32,
    records: Vec<(u32, OrderRecord)>,
    events: Vec<Order>,
    listener: Option<Listener>,
}

impl Default for Hub {
    fn default() -> Self {
        Self::new()
    }
}

impl Hub {
    pub fn new() -> Hub {
        let mut st = State::default();
        Arc::make_mut(&mut st.names).mmids.push(crate::event::sym("")); // id 0 = no market maker
        Hub { state: Mutex::new(st) }
    }

    /// Publishes a batch of events (dxFeed: `DXPublisher.publishEvents`).
    /// Subscribers' listeners have run by the time this returns.
    pub fn publish(&self, events: &[Order]) {
        let (deliveries, names) = {
            let mut st = self.state.lock().unwrap();
            for e in events {
                let sym = st.symbol_id(&e.symbol);
                let mmid = match &e.market_maker {
                    None => 0,
                    Some(m) => st.mmid_id(m),
                };
                st.process(sym, record::encode(e, mmid));
            }
            (st.take_ready(), st.names.clone())
        };
        self.deliver(deliveries, &names);
    }

    /// Subscribes to `symbols`; the listener first receives a snapshot of
    /// what the hub already holds (dxFeed: attaching a subscription).
    pub fn subscribe(&self, symbols: &[&str], listener: Listener) -> AgentId {
        let (id, deliveries) = {
            let mut st = self.state.lock().unwrap();
            let id = match st.agents.iter().position(|a| a.is_none()) {
                Some(i) => i as u32,
                None => {
                    st.agents.push(None);
                    (st.agents.len() - 1) as u32
                }
            };
            st.agents[id as usize] = Some(Agent { symbols: Vec::new(), pending: Vec::new(), listener: Some(listener), queued: false });
            for s in symbols {
                let sid = st.symbol_id(&crate::event::sym(s));
                st.stores[sid as usize].agents.push(id);
                let snapshot = st.snapshot(sid);
                let agent = st.agents[id as usize].as_mut().unwrap();
                agent.symbols.push(sid);
                agent.pending.extend(snapshot.into_iter().map(|r| (sid, r)));
                if !agent.queued {
                    agent.queued = true;
                    st.ready.push(id);
                }
            }
            (AgentId(id), (st.take_ready(), st.names.clone()))
        };
        self.deliver(deliveries.0, &deliveries.1);
        id
    }

    /// Removes a subscription. Symbols nobody subscribes to anymore drop
    /// their stored data, as QD's collector does.
    pub fn unsubscribe(&self, id: AgentId) {
        let mut st = self.state.lock().unwrap();
        let Some(agent) = st.agents.get_mut(id.0 as usize).and_then(|a| a.take()) else { return };
        for sid in agent.symbols {
            let store = &mut st.stores[sid as usize];
            store.agents.retain(|&a| a != id.0);
            if store.agents.is_empty() {
                store.records.clear();
                store.pos.clear();
            }
        }
        st.ready.retain(|&a| a != id.0);
    }

    fn deliver(&self, mut deliveries: Vec<Delivery>, names: &Names) {
        for d in deliveries.iter_mut() {
            d.events.clear();
            d.events.extend(d.records.iter().map(|(sid, r)| {
                let mm = if r.mmid == 0 { None } else { Some(&names.mmids[r.mmid as usize]) };
                record::decode(r, &names.symbols[*sid as usize], mm)
            }));
            d.records.clear();
            if let Some(l) = d.listener.as_mut() {
                l(&mut d.events);
            }
        }
        if !deliveries.is_empty() {
            self.recycle(deliveries);
        }
    }

    // Hand buffers and listeners back to their agents.
    fn recycle(&self, mut deliveries: Vec<Delivery>) {
        let mut st = self.state.lock().unwrap();
        for d in deliveries.drain(..) {
            if let Some(Some(agent)) = st.agents.get_mut(d.agent as usize) {
                if agent.listener.is_none() {
                    agent.listener = d.listener;
                }
                if agent.pending.is_empty() {
                    agent.pending = d.records; // keep the capacity
                }
            }
            let mut spare = d.events;
            spare.clear();
            st.spare_deliveries.push(Delivery { agent: 0, records: Vec::new(), events: spare, listener: None });
        }
        st.spare_deliveries.truncate(64);
    }

    /// Bytes held by stored records (for reporting).
    pub fn stored_records(&self) -> usize {
        self.state.lock().unwrap().stores.iter().map(|s| s.records.len()).sum()
    }
}

impl State {
    fn symbol_id(&mut self, s: &Sym) -> u32 {
        if let Some(&id) = self.symbol_ids.get(s) {
            return id;
        }
        let id = self.names.symbols.len() as u32;
        Arc::make_mut(&mut self.names).symbols.push(s.clone());
        self.symbol_ids.insert(s.clone(), id);
        self.stores.push(Store::default());
        id
    }

    fn mmid_id(&mut self, s: &Sym) -> u32 {
        if s.is_empty() {
            return 0;
        }
        if let Some(&id) = self.mmid_ids.get(s) {
            return id;
        }
        let id = self.names.mmids.len() as u32;
        Arc::make_mut(&mut self.names).mmids.push(s.clone());
        self.mmid_ids.insert(s.clone(), id);
        id
    }

    #[inline]
    fn process(&mut self, sid: u32, mut rec: OrderRecord) {
        let store = &mut self.stores[sid as usize];
        if store.agents.is_empty() {
            return; // nobody subscribed: QD keeps nothing
        }
        if rec.event_flags & flags::REMOVE_EVENT != 0 {
            let records = &store.records;
            let Some(p) = store.pos.remove(rec.index, |i| records.get(i).index) else { return };
            let last = (store.records.len() - 1) as u32;
            if p != last {
                let moved = store.records.get(last).index;
                let records = &store.records;
                store.pos.repoint(moved, p, |i| records.get(i).index);
            }
            store.records.swap_remove(p);
        } else {
            let event_flags = rec.event_flags;
            rec.event_flags = 0; // stored without transient flags
            let records = &store.records;
            match store.pos.get(rec.index, |i| records.get(i).index) {
                Some(p) => {
                    let slot = store.records.get_mut(p);
                    if slot.same_data(&rec) {
                        return; // unchanged: nothing to deliver
                    }
                    *slot = rec;
                }
                None => {
                    let p = store.records.push(rec);
                    let records = &store.records;
                    store.pos.insert(rec.index, p, |i| records.get(i).index);
                }
            }
            rec.event_flags = event_flags;
        }
        for i in 0..store.agents.len() {
            let a = store.agents[i];
            let agent = self.agents[a as usize].as_mut().unwrap();
            agent.pending.push((sid, rec));
            if !agent.queued {
                agent.queued = true;
                self.ready.push(a);
            }
        }
    }

    /// Snapshot of a symbol for a new subscriber: newest index first, the
    /// first record flagged SNAPSHOT_BEGIN and the last SNAPSHOT_END; an empty
    /// symbol gets one virtual "removed" record carrying both flags.
    fn snapshot(&self, sid: u32) -> Vec<OrderRecord> {
        let store = &self.stores[sid as usize];
        if store.records.is_empty() {
            return vec![OrderRecord { event_flags: flags::SNAPSHOT_BEGIN | flags::SNAPSHOT_END | flags::REMOVE_EVENT, ..Default::default() }];
        }
        let mut v: Vec<OrderRecord> = store.records.iter().copied().collect();
        v.sort_unstable_by(|a, b| b.index.cmp(&a.index));
        v[0].event_flags |= flags::SNAPSHOT_BEGIN;
        let n = v.len();
        v[n - 1].event_flags |= flags::SNAPSHOT_END;
        v
    }

    fn take_ready(&mut self) -> Vec<Delivery> {
        let mut out = Vec::with_capacity(self.ready.len());
        for a in std::mem::take(&mut self.ready) {
            let Some(agent) = self.agents[a as usize].as_mut() else { continue };
            agent.queued = false;
            let mut d = self.spare_deliveries.pop().unwrap_or(Delivery { agent: 0, records: Vec::new(), events: Vec::new(), listener: None });
            d.agent = a;
            d.records = std::mem::take(&mut agent.pending);
            d.listener = agent.listener.take();
            out.push(d);
        }
        out
    }
}
