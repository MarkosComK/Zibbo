//! Order book chain in Rust, mirroring the dxFeed/QD layers it is compared
//! against, so the benchmark compares whole components rather than one
//! piece against a full pipeline:
//!
//! ```text
//! Publisher::publish(&[Order])        dxFeed: DXPublisher.publishEvents
//!   -> record::encode                         OrderDelegate.putEvent (event -> QD record)
//!   -> Hub (History-style storage,            QD Collector / History contract
//!           subscriptions, agent buffers)
//!   -> record::decode -> listener             DXFeedImpl delivery (record -> Order objects)
//!   -> OrderBookModel                         com.dxfeed.model.market.OrderBookModel
//!        snapshot/tx handling, per-source index, price-time sorted book
//! ```

pub mod alloc;
pub mod event;
pub mod feed;
pub mod fxhash;
pub mod hub;
pub mod json;
pub mod model;
pub mod record;
pub mod replay;
pub mod slab;
pub mod table;
