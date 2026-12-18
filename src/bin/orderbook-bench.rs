//! Rust side of the Rust vs dxFeed benchmark. Mirrors java/DxFeedBench.java
//! step for step (warmup, scaling with model/hub split, measured
//! load/churn/drain with exact book checks, counting-subscriber pass) and
//! writes the same JSON keys.
//!
//!   orderbook-bench --dump-feed DIR [--quick] [--symbols N --orders N --churn N --levels N --seed N]
//!   orderbook-bench --feed DIR --out results_rust.json [--batch N]

use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Arc;
use std::time::Instant;
use zibbo::alloc::{self, Counting};
use zibbo::feed::{self, FeedConfig, KINDS};
use zibbo::hub::Hub;
use zibbo::json::Json;
use zibbo::model::OrderBookModel;
use zibbo::replay::{Publisher, Replay};

#[global_allocator]
static ALLOC: Counting = Counting;

const SCALE_SIZES: [usize; 3] = [1_000, 10_000, 100_000];

fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let mut feed_dir: Option<PathBuf> = None;
    let mut out: Option<PathBuf> = None;
    let mut dump: Option<PathBuf> = None;
    let mut batch = 100usize;
    let mut cfg = FeedConfig::default();
    let mut i = 0;
    while i < args.len() {
        let a = args[i].as_str();
        let mut val = || {
            i += 1;
            args.get(i).cloned().unwrap_or_else(|| die(&format!("{a} needs a value")))
        };
        match a {
            "--feed" => feed_dir = Some(val().into()),
            "--out" => out = Some(val().into()),
            "--dump-feed" => dump = Some(val().into()),
            "--batch" => batch = num(&val()),
            "--symbols" => cfg.num_symbols = num(&val()),
            "--orders" => cfg.orders_per_symbol = num(&val()),
            "--churn" => cfg.churn_ops = num(&val()),
            "--levels" => cfg.price_levels = num(&val()),
            "--seed" => cfg.seed = num(&val()) as u64,
            "--quick" => {
                cfg.num_symbols = 2;
                cfg.orders_per_symbol = 2_000;
                cfg.churn_ops = 20_000;
            }
            _ => die(&format!("unknown option {a}")),
        }
        i += 1;
    }
    if let Some(dir) = dump {
        dump_feed(&cfg, &dir);
        return;
    }
    let (Some(feed_dir), Some(out)) = (feed_dir, out) else {
        die("usage: orderbook-bench --feed DIR --out FILE [--batch N]   |   orderbook-bench --dump-feed DIR [--quick]")
    };
    run(&feed_dir, &out, batch.max(1));
}

fn die(msg: &str) -> ! {
    eprintln!("{msg}");
    std::process::exit(2)
}

fn num(s: &str) -> usize {
    s.parse().unwrap_or_else(|_| die(&format!("not a number: {s}")))
}

fn dump_feed(cfg: &FeedConfig, dir: &Path) {
    std::fs::create_dir_all(dir).expect("create feed dir");
    let mut total = 0;
    for b in 0..cfg.num_symbols {
        let s = feed::generate(cfg, b);
        total += s.ops.len();
        feed::write_stream(&dir.join(format!("SYM{b}.bin")), &s).expect("write feed");
    }
    for n in SCALE_SIZES {
        let c = FeedConfig { orders_per_symbol: n, churn_ops: 0, ..cfg.clone() };
        feed::write_stream(&dir.join(format!("scale_{n}.bin")), &feed::generate(&c, 0)).expect("write feed");
    }
    eprintln!("wrote {} books ({total} events) + {} scaling streams to {}", cfg.num_symbols, SCALE_SIZES.len(), dir.display());
}

fn attach(hub: &Arc<Hub>, symbol: &str) -> OrderBookModel {
    let mut m = OrderBookModel::new();
    m.attach(hub, symbol);
    m
}

/// The replay must be exact: the model's book has to match what the stream produces.
fn check(m: &OrderBookModel, expected: &[f64; 4], what: &str) {
    let s = m.book_state();
    if &s != expected {
        die(&format!("{what}: model book {s:?} != expected {expected:?}"));
    }
}

fn ns(t: Instant) -> u64 {
    t.elapsed().as_nanos() as u64
}

fn run(feed_dir: &Path, out: &Path, batch: usize) {
    let mut books = Vec::new();
    while feed_dir.join(format!("SYM{}.bin", books.len())).exists() {
        let i = books.len();
        books.push(Replay::load(&format!("SYM{i}"), &feed_dir.join(format!("SYM{i}.bin"))).expect("read feed"));
    }
    if books.is_empty() {
        die(&format!("no SYM*.bin in {}", feed_dir.display()));
    }
    let scale: Vec<Replay> = SCALE_SIZES.iter().map(|n| Replay::load("SCALE", &feed_dir.join(format!("scale_{n}.bin"))).expect("read feed")).collect();

    let mut j = Json::new();
    j.open();
    j.str("implementation", "rust");
    j.key("build").open()
        .str("rustc_version", env!("ZIBBO_RUSTC_VERSION"))
        .str("allocator", "system malloc (counting wrapper)")
        .str("os", std::env::consts::OS)
        .str("arch", std::env::consts::ARCH)
        .close();
    j.key("config").open()
        .int("num_symbols", books.len() as i64)
        .int("orders_per_symbol", books[0].load_end as i64)
        .int("churn_ops_per_symbol", (books[0].churn_end - books[0].load_end) as i64)
        .int("publish_batch", batch as i64)
        .str("path", "Hub::publish -> record encode -> hub storage/subscriptions -> record decode -> OrderBookModel")
        .close();

    let mut publisher = Publisher::new(batch);

    // --- warmup (keeps the comparison symmetrical with the JVM's) -------------
    for _ in 0..2 {
        let hub = Arc::new(Hub::new());
        for r in &books {
            let m = attach(&hub, &r.symbol);
            publisher.publish(&hub, r, 0..r.n);
            check(&m, &r.expected[2], "warmup");
        }
    }

    // --- scaling ------------------------------------------------------------------
    j.key("scaling").open_array();
    for r in &scale {
        // A: timed load, total heap of model + hub storage
        let hub = Arc::new(Hub::new());
        let base = alloc::live_bytes();
        let m = attach(&hub, &r.symbol);
        let t0 = Instant::now();
        publisher.publish(&hub, r, 0..r.load_end);
        let load_ns = ns(t0);
        check(&m, &r.expected[0], "scaling");
        let total = alloc::live_bytes() - base;
        drop(m);
        drop(hub);

        // B: a second, listener-less subscription keeps the symbol (and the
        // hub's storage) alive, so dropping the model frees only the model.
        let hub = Arc::new(Hub::new());
        let hold = hub.subscribe(&[&r.symbol], Box::new(|e: &mut Vec<zibbo::event::Order>| e.clear()));
        let m = attach(&hub, &r.symbol);
        publisher.publish(&hub, r, 0..r.load_end);
        check(&m, &r.expected[0], "scaling/split");
        let with_model = alloc::live_bytes();
        drop(m);
        let model = with_model - alloc::live_bytes();
        hub.unsubscribe(hold);
        drop(hub);

        let n = r.load_end as f64;
        j.open_item()
            .int("orders", r.load_end as i64)
            .int("heap_bytes", total as i64)
            .num("bytes_per_order", total as f64 / n)
            .int("model_bytes", model as i64)
            .num("model_bytes_per_order", model as f64 / n)
            .num("hub_bytes_per_order", (total - model) as f64 / n)
            .num("load_ns_per_op", load_ns as f64 / n)
            .close();
        eprintln!("  scaling {:>7} orders: {:7.1} B/order heap (model {:.1}, hub {:.1}), {:.1} ns/event",
            r.load_end, total as f64 / n, model as f64 / n, (total - model) as f64 / n, load_ns as f64 / n);
    }
    j.close_array();

    // --- measured pass ----------------------------------------------------------------
    let hub = Arc::new(Hub::new());
    let models: Vec<OrderBookModel> = books.iter().map(|r| attach(&hub, &r.symbol)).collect();
    let base = alloc::live_bytes();
    let mut prev = base;
    let (mut load_ns, mut load_ops) = (0u64, 0u64);
    j.key("books").open_array();
    for (r, m) in books.iter().zip(&models) {
        let t0 = Instant::now();
        publisher.publish(&hub, r, 0..r.load_end);
        let t = ns(t0);
        check(m, &r.expected[0], "load");
        load_ns += t;
        load_ops += r.load_end as u64;
        let now = alloc::live_bytes();
        let book_bytes = now - prev;
        prev = now;
        j.open_item()
            .str("symbol", &r.symbol)
            .int("active_orders", r.load_end as i64)
            .int("heap_bytes", book_bytes as i64)
            .num("bytes_per_order", book_bytes as f64 / r.load_end as f64)
            .num("load_ns_per_op", t as f64 / r.load_end as f64)
            .close();
    }
    j.close_array();
    let heap_loaded = alloc::live_bytes() - base;
    let rss_loaded = alloc::rss_bytes();

    let mut run_phase = |phase: usize| -> (u64, u64) {
        let mut ops = 0u64;
        let t0 = Instant::now();
        for r in &books {
            let range = r.phase_range(phase);
            ops += range.len() as u64;
            publisher.publish(&hub, r, range);
        }
        let t = ns(t0);
        for (r, m) in books.iter().zip(&models) {
            check(m, &r.expected[phase], "phase");
        }
        (ops, t)
    };
    let churn = run_phase(1);
    let drain = run_phase(2);
    let heap_drained = alloc::live_bytes().saturating_sub(base);
    drop(models);
    drop(hub);

    // --- counting-subscriber pass (reference only, like the Java side) ---------------
    let delivered = Arc::new(AtomicU64::new(0));
    let mut pipe_ns = [0u64; 3];
    let mut published = 0u64;
    {
        let hub = Arc::new(Hub::new());
        let d = delivered.clone();
        let symbols: Vec<&str> = books.iter().map(|r| r.symbol.as_str()).collect();
        let sub = hub.subscribe(&symbols, Box::new(move |e: &mut Vec<zibbo::event::Order>| {
            d.fetch_add(e.len() as u64, Ordering::Relaxed);
            e.clear();
        }));
        for (phase, slot) in pipe_ns.iter_mut().enumerate() {
            let t0 = Instant::now();
            for r in &books {
                let range = r.phase_range(phase);
                published += range.len() as u64;
                publisher.publish(&hub, r, range);
            }
            *slot = ns(t0);
        }
        hub.unsubscribe(sub);
    }

    let total_ops = load_ops + churn.0 + drain.0;
    let total_ns = load_ns + churn.1 + drain.1;
    j.key("aggregate").open()
        .int("total_active_orders", load_ops as i64)
        .int("heap_bytes_after_load", heap_loaded as i64)
        .num("bytes_per_order", heap_loaded as f64 / load_ops as f64)
        .int("heap_bytes_after_drain", heap_drained as i64)
        .int("rss_bytes_after_load", rss_loaded.unwrap_or(0) as i64)
        .close();
    let tp = |j: &mut Json, phase: &str, ops: u64, t: u64| {
        j.open_item()
            .str("phase", phase)
            .int("ops", ops as i64)
            .int("elapsed_ns", t as i64)
            .num("ops_per_sec", if t == 0 { 0.0 } else { ops as f64 * 1e9 / t as f64 })
            .num("ns_per_op", if ops == 0 { 0.0 } else { t as f64 / ops as f64 })
            .close();
    };
    j.key("throughput").open_array();
    tp(&mut j, "load", load_ops, load_ns);
    tp(&mut j, "churn", churn.0, churn.1);
    tp(&mut j, "drain", drain.0, drain.1);
    tp(&mut j, "all", total_ops, total_ns);
    j.close_array();
    j.key("pipeline_only").open_array();
    tp(&mut j, "load", load_ops, pipe_ns[0]);
    tp(&mut j, "churn", churn.0, pipe_ns[1]);
    tp(&mut j, "drain", drain.0, pipe_ns[2]);
    tp(&mut j, "all", total_ops, pipe_ns.iter().sum());
    j.close_array();
    j.int("events_published", published as i64);
    j.int("events_delivered", delivered.load(Ordering::Relaxed) as i64);
    j.str("delivery_synchronous", "true");
    let mut kinds = [0u64; 6];
    for r in &books {
        for k in 0..6 {
            kinds[k] += r.counts[k];
        }
    }
    j.key("feed").open();
    for k in 0..6 {
        j.int(&format!("total_{}", KINDS[k]), kinds[k] as i64);
    }
    j.close();
    j.close();
    std::fs::write(out, j.finish()).expect("write results");

    eprintln!("\nrust (batch {batch}): load {:.1} ns/event, churn {:.1}, drain {:.1}, all {:.1} ({:.2} M events/s)",
        load_ns as f64 / load_ops as f64, churn.1 as f64 / churn.0 as f64, drain.1 as f64 / drain.0 as f64,
        total_ns as f64 / total_ops as f64, total_ops as f64 * 1e3 / total_ns as f64);
    eprintln!("counting subscriber only: all {:.1} ns/event; delivered {} of {published} published events",
        pipe_ns.iter().sum::<u64>() as f64 / total_ops as f64, delivered.load(Ordering::Relaxed));
    eprintln!("heap after load: {:.1} B/order; wrote {}", heap_loaded as f64 / load_ops as f64, out.display());
}
