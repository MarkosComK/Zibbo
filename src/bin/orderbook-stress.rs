//! Live stress test, Rust side: the full chain (publisher -> hub -> model)
//! under a rising open-loop schedule, serving Prometheus metrics. Same loop,
//! schedule, batch size (64), event interleaving, staggering and metric
//! names as java/DxFeedStress.java, so both appear on the same Grafana charts.
//!
//! Open loop: every batch has a scheduled arrival time; a side that can't
//! keep up falls behind and its delay keeps growing, instead of the load
//! quietly slowing down.

use std::io::{Read, Write};
use std::net::TcpListener;
use std::path::PathBuf;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};
use zibbo::alloc::{self, Counting};
use zibbo::event::Order;
use zibbo::hub::Hub;
use zibbo::model::OrderBookModel;
use zibbo::replay::{Publisher, Replay};

#[global_allocator]
static ALLOC: Counting = Counting;

const BATCH: usize = 64;
const TICK_NS: u64 = 500_000_000;
const DEFAULT_SCHEDULE: &str = "100000:25,200000:25,300000:25,500000:25,750000:25,1000000:25,2000000:25,3000000:25,5000000:25,7500000:25,10000000:25,15000000:25";

fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let mut feed: Option<PathBuf> = None;
    let mut schedule = DEFAULT_SCHEDULE.to_string();
    let mut port = 9100u16;
    let mut start_at: u64 = 0;
    let mut linger_s = 15u64;
    for p in args.chunks(2) {
        let v = p.get(1).cloned().unwrap_or_default();
        match p[0].as_str() {
            "--feed" => feed = Some(v.into()),
            "--schedule" => schedule = v,
            "--port" => port = v.parse().expect("port"),
            "--start-at" => start_at = v.parse().expect("start-at"),
            "--linger" => linger_s = v.parse().expect("linger"),
            o => panic!("unknown option {o}"),
        }
    }
    let feed = feed.expect("--feed DIR is required");

    // schedule: rate:seconds,...
    let mut rates = Vec::new();
    let mut step_end = Vec::new();
    let mut end = 0u64;
    for part in schedule.split(',') {
        let (r, s) = part.split_once(':').expect("rate:seconds");
        rates.push(r.parse::<f64>().expect("rate"));
        end += (s.parse::<f64>().expect("seconds") * 1e9) as u64;
        step_end.push(end);
    }
    let duration_ns = end;

    // streams, hub, models
    let mut books: Vec<Replay> = Vec::new();
    while feed.join(format!("SYM{}.bin", books.len())).exists() {
        let i = books.len();
        books.push(Replay::load(&format!("SYM{i}"), &feed.join(format!("SYM{i}.bin"))).expect("read feed"));
    }
    assert!(!books.is_empty(), "no SYM*.bin in {}", feed.display());
    let n_books = books.len();
    let hub = Arc::new(Hub::new());
    let models: Vec<OrderBookModel> = books
        .iter()
        .map(|r| {
            let mut m = OrderBookModel::new();
            m.attach(&hub, &r.symbol);
            m
        })
        .collect();

    // Stagger the books (untimed), exactly as the Java side does: book b
    // starts b/n of the way into its cycle, so books don't drain and refill
    // in lockstep.
    let mut cursors = vec![0usize; n_books];
    let mut preroll = Publisher::new(100);
    for (b, r) in books.iter().enumerate() {
        cursors[b] = r.n * b / n_books;
        preroll.publish(&hub, r, 0..cursors[b]);
    }

    let snapshot = Arc::new(Mutex::new(String::from("stress_up{impl=\"rust\"} 1\n")));
    let listener = TcpListener::bind(("0.0.0.0", port)).expect("bind metrics port");
    {
        let snapshot = snapshot.clone();
        std::thread::spawn(move || serve(listener, snapshot));
    }
    eprintln!("rust: {n_books} books loaded, metrics on :{port}, schedule {} steps / {}s", rates.len(), duration_ns / 1_000_000_000);

    loop {
        let now_ms = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_millis() as u64;
        if now_ms >= start_at {
            break;
        }
        std::thread::sleep(Duration::from_millis((start_at - now_ms).min(50)));
    }

    let mut st = Stats::default();
    let mut pool: Vec<Order> = (0..BATCH).map(|_| Order::new(books[0].symbol.clone())).collect();
    let mut batch: Vec<Order> = Vec::with_capacity(BATCH);
    let mut lat: Vec<u64> = Vec::with_capacity(1 << 16);
    let t0 = Instant::now();
    let mut sched = 0f64;
    let mut step = 0usize;
    let mut global = 0usize;
    let (mut next_tick, mut win_start, mut win_processed, mut win_busy) = (TICK_NS, 0u64, 0u64, 0u64);

    loop {
        let now = t0.elapsed().as_nanos() as u64;
        if now >= duration_ns {
            break;
        }
        if now >= next_tick {
            // offered load follows the wall clock, not this side's (possibly lagging) schedule position
            let wall_step = step_end.iter().position(|&e| now < e).unwrap_or(rates.len() - 1);
            st.publish(&snapshot, now, now - win_start, win_processed, win_busy, rates[wall_step], (now as f64 - sched).max(0.0), wall_step, true, &mut lat, &models);
            win_start = now;
            win_processed = 0;
            win_busy = 0;
            next_tick = now + TICK_NS;
        }
        let sched_u = sched as u64;
        if sched_u > now {
            let gap = sched_u - now;
            if gap > 200_000 {
                std::thread::sleep(Duration::from_nanos(gap - 100_000));
            } else {
                std::hint::spin_loop();
            }
            continue;
        }

        // one batch of 64 events, one from each book in turn
        batch.clear();
        for _ in 0..BATCH {
            let b = global % n_books;
            global += 1;
            let r = &books[b];
            let mut o = pool.pop().unwrap_or_else(|| Order::new(r.symbol.clone()));
            r.fill(cursors[b], &mut o);
            batch.push(o);
            cursors[b] += 1;
            if cursors[b] == r.n {
                // end of this stream's cycle: publish, then the book must be empty
                hub.publish(&batch);
                pool.append(&mut batch);
                if models[b].order_count() != 0 {
                    st.cycle_errors += 1;
                }
                cursors[b] = 0;
                st.cycles += 1;
            }
        }
        if !batch.is_empty() {
            hub.publish(&batch);
            pool.append(&mut batch);
        }
        let done = t0.elapsed().as_nanos() as u64;
        lat.push(done.saturating_sub(sched_u));
        st.processed += BATCH as u64;
        win_processed += BATCH as u64;
        win_busy += done - now;

        while step + 1 < rates.len() && sched >= step_end[step] as f64 {
            step += 1;
        }
        sched += BATCH as f64 * 1e9 / rates[step];
    }

    let end_ns = t0.elapsed().as_nanos() as u64;
    st.publish(&snapshot, end_ns, end_ns - win_start, win_processed, win_busy, 0.0, (end_ns as f64 - sched).max(0.0), step, false, &mut lat, &models);
    println!(
        "{{\"impl\":\"rust\",\"processed\":{},\"cycles\":{},\"cycle_errors\":{},\"lag_s\":{:.3},\"max_latency_s\":{:.6}}}",
        st.processed, st.cycles, st.cycle_errors, st.last_lag_s, st.max_latency_ns as f64 / 1e9
    );
    std::io::stdout().flush().ok();
    std::thread::sleep(Duration::from_secs(linger_s));
}

#[derive(Default)]
struct Stats {
    processed: u64,
    cycles: u64,
    cycle_errors: u64,
    max_latency_ns: u64,
    last_lag_s: f64,
}

impl Stats {
    #[allow(clippy::too_many_arguments)]
    fn publish(&mut self, snap: &Mutex<String>, now: u64, window_ns: u64, win_processed: u64, win_busy: u64, offered: f64, lag_ns: f64, step: usize, running: bool, lat: &mut Vec<u64>, models: &[OrderBookModel]) {
        let (mut p50, mut p99, mut pmax) = (0, 0, 0);
        if !lat.is_empty() {
            lat.sort_unstable();
            let n = lat.len();
            p50 = lat[n / 2];
            p99 = lat[(n * 99 / 100).min(n - 1)];
            pmax = lat[n - 1];
        }
        lat.clear();
        self.max_latency_ns = self.max_latency_ns.max(pmax);
        self.last_lag_s = lag_ns / 1e9;
        let orders: usize = models.iter().map(|m| m.order_count()).sum();
        let win_s = window_ns.max(1) as f64 / 1e9;
        let l = "{impl=\"rust\"}";
        let mut s = String::with_capacity(2048);
        let mut line = |name: &str, v: f64| s.push_str(&format!("{name} {v}\n"));
        line(&format!("stress_up{l}"), 1.0);
        line(&format!("stress_running{l}"), if running { 1.0 } else { 0.0 });
        line(&format!("stress_elapsed_seconds{l}"), now as f64 / 1e9);
        line(&format!("stress_step{l}"), step as f64);
        line(&format!("stress_offered_rate{l}"), offered);
        line(&format!("stress_processed_total{l}"), self.processed as f64);
        line(&format!("stress_processed_rate{l}"), win_processed as f64 / win_s);
        line(&format!("stress_lag_seconds{l}"), lag_ns / 1e9);
        line("stress_latency_seconds{impl=\"rust\",quantile=\"0.5\"}", p50 as f64 / 1e9);
        line("stress_latency_seconds{impl=\"rust\",quantile=\"0.99\"}", p99 as f64 / 1e9);
        line("stress_latency_seconds{impl=\"rust\",quantile=\"1\"}", pmax as f64 / 1e9);
        line(&format!("stress_busy_ratio{l}"), win_busy as f64 / window_ns.max(1) as f64);
        line(&format!("stress_book_orders{l}"), orders as f64);
        line(&format!("stress_cycles_total{l}"), self.cycles as f64);
        line(&format!("stress_cycle_errors_total{l}"), self.cycle_errors as f64);
        line(&format!("process_resident_memory_bytes{l}"), alloc::rss_bytes().unwrap_or(0) as f64);
        line(&format!("process_cpu_seconds_total{l}"), alloc::cpu_seconds());
        line(&format!("rust_heap_live_bytes{l}"), alloc::live_bytes() as f64);
        *snap.lock().unwrap() = s;
    }
}

fn serve(listener: TcpListener, snapshot: Arc<Mutex<String>>) {
    for stream in listener.incoming() {
        let Ok(mut s) = stream else { continue };
        let mut buf = [0u8; 2048];
        let _ = s.read(&mut buf); // request line and headers; we serve one thing
        let body = snapshot.lock().unwrap().clone();
        let _ = write!(s, "HTTP/1.1 200 OK\r\nContent-Type: text/plain; version=0.0.4\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}", body.len(), body);
    }
}
