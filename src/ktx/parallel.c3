// Minimal fork-join and one-time init helpers for codecs' data-parallel loops
// (bc7/bcn/uastc block rows, etc1s k-means searches). On freestanding wasm32,
// everything executes inline on the calling thread with no std::thread or std::os.
module ktx::parallel;
import std::thread;
import std::os; // num_cpu: std::thread::cpu answers 1 on Android

alias ItemFn = fn void(void* ctx, usz item);
alias OnceFn = fn void();

const uint MAX_THREADS = 64;

<* One-time initializer that falls back to a plain bool on freestanding wasm32. *>
struct Once
{
	bool done;
	OnceFlag flag @if(!env::WASM);
}

<* Run `func` at most once across callers. *>
fn void Once.call(&self, OnceFn func)
{
	$if env::WASM:
		if (self.done) return;
		self.done = true;
		func();
	$else
		self.flag.call(func);
	$endif
}

struct Shard @local
{
	ItemFn func;
	void* ctx;
	usz count;
	usz stride;
	usz first;
}

fn int shard_main(void* arg) @local
{
	Shard* s = (Shard*)arg;
	for (usz i = s.first; i < s.count; i += s.stride) s.func(s.ctx, i);
	return 0;
}

<*
 What `run`'s "one per core" should actually be for `count` cheap items.

 @param min_per_thread : `Items one thread must get before a second is worth spawning.`
 @param threads : `The caller's request. Returned as-is unless it is 0, which asks this to decide.`
 @return `A thread count for run, at least 1.`
*>
fn uint shares(usz count, usz min_per_thread, uint threads = 0)
{
	$if env::WASM:
		return 1;
	$else
		if (threads != 0) return threads;
		usz worth = min_per_thread ? count / min_per_thread : count;
		if (worth < 2) return 1;
		int n = os::num_cpu();
		uint cores = n < 1 ? 1 : (uint)n;
		return (usz)cores > worth ? (uint)worth : cores;
	$endif
}

<*
 Run func(ctx, i) for every i in [0, count). `threads` 0 uses the machine's
 core count, 1 runs inline. func must only write state owned by its item and
 must not allocate from a shared allocator (including the caller's tmem).
*>
fn void run(usz count, void* ctx, ItemFn func, uint threads = 0)
{
	$if env::WASM:
		for (usz i = 0; i < count; i++) func(ctx, i);
		return;
	$else
		if (threads == 0)
		{
			int n = os::num_cpu();
			threads = n < 1 ? 1 : (uint)n;
		}
		if (threads > MAX_THREADS) threads = MAX_THREADS;
		if ((usz)threads > count) threads = (uint)count;
		if (threads <= 1)
		{
			for (usz i = 0; i < count; i++) func(ctx, i);
			return;
		}

		Shard[MAX_THREADS] shards;
		Thread[MAX_THREADS] workers;
		bool[MAX_THREADS] live;
		for (uint t = 1; t < threads; t++)
		{
			shards[t] = { .func = func, .ctx = ctx, .count = count, .stride = threads, .first = t };
			live[t] = true;
			if (@catch(workers[t].create(&shard_main, &shards[t]))) live[t] = false;
		}

		Shard own = { .func = func, .ctx = ctx, .count = count, .stride = threads, .first = 0 };
		shard_main(&own);

		for (uint t = 1; t < threads; t++)
		{
			if (live[t])
			{
				workers[t].join();
			}
			else
			{
				shard_main(&shards[t]);
			}
		}
	$endif
}
