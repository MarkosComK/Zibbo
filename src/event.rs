//! The `Order` event: the same fields as dxFeed's `com.dxfeed.event.market.Order`,
//! including the packed `flags` word (side, scope, exchange, action), so both
//! sides move the same payload through their chains.

use std::sync::Arc;

/// Event flags, same bit values as dxFeed's `IndexedEvent`.
pub mod flags {
    pub const TX_PENDING: u32 = 0x01;
    pub const REMOVE_EVENT: u32 = 0x02;
    pub const SNAPSHOT_BEGIN: u32 = 0x04;
    pub const SNAPSHOT_END: u32 = 0x08;
    pub const SNAPSHOT_SNIP: u32 = 0x10;
}

#[derive(Clone, Copy, PartialEq, Eq, Debug, Default)]
#[repr(u8)]
pub enum Side {
    #[default]
    Undefined = 0,
    Buy = 1,
    Sell = 2,
}

#[derive(Clone, Copy, PartialEq, Eq, Debug, Default, PartialOrd, Ord)]
#[repr(u8)]
pub enum Scope {
    #[default]
    Composite = 0,
    Regional = 1,
    AggregatePrice = 2,
    Order = 3,
}

/// A symbol (or market maker) name. `Arc<String>` is one pointer wide, like
/// a JVM reference; equality checks the pointer first.
pub type Sym = Arc<String>;

pub fn sym(s: &str) -> Sym {
    Arc::new(s.to_string())
}

#[inline]
pub fn same_sym(a: &Sym, b: &Sym) -> bool {
    Arc::ptr_eq(a, b) || a.as_str() == b.as_str()
}

/// Order source id for "NTV", composed like dxFeed's `OrderSource.composeId`.
/// Non-special sources sit in bits 32.. of the index.
pub const SOURCE_NTV: u32 = (b'N' as u32) << 16 | (b'T' as u32) << 8 | b'V' as u32;

// flags word layout (dxFeed OrderBase): action(4) << 11 | exchange(7) << 4 | scope(2) << 2 | side(2)
const SIDE_MASK: u32 = 0x3;
const SCOPE_SHIFT: u32 = 2;
const EXCHANGE_SHIFT: u32 = 4;
const ACTION_SHIFT: u32 = 11;

#[derive(Clone, Debug)]
pub struct Order {
    pub symbol: Sym,
    pub event_time: i64,
    pub event_flags: u32,
    /// Source id in bits 32.., per-source order index in bits 0..32.
    pub index: i64,
    /// seconds << 32 | millis << 22 | sequence (dxFeed layout).
    pub time_sequence: i64,
    pub time_nano_part: i32,
    pub flags: u32,
    pub action_time: i64,
    pub order_id: i64,
    pub aux_order_id: i64,
    pub price: f64,
    pub size: f64,
    pub executed_size: f64,
    pub count: i64,
    pub trade_id: i64,
    pub trade_price: f64,
    pub trade_size: f64,
    pub market_maker: Option<Sym>,
}

impl Order {
    pub fn new(symbol: Sym) -> Order {
        Order {
            symbol,
            event_time: 0,
            event_flags: 0,
            index: 0,
            time_sequence: 0,
            time_nano_part: 0,
            flags: 0,
            action_time: 0,
            order_id: 0,
            aux_order_id: 0,
            price: f64::NAN,
            size: f64::NAN,
            executed_size: f64::NAN,
            count: 0,
            trade_id: 0,
            trade_price: f64::NAN,
            trade_size: f64::NAN,
            market_maker: None,
        }
    }

    #[inline]
    pub fn set_index(&mut self, source: u32, local_index: u32) {
        self.index = ((source as i64) << 32) | local_index as i64;
    }
    #[inline]
    pub fn source(&self) -> u32 {
        (self.index >> 32) as u32
    }
    #[inline]
    pub fn set_time_millis(&mut self, time_ms: i64) {
        let secs = time_ms.div_euclid(1000);
        let millis = time_ms.rem_euclid(1000);
        self.time_sequence = (secs << 32) | (millis << 22) | (self.time_sequence & 0x3F_FFFF);
    }
    #[inline]
    pub fn side(&self) -> Side {
        match self.flags & SIDE_MASK {
            1 => Side::Buy,
            2 => Side::Sell,
            _ => Side::Undefined,
        }
    }
    #[inline]
    pub fn set_side(&mut self, s: Side) {
        self.flags = (self.flags & !SIDE_MASK) | s as u32;
    }
    #[inline]
    pub fn scope(&self) -> Scope {
        match (self.flags >> SCOPE_SHIFT) & 0x3 {
            1 => Scope::Regional,
            2 => Scope::AggregatePrice,
            3 => Scope::Order,
            _ => Scope::Composite,
        }
    }
    #[inline]
    pub fn set_scope(&mut self, s: Scope) {
        self.flags = (self.flags & !(0x3 << SCOPE_SHIFT)) | (s as u32) << SCOPE_SHIFT;
    }
    #[inline]
    pub fn exchange_code(&self) -> u8 {
        ((self.flags >> EXCHANGE_SHIFT) & 0x7F) as u8
    }
    #[inline]
    pub fn action(&self) -> u8 {
        ((self.flags >> ACTION_SHIFT) & 0xF) as u8
    }
    #[inline]
    pub fn has_size(&self) -> bool {
        self.size != 0.0 && !self.size.is_nan()
    }
}
