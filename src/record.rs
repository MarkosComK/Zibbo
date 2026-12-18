//! QD-style records. The hub stores and moves compact numeric records, not
//! event objects, and like QD's default dxFeed scheme an Order record keeps
//! only the core fields: decimals are packed into 32-bit ints (mantissa +
//! exponent, cf. QD's compact Decimal), and the extended full-order-book
//! fields (order id, action time, trade fields...) are not part of it.
//! event -> record -> event therefore costs real work on both sides.

use crate::event::{Order, Sym};

/// One Order record: 48 bytes.
#[derive(Clone, Copy, PartialEq, Eq, Debug, Default)]
pub struct OrderRecord {
    pub index: i64,
    pub time_sequence: i64,
    pub time_nano_part: i32,
    pub price: i32,
    pub size: i32,
    pub count: i32,
    pub flags: u32,
    pub mmid: u32,
    pub event_flags: u32,
}

impl OrderRecord {
    /// Same order state, ignoring event flags (used to drop unchanged updates).
    #[inline]
    pub fn same_data(&self, o: &OrderRecord) -> bool {
        self.index == o.index
            && self.time_sequence == o.time_sequence
            && self.time_nano_part == o.time_nano_part
            && self.price == o.price
            && self.size == o.size
            && self.count == o.count
            && self.flags == o.flags
            && self.mmid == o.mmid
    }
}

// ---- compact decimal: mantissa (28 bits, signed) << 4 | exponent (0..=9) ----

const POW10: [f64; 10] = [1e0, 1e1, 1e2, 1e3, 1e4, 1e5, 1e6, 1e7, 1e8, 1e9];
const NAN_CODE: i32 = i32::MIN;
const MANTISSA_LIMIT: f64 = (1i64 << 27) as f64;

/// f64 -> compact decimal, using the smallest exponent that represents the
/// value exactly. Values that don't fit lose precision (as QD's compact
/// Decimal does); NaN gets a reserved code.
#[inline]
pub fn encode_decimal(x: f64) -> i32 {
    if x.is_nan() {
        return NAN_CODE;
    }
    let mut best = 0;
    for (e, p) in POW10.iter().enumerate() {
        let m = x * p;
        if m.abs() >= MANTISSA_LIMIT {
            break;
        }
        best = e;
        let r = m.round();
        if (m - r).abs() < 1e-7 {
            return ((r as i32) << 4) | e as i32;
        }
    }
    (((x * POW10[best]).round() as i32) << 4) | best as i32
}

#[inline]
pub fn decode_decimal(v: i32) -> f64 {
    if v == NAN_CODE {
        return f64::NAN;
    }
    (v >> 4) as f64 / POW10[(v & 0xF) as usize]
}

// ---- event <-> record -------------------------------------------------------

#[inline]
pub fn encode(o: &Order, mmid: u32) -> OrderRecord {
    OrderRecord {
        index: o.index,
        time_sequence: o.time_sequence,
        time_nano_part: o.time_nano_part,
        price: encode_decimal(o.price),
        size: encode_decimal(o.size),
        count: o.count as i32,
        flags: o.flags,
        mmid,
        event_flags: o.event_flags,
    }
}

/// Builds the event for a record. Fields outside the record come out as
/// defaults, exactly as with QD's default scheme.
#[inline]
pub fn decode(r: &OrderRecord, symbol: &Sym, mmid: Option<&Sym>) -> Order {
    let mut o = Order::new(symbol.clone());
    o.event_flags = r.event_flags;
    o.index = r.index;
    o.time_sequence = r.time_sequence;
    o.time_nano_part = r.time_nano_part;
    o.flags = r.flags;
    o.price = decode_decimal(r.price);
    o.size = decode_decimal(r.size);
    o.count = r.count as i64;
    o.market_maker = mmid.cloned();
    o
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::event::{sym, Scope, Side, SOURCE_NTV};

    #[test]
    fn decimals_round_trip() {
        for x in [0.0, 1.0, -1.0, 1000.01, 999.9999, 0.0001, 12345.678, 42.5, 1000.0] {
            assert_eq!(decode_decimal(encode_decimal(x)), x, "{x}");
        }
        assert!(decode_decimal(encode_decimal(f64::NAN)).is_nan());
    }

    #[test]
    fn order_round_trip() {
        let s = sym("SYM0");
        let mut o = Order::new(s.clone());
        o.price = 1000.25;
        o.size = 7.0;
        o.set_side(Side::Sell);
        o.set_scope(Scope::Order);
        o.set_index(SOURCE_NTV, 17);
        o.set_time_millis(1_700_000_123_456);
        let back = decode(&encode(&o, 0), &s, None);
        assert_eq!((back.index, back.time_sequence, back.price, back.size, back.flags), (o.index, o.time_sequence, o.price, o.size, o.flags));
        assert_eq!((back.side(), back.scope()), (Side::Sell, Scope::Order));
        assert_eq!(std::mem::size_of::<OrderRecord>(), 48);
    }
}
