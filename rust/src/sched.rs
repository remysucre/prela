/// Heartbeat scheduler for Prela's parallel engine.
/// We maintain a pool of worker threads each of which executes a part of a loop. On a
/// heartbeat, each worker splits its remaining loop iterations in two and pushes the
/// upper half onto the shared work queue.
/// We split outer loops first, since doing so tends to split off the largest amount of work.
/// To limit the overhead associated with checking for a heartbeat, a worker executes a batch
/// of iterations between each check. The size of the batch increases exponentially between each
/// check, up to a fixed bound.
/// The main loop running function is `run_range_in`, which iterates over a loop interval and hands
/// off chunks of indices to the loop body.
/// The loop body is expected to handle a range of indices.
/// `run_range_in` also checks for heartbeats and splits loops accordingly.
use std::cell::{Cell, RefCell, UnsafeCell};
use std::collections::VecDeque;
use std::marker::PhantomData;
use std::ops::Range;
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::sync::atomic::{AtomicU8, AtomicU64, AtomicUsize, Ordering};
use std::sync::{Arc, Condvar, Mutex, OnceLock};
use std::time::{Duration, Instant};

static BEAT: AtomicU64 = AtomicU64::new(0);

#[inline(always)]
pub fn beat() -> u64 {
    BEAT.load(Ordering::Relaxed)
}

pub fn start_clock(interval: Duration) {
    static STARTED: OnceLock<()> = OnceLock::new();
    STARTED.get_or_init(|| {
        std::thread::Builder::new()
            .name("prela-clock".into())
            .spawn(move || {
                let mut next = Instant::now() + interval;
                loop {
                    std::thread::sleep(next.saturating_duration_since(Instant::now()));
                    BEAT.fetch_add(1, Ordering::Relaxed);
                    next += interval;
                }
            })
            .unwrap();
    });
}

/// get heartbeat interval from env
fn beat_interval() -> Duration {
    let us = std::env::var("PRELA_BEAT_US")
        .ok()
        .and_then(|s| s.parse().ok())
        .unwrap_or(100);
    Duration::from_micros(us)
}

/// task states
const PENDING: u8 = 0;
const TAKEN: u8 = 1;
const DONE: u8 = 2;

/// try-runnable abstraction over tasks
trait Job: Send + Sync {
    fn try_run(&self) -> bool;
}

/// a unit of (potentially parallel) work
struct Task<'a, T> {
    state: AtomicU8,
    job: UnsafeCell<Option<Box<dyn FnOnce() -> T + Send + 'a>>>,
    out: UnsafeCell<Option<T>>,
}

/// safe bc Task is only touched by the (unique) thread that wins the claim
unsafe impl<T: Send> Sync for Task<'_, T> {}

impl<T: Send> Job for Task<'_, T> {
    /// try to claim task, and run it if successful. Result stored in task.out
    fn try_run(&self) -> bool {
        if self
            .state
            .compare_exchange(PENDING, TAKEN, Ordering::Acquire, Ordering::Relaxed)
            .is_err()
        {
            return false;
        }
        let f = unsafe { (*self.job.get()).take().unwrap() };
        let r = catch_unwind(AssertUnwindSafe(f)).unwrap_or_else(|_| std::process::abort());
        unsafe { *self.out.get() = Some(r) };
        self.state.store(DONE, Ordering::Release);
        true
    }
}

/// shared deque since promotions are sparse
pub struct Pool {
    queue: Mutex<VecDeque<Arc<dyn Job>>>,
    ready: Condvar,
    threads: usize,
}

impl Pool {
    /// init Pool with fresh deque and spawn `threads - 1` threads
    pub fn new(threads: usize) -> &'static Pool {
        let threads = threads.max(1);
        let pool: &'static Pool = Box::leak(Box::new(Pool {
            queue: Mutex::new(VecDeque::new()),
            ready: Condvar::new(),
            threads,
        }));
        for i in 1..threads {
            std::thread::Builder::new()
                .name(format!("prela-worker-{i}"))
                .spawn(move || pool.work())
                .unwrap();
        }
        pool
    }

    pub fn threads(&self) -> usize {
        self.threads
    }

    /// sleep while deque empty; when non-empty, take oldest task and try to run it; repeat
    fn work(&self) {
        loop {
            let job = {
                let mut q = self.queue.lock().unwrap();
                loop {
                    match q.pop_front() {
                        Some(j) => break j,
                        None => q = self.ready.wait(q).unwrap(),
                    }
                }
            };
            job.try_run();
        }
    }

    /// try to take oldest queued task without waiting (steal)
    fn pop(&self) -> Option<Arc<dyn Job>> {
        self.queue.lock().unwrap().pop_front()
    }

    /// add f to the work-sharing queue; return a handle to the task
    pub unsafe fn spawn<'a, T, F>(&'static self, f: F) -> Handle<'a, T>
    where
        T: Send + 'a,
        F: FnOnce() -> T + Send + 'a,
    {
        let task = Arc::new(Task {
            state: AtomicU8::new(PENDING),
            job: UnsafeCell::new(Some(Box::new(f) as Box<dyn FnOnce() -> T + Send + 'a>)),
            out: UnsafeCell::new(None),
        });
        let erased: Arc<dyn Job + 'a> = task.clone();
        let erased: Arc<dyn Job + 'static> = unsafe { std::mem::transmute(erased) };
        self.queue.lock().unwrap().push_back(erased);
        self.ready.notify_one();
        Handle {
            task,
            pool: self,
            _a: PhantomData,
        }
    }
}

static POOL: OnceLock<&'static Pool> = OnceLock::new();

/// create the global pool with `threads` threads (starting the clock if > 1)
pub fn init(threads: usize, interval: Duration) -> &'static Pool {
    POOL.get_or_init(|| {
        if threads > 1 {
            start_clock(interval);
        }
        Pool::new(threads)
    })
}

/// global pool; created from `PRELA_THREADS` / `PRELA_BEAT_US` if `init` wasn't called
pub fn pool() -> &'static Pool {
    match POOL.get() {
        Some(p) => p,
        None => {
            let n = std::env::var("PRELA_THREADS")
                .ok()
                .and_then(|s| s.parse().ok())
                .unwrap_or(1);
            init(n, beat_interval())
        }
    }
}

/// joinable wrapper around a task for the spawner to wait on
pub struct Handle<'a, T: Send> {
    task: Arc<Task<'a, T>>,
    pool: &'static Pool,
    _a: PhantomData<&'a ()>,
}

impl<T: Send> Handle<'_, T> {
    /// run task if unclaimed, otherwise try running other queued tasks
    fn wait(&self) {
        if self.task.try_run() {
            return;
        }
        while self.task.state.load(Ordering::Acquire) != DONE {
            match self.pool.pop() {
                Some(j) => {
                    j.try_run();
                }
                None => std::hint::spin_loop(),
            }
        }
    }

    /// wait on task and take result
    pub fn join(self) -> T {
        self.wait();
        unsafe { (*self.task.out.get()).take().unwrap() }
    }
}

/// dropping waits so task doesn't outlive handle
impl<T: Send> Drop for Handle<'_, T> {
    fn drop(&mut self) {
        self.wait();
    }
}

pub trait Reduce<A>: Sync {
    fn init(&self) -> A;
    fn merge(&self, acc: &mut A, later: A);
}

/// a pair of closures is a reduction
impl<A, I: Fn() -> A + Sync, M: Fn(&mut A, A) + Sync> Reduce<A> for (I, M) {
    fn init(&self) -> A {
        (self.0)()
    }
    fn merge(&self, acc: &mut A, later: A) {
        (self.1)(acc, later)
    }
}

/// splittable: a running loop
trait Split {
    fn try_split(&self) -> bool;
}

thread_local! {
    /// running `Interval`s, from outermost to innermost
    static LOOPS: RefCell<Vec<*const dyn Split>> = const { RefCell::new(Vec::new()) };
    /// The last beat this thread acted on, so nested loops split once per beat, not once each.
    static LAST: Cell<u64> = const { Cell::new(0) };
}

/// total number of splits across all threads
static SPLITS: AtomicUsize = AtomicUsize::new(0);

pub fn splits() -> usize {
    SPLITS.load(Ordering::Relaxed)
}

/// a piece of a loop.
/// `pending` stores the pieces handed off so far
struct Interval<'a, A: Send, Rd, S, B> {
    cur: Cell<usize>,
    hi: Cell<usize>,
    pending: RefCell<Vec<Handle<'a, A>>>,
    pool: &'static Pool,
    rd: &'a Rd,
    start: &'a S,
    body: &'a B,
}

/// intervals are splittable
impl<'a, A, Rd, C, S, B> Split for Interval<'a, A, Rd, S, B>
where
    A: Send + 'a,
    Rd: Reduce<A>,
    S: Fn(usize) -> C + Sync,
    B: Fn(&mut A, &mut C, Range<usize>) + Sync,
{
    fn try_split(&self) -> bool {
        let (cur, hi) = (self.cur.get(), self.hi.get());
        if cur >= hi {
            return false;
        }
        let mid = cur + (hi - cur) / 2;
        self.hi.set(mid); // keep lower half
        let (pool, rd, start, body) = (self.pool, self.rd, self.start, self.body);
        // handle for upper half task
        let h = unsafe {
            pool.spawn(move || {
                let mut a = rd.init(); // acc set to reduction init
                run_range_in(pool, rd, &mut a, mid, hi, start, body);
                a
            })
        };
        self.pending.borrow_mut().push(h);
        SPLITS.fetch_add(1, Ordering::Relaxed);
        true
    }
}

/// registers an interval on thread-local `LOOPS` stack and pops it when `Registered` goes out of
/// scope
struct Registered;

impl Registered {
    /// push `frame` onto thread-local `LOOPS` stack
    fn new<'a>(frame: &'a (dyn Split + 'a)) -> Registered {
        let p: *const (dyn Split + 'a) = frame;
        let p: *const (dyn Split + 'static) = unsafe { std::mem::transmute(p) };
        LOOPS.with(|ls| ls.borrow_mut().push(p));
        Registered
    }
}

impl Drop for Registered {
    fn drop(&mut self) {
        LOOPS.with(|ls| ls.borrow_mut().pop());
    }
}

/// split the outermost loop with work left
/// checks whether LAST == b so we don't split more than once
#[cold]
fn on_beat(b: u64) {
    if LAST.with(|l| l.replace(b)) == b {
        return;
    }
    LOOPS.with(|ls| {
        for &f in ls.borrow().iter() {
            if unsafe { (*f).try_split() } {
                break;
            }
        }
    });
}

/// largest block of iterations run between beat checks
const MAX_BLOCK: usize = 4096;

/// runs `body` over `lo..hi`, splitting on beats and reducing `acc` with `rd`
pub fn run_interval<A, Rd, C, S, B>(rd: &Rd, acc: &mut A, lo: usize, hi: usize, start: S, body: B)
where
    A: Send,
    Rd: Reduce<A>,
    S: Fn(usize) -> C + Sync,
    B: Fn(&mut A, &mut C, usize) + Sync,
{
    run_interval_in(pool(), rd, acc, lo, hi, &start, &body);
}

/// like `run_interval`, but `body` is handed whole sub-ranges of `lo..hi`
pub fn run_range<A, Rd, C, S, B>(rd: &Rd, acc: &mut A, lo: usize, hi: usize, start: S, body: B)
where
    A: Send,
    Rd: Reduce<A>,
    S: Fn(usize) -> C + Sync,
    B: Fn(&mut A, &mut C, Range<usize>) + Sync,
{
    run_range_in(pool(), rd, acc, lo, hi, &start, &body);
}

fn run_interval_in<A, Rd, C, S, B>(
    pool: &'static Pool,
    rd: &Rd,
    acc: &mut A,
    lo: usize,
    hi: usize,
    start: &S,
    body: &B,
) where
    A: Send,
    Rd: Reduce<A>,
    S: Fn(usize) -> C + Sync,
    B: Fn(&mut A, &mut C, usize) + Sync,
{
    run_range_in(
        pool,
        rd,
        acc,
        lo,
        hi,
        start,
        &|a: &mut A, c: &mut C, r: Range<usize>| {
            for i in r {
                body(a, c, i)
            }
        },
    );
}

/// loops over `lo..hi` in blocks, checking for a beat between blocks.
/// a block is claimed (cursor moved past it) before it runs, so a split only ever takes
/// unclaimed work. block size doubles up to `MAX_BLOCK` while no beat lands during a block
/// and drops back to 1 when one does, so expensive bodies are still checked often.
/// once done with the interval, join all pending frames
fn run_range_in<A, Rd, C, S, B>(
    pool: &'static Pool,
    rd: &Rd,
    acc: &mut A,
    lo: usize,
    hi: usize,
    start: &S,
    body: &B,
) where
    A: Send,
    Rd: Reduce<A>,
    S: Fn(usize) -> C + Sync,
    B: Fn(&mut A, &mut C, Range<usize>) + Sync,
{
    let mut c = start(lo);
    let frame = Interval {
        cur: Cell::new(lo),
        hi: Cell::new(hi),
        pending: RefCell::new(Vec::new()),
        pool,
        rd,
        start,
        body,
    };
    {
        let _reg = Registered::new(&frame);
        let mut seen = beat();
        let mut block = 1;
        loop {
            let i = frame.cur.get();
            let end = frame.hi.get().min(i + block);
            if i >= end {
                break;
            }
            frame.cur.set(end);
            body(acc, &mut c, i..end);
            let b = beat();
            if b != seen {
                seen = b;
                block = 1;
                on_beat(b);
            } else if block < MAX_BLOCK {
                block *= 2;
            }
        }
    }
    for h in frame.pending.take().into_iter().rev() {
        rd.merge(acc, h.join());
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::collections::HashSet;

    #[test]
    fn clock_ticks_near_interval() {
        start_clock(Duration::from_micros(100));
        let (b0, t0) = (beat(), Instant::now());
        std::thread::sleep(Duration::from_millis(200));
        let (n, dt) = (beat() - b0, t0.elapsed());
        let us = dt.as_secs_f64() * 1e6 / n as f64;
        eprintln!("{n} beats in {dt:?}: {us:.1}µs per beat");
        assert!(n > 400, "{n} beats in {dt:?}");
    }

    #[test]
    fn tasks_run_on_other_threads() {
        let pool = Pool::new(4);
        let seen = Mutex::new(HashSet::new());
        let hs: Vec<_> = (0..8)
            .map(|_| unsafe {
                pool.spawn(|| {
                    std::thread::sleep(Duration::from_millis(10));
                    seen.lock().unwrap().insert(std::thread::current().id());
                })
            })
            .collect();
        for h in hs {
            h.join();
        }
        assert!(seen.lock().unwrap().len() > 1);
    }

    fn sum_rd() -> impl Reduce<u64> {
        (|| 0u64, |a: &mut u64, b: u64| *a += b)
    }

    #[test]
    fn interval_sum_splits_and_matches() {
        start_clock(Duration::from_micros(100));
        let xs: Vec<u64> = (0..20_000_000).collect();
        let want: u64 = xs.iter().sum();
        let before = splits();
        let mut acc = 0;
        run_interval_in(
            Pool::new(4),
            &sum_rd(),
            &mut acc,
            0,
            xs.len(),
            &|_| (),
            &|a, _, i| *a += xs[i],
        );
        assert_eq!(acc, want);
        assert!(splits() > before);
    }

    #[test]
    fn interval_single_thread_pool_still_correct() {
        start_clock(Duration::from_micros(100));
        let xs: Vec<u64> = (0..2_000_000).collect();
        let want: u64 = xs.iter().sum();
        let mut acc = 0;
        run_interval_in(
            Pool::new(1),
            &sum_rd(),
            &mut acc,
            0,
            xs.len(),
            &|_| (),
            &|a, _, i| *a += xs[i],
        );
        assert_eq!(acc, want);
    }

    #[test]
    fn interval_keeps_range_order_across_threads() {
        start_clock(Duration::from_micros(100));
        let n = 1_000_000;
        let rd = (Vec::new, |a: &mut Vec<_>, b: Vec<_>| a.extend(b));
        let mut acc = Vec::new();
        run_interval_in(Pool::new(4), &rd, &mut acc, 0, n, &|_| (), &|a, _, i| {
            a.push((i, std::thread::current().id()))
        });
        assert!(acc.iter().map(|&(i, _)| i).eq(0..n));
        let threads: HashSet<_> = acc.iter().map(|&(_, t)| t).collect();
        assert!(threads.len() > 1);
    }

    #[test]
    fn interval_nested_loops() {
        start_clock(Duration::from_micros(100));
        let pool = Pool::new(4);
        let n = 2000u64;
        let rd = sum_rd();
        let mut acc = 0;
        run_interval_in(pool, &rd, &mut acc, 0, n as usize, &|_| (), &|a, _, i| {
            run_interval_in(pool, &rd, a, 0, n as usize, &|_| (), &|a, _, j| {
                *a += (i * j) as u64
            })
        });
        let s = n * (n - 1) / 2;
        assert_eq!(acc, s * s);
    }

    #[test]
    fn interval_cursor_walks_rows() {
        start_clock(Duration::from_micros(100));
        let mut offsets = vec![0usize];
        for r in 0..200_000 {
            offsets.push(offsets[r] + r % 7);
        }
        let n = *offsets.last().unwrap();
        let row_of = |i: usize| offsets.partition_point(|&o| o <= i) - 1;
        let rd = (Vec::new, |a: &mut Vec<_>, b: Vec<_>| a.extend(b));
        let mut acc = Vec::new();
        run_interval_in(
            Pool::new(4),
            &rd,
            &mut acc,
            0,
            n,
            &row_of,
            &|a, row: &mut usize, i| {
                while offsets[*row + 1] <= i {
                    *row += 1;
                }
                a.push((*row, i));
            },
        );
        let want: Vec<_> = (0..n).map(|i| (row_of(i), i)).collect();
        assert_eq!(acc, want);
    }

    #[test]
    fn range_blocks_cover_in_order() {
        start_clock(Duration::from_micros(100));
        let n = 3_000_000;
        let rd = (
            Vec::new,
            |a: &mut Vec<Range<usize>>, b: Vec<Range<usize>>| a.extend(b),
        );
        let mut acc = Vec::new();
        run_range_in(Pool::new(4), &rd, &mut acc, 0, n, &|_| (), &|a, _, r| {
            a.push(r)
        });
        assert_eq!(acc.first().unwrap().start, 0);
        assert_eq!(acc.last().unwrap().end, n);
        assert!(acc.windows(2).all(|w| w[0].end == w[1].start));
        assert!(acc.iter().all(|r| r.start < r.end && r.len() <= MAX_BLOCK));
        assert!(acc.iter().any(|r| r.len() > 1));
    }

    #[test]
    fn interval_shorter_than_block() {
        start_clock(Duration::from_micros(100));
        for n in [0usize, 1, 3, 100] {
            let mut acc = 0;
            run_interval_in(
                Pool::new(4),
                &sum_rd(),
                &mut acc,
                0,
                n,
                &|_| (),
                &|a, _, i| *a += i as u64,
            );
            assert_eq!(acc, (n * n.saturating_sub(1) / 2) as u64);
        }
    }

    #[test]
    fn dropped_handle_waits_for_task() {
        let pool = Pool::new(2);
        let mut x = 0u64;
        {
            let _h = unsafe { pool.spawn(|| x = 42) };
        }
        assert_eq!(x, 42);
    }
}
