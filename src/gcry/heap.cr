require "./heap_hot"
require "./block"
require "./os_memory"
require "./crystal_trace"
require "./size_classes"
require "./chunk_layout"
require "./chunk_radix"
require "./bitmap_alloc"
require "./oom_reserve"
require "crystal/spin_lock"
require "crystal/rw_lock"
require "./platform/os"

module Gcry
  class Heap
    SMALL_CHUNK_BYTES     = 131072_u64 # 128 KiB — library default; macOS process GC bumps to 256 KiB (gc_override.cr)
    MIN_SMALL_CHUNK_BYTES =  65536_u64 # 64 KiB floor for GCRY_CHUNK_BYTES
    PAUSE_RING_SIZE       =         64 # recent pause samples for p50/p99
    # HDR pause histogram buckets. Bucket `i` covers [2^i ns, 2^(i+1) ns); the
    # top bucket saturates to capture pauses ≥ ~1 s (e.g. CI debug builds).
    PAUSE_HDR_BUCKETS = 32
    # Power-of-two buckets for recycled large mappings (avoid munmap during STW).
    LARGE_FREE_BUCKETS = 20
    # Soft cap on cached free large bytes.
    LARGE_CACHE_LIMIT = 32_u64 * 1024 * 1024
    # Bytes of free large mappings to keep after trim (library default 4 MiB;
    # Darwin process GC starts at 1 MiB — see gc_override. Override via GCRY_LARGE_CACHE).
    DEFAULT_LARGE_CACHE_RETAIN = 4_u64 * 1024 * 1024
    # An explicit large free trims only once the cache holds this much past the
    # retain, and then trims all of it, so its chunks leave the list in one
    # batch (`unlink_detached_large`) instead of one O(n) walk per free. The
    # collector still trims to the retain at the end of every collection, so
    # post-collection RSS is unchanged; between collections at most this much
    # more stays mapped, where the next allocation of the same size reuses it.
    LARGE_FREE_TRIM_SLACK = 2_u64 * 1024 * 1024
    # Keep up to this many bytes of fully-free size-class chunks as dormant
    # (MADV_DONTNEED) for fast reuse; excess is munmap'd when release is on.
    # 0 means "munmap everything immediately" — that path fragmented VMA
    # space under Kemal-style churn and inflated RSS via mmap/madvise
    # cycling; the process GC bumps this to 64 MiB (see gc_override.cr).
    DEFAULT_EMPTY_CHUNK_RETAIN = 0_u64
    # Heap size past which a fresh size-class chunk is populated in one call
    # rather than faulted in a page at a time (`map_chunk`, Linux). The parallel
    # mark's live floor: below it a heap is the small, RSS-judged kind.
    POPULATE_MIN_HEAP = 33554432_u64 # 32 MiB

    getter chunk_index_count : Int32 = 0

    # Mapped bytes of every chunk on the heap. Atomic, and every write a
    # read-modify-write through `heap_size_add`/`heap_size_sub`: it is written
    # from four lock domains — `map_chunk` with none at all, the large paths
    # under `@alloc_lock`, the empty-chunk flush under `@alloc_lock` and
    # `@chunk_list_lock`, and the in-stop sweep with nothing held. A plain
    # `+=` frozen by a stop between its load and its store put back what it
    # had read when it resumed, and the stop's unmap was lost
    # (process_spec/regression/88).
    # Declared with its type, as the `getter` it replaces was: declared by
    # initializer instead, it moved out of that slot and the hit path's
    # fields moved with it (`offsetof`, `bench/log/linux/2026-10-23-frozen-counter-rmw/`).
    @heap_size : Atomic(UInt64) = Atomic(UInt64).new(0_u64)

    def heap_size : UInt64
      @heap_size.get
    end

    # Alloc accounting is Atomic so TLAB hits / Parallel mutators need not take
    # @alloc_lock just to bump counters (see note_alloc_bytes). Freelist heads
    # still serialise on SpinLock.
    @free_bytes = Atomic(UInt64).new(0_u64)
    @total_bytes = Atomic(UInt64).new(0_u64)
    @live_objects = Atomic(UInt64).new(0_u64)
    getter large_free_bytes : UInt64 = 0_u64

    # The public readers first credit what the threads' cursor sets have
    # allocated on the hit path (`credit_cursor_set`): a walk of at most 65
    # sets, for a number that is otherwise behind by up to one refill per
    # thread.
    def free_bytes : UInt64
      credit_all_cursor_sets
      @free_bytes.get
    end

    def total_bytes : UInt64
      credit_all_cursor_sets
      @total_bytes.get
    end

    def bytes_since_gc : UInt64
      credit_all_cursor_sets
      bytes_since_gc_now
    end

    def live_objects : UInt64
      credit_all_cursor_sets
      # Wrapped below zero only while a free has been subtracted ahead of the
      # credit for the allocation it pairs with (`live_objects_sub`); zero
      # until that credit lands.
      Heap.wrapped_as_zero(@live_objects.get)
    end

    # A counter that frees subtract from without saturating (`live_objects_sub`,
    # `bytes_since_gc_sub`) can stand below zero, which as a `UInt64` is a
    # value above `Int64::MAX` no heap reaches; it reads as zero.
    @[AlwaysInline]
    def self.wrapped_as_zero(n : UInt64) : UInt64
      n > Int64::MAX.to_u64 ? 0_u64 : n
    end

    # `@bytes_since_gc` as every collection decision reads it: as it stands,
    # without crediting the cursor sets, and wrapped reading as zero. Every
    # reader goes through here (or the public reader, which credits first);
    # the hit path adds its own set's uncredited bytes before clamping.
    @[AlwaysInline]
    protected def bytes_since_gc_now : UInt64
      Heap.wrapped_as_zero(@bytes_since_gc.get)
    end

    # Hold `@index_lock` for `ms` milliseconds, so a test can produce the one
    # shape this collector has no defence against: a mutator frozen while
    # holding it. Research only, and called from a bench harness rather than
    # wired to a knob — there is no hot path to pay for it here.
    #
    # Busy-waits rather than sleeping: the caller holds a spinlock, and handing
    # the CPU to the scheduler while holding one is a different bug than the one
    # being reproduced.
    def debug_hold_index_lock(ms : UInt64) : Nil
      @index_lock.sync do
        deadline = Time.instant + ms.milliseconds
        while Time.instant < deadline
          Intrinsics.pause
        end
      end
    end

    # Move the counter without touching a block, so a test can show that
    # `Invariant.check_live_objects` catches a drift rather than only that it
    # passes. There is no other way to produce one on purpose: every real path
    # keeps the counter and the headers together, which is the point.
    def debug_drift_live_objects(delta : Int64) : Nil
      current = @live_objects.get
      @live_objects.set(delta < 0 ? current &- (-delta).to_u64 : current &+ delta.to_u64)
    end

    # Sum of large-chunk mapped_bytes (live + free on freelist).
    getter large_mapped_bytes : UInt64 = 0_u64
    # Retain this many free large bytes after trim_large_cache (outside STW).
    property large_cache_retain : UInt64 = DEFAULT_LARGE_CACHE_RETAIN
    # Large-cache hit / miss counters for adaptive retain tuning (reset each major).
    # Atomic: the large paths count under `@alloc_lock`, and the collector
    # takes and zeroes them after the flushes without it (`def_shared_counter`,
    # `take_large_counter`).
    @large_cache_hits : Atomic(UInt64) = Atomic(UInt64).new(0_u64)
    @large_cache_misses : Atomic(UInt64) = Atomic(UInt64).new(0_u64)

    def large_cache_hits : UInt64
      @large_cache_hits.get
    end

    def large_cache_misses : UInt64
      @large_cache_misses.get
    end

    # Size-class chunk mmap size (process default 128 KiB; macOS bumps to 256 KiB;
    # override via GCRY_CHUNK_BYTES).
    property small_chunk_bytes : UInt64 = SMALL_CHUNK_BYTES

    @chunks : ChunkHeader* = Pointer(ChunkHeader).null
    # Per-chunk mark bitmaps instead of the header mark-generation byte
    # (`GCRY_BITMAP=1`). Decided once at `initialize` and never changed while
    # chunks exist: it determines each chunk's `data_offset`, so flipping it
    # under a live heap would make already-carved chunks unreadable.
    #
    # Implied by `bitmap_alloc`, which the process GC has on since 0.24.0 (the
    # Kemal cut that decided it is cited at `bitmap_alloc_from_env`); on its
    # own it is `GCRY_BITMAP=1`, mark bits in the chunk with the freelist kept.
    # The kernels have a scalar tier, so no CPU falls back to the header path.
    getter? bitmap_marks : Bool = false
    # `GCRY_BITMAP_ALLOC` (Phase 3): `occ` bitmaps, bitmap sweep, and pool
    # allocation. Implies `bitmap_marks`, and goes strictly further — it retires
    # the Phase 1 union, because a bitmap-only sweep cannot see a mark that only
    # exists in a header generation.
    #
    # A separate knob rather than an extension of `GCRY_BITMAP` so that the
    # mark-only representation, which is gated and measured, stays exactly as it
    # shipped while this is still being built out. Nursery chunks are excluded
    # under both: their allocation is still `alloc_nursery`'s freelist, so `occ`
    # is not maintained for them (Phase 8).
    # Allocation-free kernel backend selected once for this heap. Keeping the
    # concrete value behind Base removes the per-call UInt8 tier switch.
    @kernels : Kernels::Base = Kernels::Scalar.new

    def simd_tier : UInt8
      @kernels.tier
    end

    # Mark-loop prefetch pipeline (`GCRY_PREFETCH`, default on). See
    # `serial_mark_drain`.
    property mark_prefetch : Bool = true
    # `alloc_pfw` (prefetch-for-write distance) is in `heap_hot.cr`.
    # Ask the kernel for transparent huge pages on GC chunks instead of the
    # default MADV_NOHUGEPAGE (`GCRY_HUGEPAGES=1`).
    #
    # **This is a no-op today, and it was measured as one** (+0.5% mark, +0.2%
    # alloc, RSS -4.3% at t=-1.01 — nothing on any axis). Chunks are 128 KiB
    # *separate* mmaps, and THP can only back a >=2 MiB region within a single
    # VMA, so a 128 KiB mapping can never be huge-backed no matter what it is
    # advised. The plan's "reserved arena + MADV_HUGEPAGE" phrasing is therefore
    # not two options but one prerequisite and one mechanism: without a large
    # contiguous arena to carve chunks from, this advice cannot be honoured.
    #
    # Kept because it is the correct mechanism and the place the arena work
    # lands, not because it currently does anything. Never defaulted.
    property hugepages : Bool = false
    @freelists = uninitialized StaticArray(Void*, SIZE_CLASS_COUNT)
    @nursery_freelists = uninitialized StaticArray(Void*, SIZE_CLASS_COUNT)
    # Tight-grow: freelist nodes that live in the current grow chunk (newest
    # mmap for the class). Alloc prefers these so older chunks are not
    # refilled and can become fully empty for munmap.
    @prefer_freelists = uninitialized StaticArray(Void*, SIZE_CLASS_COUNT)
    @grow_lo = uninitialized StaticArray(UInt64, SIZE_CLASS_COUNT)
    @grow_hi = uninitialized StaticArray(UInt64, SIZE_CLASS_COUNT)
    # True while freelist blocks are still MAP_ANONYMOUS-zeroed (skip malloc clear).
    @freelist_clean = uninitialized StaticArray(Bool, SIZE_CLASS_COUNT)
    @nursery_freelist_clean = uninitialized StaticArray(Bool, SIZE_CLASS_COUNT)
    @large_freelists = uninitialized StaticArray(Void*, LARGE_FREE_BUCKETS)
    # Magic reciprocals for `offset / block_bytes` — see `Heap.block_magic`.
    @block_magic = uninitialized StaticArray(UInt64, SIZE_CLASS_COUNT)
    @destroyed = false
    @nursery_alloc_bytes = Atomic(UInt64).new(0_u64)
    # Lazily rebuilt address-sorted index (mark / static exclusion).
    @chunk_index : ChunkHeader** = Pointer(ChunkHeader*).null
    @chunk_index_count = 0
    @chunk_index_cap = 0
    # Last-chunk cache: most `chunk_containing` lookups during a mark come
    # from the same chunk (a hot object references its neighbours, and the
    # mark stack drains chunks in LIFO order). One O(1) range check replaces
    # the binary search for the common case.
    @last_chunk_idx : Int32 = -1
    @last_chunk_lo : UInt64 = 0_u64
    @last_chunk_hi : UInt64 = 0_u64
    @pause_ring = uninitialized StaticArray(UInt64, PAUSE_RING_SIZE)
    @pause_ring_len = 0
    @pause_ring_pos = 0
    # TLAB / parallel-mark (see tlab.cr / parallel_mark.cr) — init here for process GC.
    # Must stay SpinLock (not pthread_mutex): STW can suspend a mutator that
    # holds a freelist lock; a sleeping mutex then deadlocks the collector /
    # peers (seen: collections=0, heap growth unbounded, thr ~12k).
    # @alloc_lock: large objects + TLAB table boot. Per-size-class freelist
    # heads use @freelist_locks / @nursery_freelist_locks so Parallel workers
    # allocating different sizes do not serialise on one lock.
    # STW sweep must not take freelist locks (suspended mutator may hold them).
    @alloc_lock = Crystal::SpinLock.new
    @freelist_locks = uninitialized StaticArray(Crystal::SpinLock, SIZE_CLASS_COUNT)
    @nursery_freelist_locks = uninitialized StaticArray(Crystal::SpinLock, SIZE_CLASS_COUNT)
    # Atomic RMW on every alloc/free counter update. Off until a **second
    # thread is created**, which `GC.pthread_create` flips (gc_override), and
    # `EC_PARALLELISM>1` still sets up front.
    #
    # It used to say that single mutator plus a rare SYSMON was "fine with plain
    # get/set". It is not: `set(get + 1)` loses increments outright once two
    # threads run it, measured as the process heap's counter permanently behind
    # in 3 runs of 40 (src/gcry/invariant.cr). And the cost that bought is not
    # what the comment claimed either — on x86_64 `set` compiles to `xchg`,
    # which is locked whether you ask or not, so the plain path was already
    # paying for a locked instruction per counter and losing updates for it.
    # `GCRY_HEAP_COUNTERS_ATOMIC=0/1` runs the arms side by side — on the header
    # layout only. The bitmap allocator implies atomic counters
    # (`counters_atomic?`), so on the default layout this flag decides nothing
    # but the checker's scope (`counters_may_lose_updates?`), and a "plain" arm
    # that clears it measures the atomic path twice: `make counter-loss` did,
    # from the headerless default until 2026-10-14.
    property heap_counters_atomic : Bool = false

    # Set when `GCRY_HEAP_COUNTERS_ATOMIC` names a value: an explicit arm must
    # survive the flip that `GC.pthread_create` would otherwise do, or the two
    # arms cannot be run side by side and the "plain path loses updates" half of
    # the gate can never be shown.
    property heap_counters_atomic_pinned : Bool = false

    # Research only, and no knob: take the plain `set(get + n)` branch of every
    # counter update even where the layout implies atomics, so `make
    # counter-loss` has a red arm that is plain on the default layout. Read on
    # the locked and free paths only (`counters_atomic?`); the hit path keeps
    # its own per-set counters and never asks.
    property debug_plain_counters : Bool = false
    @index_lock = Crystal::SpinLock.new
    # `@chunks` surgery only. Separate from `@index_lock` on purpose: the
    # unlink walks the list to find a predecessor, and holding the index
    # lock across that O(n) walk starves every `chunk_containing` — a
    # 2-core Darwin runner went from a 1m50s job to a 20-minute timeout in
    # the STW × TLAB property test. This one is contended only by other
    # list mutations. Order is list → index; nothing goes the other way.
    @chunk_list_lock = Crystal::SpinLock.new
    # The chunk `map_chunk` is publishing: on `@chunks` and not yet in the
    # index. A stop can suspend the mapper between the two — inside
    # `index_insert` most often, where a fresh radix leaf is mapped and first
    # touched — and the chunk is then listed and unindexed for the whole
    # collection. That is harmless: nothing in it is live yet, a bitmap chunk
    # is born CURSOR and a large one with an all-zero header
    # (`sweep_large_one`), and every unlink waits for `@chunk_list_lock`, which
    # the mapper holds. `audit_chunk_list` excuses exactly this chunk, and
    # only while its publisher (`@chunk_publisher`, the `Thread`'s address) is
    # a thread the stop suspended; it counts what it excuses. In
    # `make chunk-list-drift`'s window-free arm the idle thread's birth chunk
    # was caught there in 38 of 1000 children, every one stopped inside
    # `index_insert_locked` before its radix entries were written. A
    # publisher the stop left running — an exempt thread, or one not on
    # Crystal's list — is mutating the index under the collector's unlocked
    # reads, and its chunk stays counted.
    @chunk_publishing = Pointer(ChunkHeader).null
    @chunk_publisher = 0_u64
    # Listed-and-unindexed chunks `audit_chunk_list` excused as in flight.
    getter chunk_list_publishing_excused : UInt64 = 0_u64
    # Research only: called by `map_chunk` under `@chunk_list_lock`, between
    # reading the list head and storing the new one — on whatever thread is
    # mapping, so it must not allocate. A hook that parks its thread there
    # until a stop has come and gone puts the stop's sweep in front of a
    # prepend it froze half-done, every time
    # (`process_spec/regression/75_stop_sweep_frozen_mapper_spec.cr`).
    property chunk_publish_hook : Proc(Nil)? = nil
    @post_stw_mutex = uninitialized Gcry::OS::PthreadMutexT
    @tlab_enabled = false
    @tlab_refills = 0_u64
    # Threads past `MAX_TLABS` that share a TLAB / alloc-batch slot by key.
    @tlab_slots_shared = 0_u64
    @alloc_batch_slots_shared = 0_u64
    # Refills that a collection stopped part-way and that were thrown away.
    @tlab_refill_discards = 0_u64
    # Classes whose list a discarded refill dropped; the next sweep rebuilds
    # them from the chunks.
    @freelist_rebuild_request = 0_u64
    @freelist_rebuild_request_nursery = 0_u64
    @tlab_steals = 0_u64
    @tlab_hits = Atomic(UInt64).new(0_u64)
    @tlabs_booted = false
    @tlab_epoch = Atomic(UInt64).new(0_u64)
    # TLAB-off batch: claim N under freelist lock as USED, consume from
    # thread stash without that lock (safe with lazy sweep). 0 = off.
    property alloc_batch : Int32 = 0
    @alloc_batches_booted = false
    @alloc_batch_epoch = Atomic(UInt64).new(0_u64)
    @alloc_batch_hits = Atomic(UInt64).new(0_u64)
    @alloc_batch_refills = 0_u64
    @parallel_mark_workers = 1
    @force_serial_mark = false
    @parallel_mark_runs = 0_u64
    @parallel_mark_stolen = 0_u64
    @mark_lock = Crystal::SpinLock.new
    @mark_parallel = false
    @mark_worker_threads = [] of Thread
    @mark_pthreads = uninitialized StaticArray(Gcry::OS::PthreadT, 15)
    @mark_pthread_count = 0
    @mark_pthread_mode = false
    # Per-worker mark-stack shards (`mark_shard`): a raw mmap'd buffer of up
    # to `MARK_PUSHBUF_CAP` `Void*` as base, top and limit addresses, and the
    # bytes the worker scanned, per slot. 16 slots: slot 0 the collecting
    # (master) thread, 1..15 the pthread helpers. Raw mmap, not a MarkStack
    # per slot, because these are created lazily during a collection and a
    # managed allocation there is forbidden under -Dgc_none.
    @mark_pushbuf_slots = uninitialized StaticArray(UInt64, 256)
    # Workers claim a slot once (thread-local `@@mark_worker` survives across
    # collections, so the same pthread keeps its slot).
    @mark_slot_claim = Atomic(Int32).new(1)
    @mark_epoch = Atomic(UInt64).new(0_u64)
    @mark_shutdown = Atomic(Int32).new(0)
    # The word idle mark helpers wait on (`mark_wait`), bumped when a cycle
    # starts, and how many are waiting (`wake_mark_helpers`).
    @mark_wake = Atomic(Int32).new(0)
    @mark_sleepers = Atomic(Int32).new(0)
    # Waits on `@mark_wake` that a wake ended before their timeout
    # (`parallel_mark_wakes`).
    @parallel_mark_wakes = Atomic(UInt64).new(0_u64)
    # Markers polling an empty shared stack in a cycle, before they park
    # (`MarkDrought`).
    @mark_spinners = Atomic(Int32).new(0)
    @mark_workers_busy = Atomic(Int32).new(0)
    # In-header mark generation (bits 8–15). clear_all_marks bumps this (O(1))
    # instead of walking the heap; wraps at 255 with a full clear. Synced to
    # BlockHeader.mark_gen for barrier / BlockHeader.marked? callers.
    @header_mark_gen = 1_u8
    @header_mark_gen_full_clears = 0_u64
    getter header_mark_gen : UInt8
    getter header_mark_gen_full_clears : UInt64
    # HDR pause histogram (logarithmic, power-of-two buckets, 1ns..~1s).
    # PAUSE_HDR_BUCKETS = 32 → bucket `i` covers [2^i, 2^(i+1)) ns.
    @pause_hdr = uninitialized StaticArray(UInt64, PAUSE_HDR_BUCKETS)
    # Nesting depth: realloc (and similar) suppress auto-collect while a block
    # is only kept alive via add_root / in-flight copy. Must be Atomic —
    # Parallel EC races on plain Int left suppress stuck high → no auto-GC
    # (seen: suppress≈4607, collections=0 after atomic alloc-counter unlock).
    @suppress_collect = Atomic(Int32).new(0)

    def initialize
      # Both read through Gcry::OS.getenv rather than ENV[]: under -Dgc_none this
      # runs inside GC.init, before Fiber exists, where ENV[] allocates and can
      # SEGV (gc_override.cr:520).
      @kernels = Kernels.for_tier(Cpu.tier_from_env)
      # Headerless *requires* the bitmap representation, and is not optional
      # about it. The freelist allocator threads `next_free` through the block
      # header, and a headerless small block has none — so every freelist push
      # writes a link into the object's own first words. A heap constructed
      # without `bitmap_alloc` would corrupt silently and only surface after
      # tens of thousands of operations, so the dependency is enforced here
      # rather than documented.
      {% if !flag?(:gcry_block_headers) %}
        @bitmap_alloc = true
        @bitmap_marks = true
      {% else %}
        @bitmap_alloc = Heap.bitmap_alloc_from_env
        @bitmap_marks = @bitmap_alloc || Heap.bitmap_marks_from_env
      {% end %}
      radix_init if Heap.chunk_radix_wanted?(@bitmap_alloc)
      bitmap_alloc_init
      @freelists = StaticArray(Void*, SIZE_CLASS_COUNT).new(Pointer(Void).null)
      @nursery_freelists = StaticArray(Void*, SIZE_CLASS_COUNT).new(Pointer(Void).null)
      @prefer_freelists = StaticArray(Void*, SIZE_CLASS_COUNT).new(Pointer(Void).null)
      @grow_lo = StaticArray(UInt64, SIZE_CLASS_COUNT).new(0_u64)
      @grow_hi = StaticArray(UInt64, SIZE_CLASS_COUNT).new(0_u64)
      @freelist_clean = StaticArray(Bool, SIZE_CLASS_COUNT).new(false)
      @nursery_freelist_clean = StaticArray(Bool, SIZE_CLASS_COUNT).new(false)
      @large_freelists = StaticArray(Void*, LARGE_FREE_BUCKETS).new(Pointer(Void).null)
      @pause_ring = StaticArray(UInt64, PAUSE_RING_SIZE).new(0_u64)
      @pause_hdr = StaticArray(UInt64, PAUSE_HDR_BUCKETS).new(0_u64)
      @block_bytes = StaticArray(UInt64, SIZE_CLASS_COUNT).new(0_u64)
      @block_magic = StaticArray(UInt64, SIZE_CLASS_COUNT).new(0_u64)
      SIZE_CLASS_COUNT.times do |i|
        @block_bytes[i] = BlockHeader::SIZE.to_u64 + SizeClasses.payload(i).to_u64
        @block_magic[i] = Heap.block_magic(@block_bytes[i])
      end
      @tlab_enabled = false
      @tlab_refills = 0_u64
      @tlab_steals = 0_u64
      @tlabs_booted = false
      @tlab_epoch = Atomic(UInt64).new(0_u64)
      @alloc_batch = 0
      @alloc_batches_booted = false
      @alloc_batch_epoch = Atomic(UInt64).new(0_u64)
      @alloc_batch_hits = Atomic(UInt64).new(0_u64)
      @alloc_batch_refills = 0_u64
      @suppress_collect = Atomic(Int32).new(0)
      @alloc_lock = Crystal::SpinLock.new
      init_freelist_locks
      @index_lock = Crystal::SpinLock.new
      @chunk_list_lock = Crystal::SpinLock.new
      init_post_stw_mutex
      @parallel_mark_workers = 1
      @force_serial_mark = false
      @parallel_mark_runs = 0_u64
      @parallel_mark_stolen = 0_u64
      @mark_lock = Crystal::SpinLock.new
      @mark_parallel = false
      @mark_worker_threads = [] of Thread
      # PthreadT is Void* on musl/darwin/BSD (no .new) and an integer alias on glibc.
      zero_tid = uninitialized Gcry::OS::PthreadT
      pointerof(zero_tid).clear
      @mark_pthreads = StaticArray(Gcry::OS::PthreadT, 15).new(zero_tid)
      @mark_pthread_count = 0
      @mark_pthread_mode = false
      @mark_pushbuf_slots = StaticArray(UInt64, 256).new(0_u64)
      @mark_slot_claim = Atomic(Int32).new(1)
      @mark_epoch = Atomic(UInt64).new(0_u64)
      @header_mark_gen = 1_u8
      @header_mark_gen_full_clears = 0_u64
      # Large chunks use the header generation under both representations.
      BlockHeader.mark_gen = @header_mark_gen
      @mark_shutdown = Atomic(Int32).new(0)
      @mark_wake = Atomic(Int32).new(0)
      @mark_sleepers = Atomic(Int32).new(0)
      @parallel_mark_wakes = Atomic(UInt64).new(0_u64)
      @mark_spinners = Atomic(Int32).new(0)
      @mark_workers_busy = Atomic(Int32).new(0)
      @clear_stack_enabled = false
      @clear_stack_bytes = 4096_u64
      @clear_stack_every = 1
      @scrub_fibers_enabled = false
      @fiber_scrub_bytes = FIBER_CLEAR_STACK_CAP
      @clear_stack_bytes_total = 0_u64
      @fiber_scrub_bytes_total = 0_u64
      @clear_stack_calls = 0_u64
      init_fast_path_tables
      @fiber_scrub_runs = 0_u64
      @clear_stack_ops = 0_u64
    end

    def finalize
      destroy
    end

    # Release all mapped memory. Safe to call multiple times.
    def destroy : Nil
      @fast_path = false
      return if @destroyed
      @destroyed = true
      shutdown_mark_workers
      release_mark_buffers
      flush_all_tlabs
      flush_all_alloc_batches
      # MUST tear down collector state (pending chunk flush, finalizers,
      # mark-stack) BEFORE unmapping the chunk list — destroy_collector walks
      # @chunks for flush_pending_dormant_chunks and
      # flush_pending_page_release_chunks. Reversing the order causes a
      # use-after-unmap SIGSEGV in at_exit handlers.
      destroy_collector
      destroy_cursor_sets

      chunk = @chunks
      while chunk
        nxt = chunk.value.next
        # Reserve chunks go with their region below, not one by one: on
        # Windows releasing the first of them (the region's base) releases
        # the whole region, and the next `nxt` read faulted — Windows CI run
        # `36109015597`, `spec/oom_reserve_spec.cr`.
        unless ChunkHeader.reserve?(chunk)
          # A live large block's room goes first: its unmap below covers
          # only its mapping (`release_large_reservation`).
          release_large_reservation(chunk) if ChunkHeader.large?(chunk)
          Gcry.os_unmap(chunk.as(Void*), chunk.value.mapped_bytes.to_u64)
        end
        chunk = nxt
      end
      unless @oom_reserve_size == 0
        Gcry.os_unmap(Pointer(Void).new(@oom_reserve_base), @oom_reserve_size)
        @oom_reserve_base = 0_u64
        @oom_reserve_size = 0_u64
        @oom_reserve_used = 0_u64
      end

      @chunks = Pointer(ChunkHeader).null
      @freelists = StaticArray(Void*, SIZE_CLASS_COUNT).new(Pointer(Void).null)
      @nursery_freelists = StaticArray(Void*, SIZE_CLASS_COUNT).new(Pointer(Void).null)
      @prefer_freelists = StaticArray(Void*, SIZE_CLASS_COUNT).new(Pointer(Void).null)
      @grow_lo = StaticArray(UInt64, SIZE_CLASS_COUNT).new(0_u64)
      @grow_hi = StaticArray(UInt64, SIZE_CLASS_COUNT).new(0_u64)
      @freelist_clean = StaticArray(Bool, SIZE_CLASS_COUNT).new(false)
      @nursery_freelist_clean = StaticArray(Bool, SIZE_CLASS_COUNT).new(false)
      @large_freelists = StaticArray(Void*, LARGE_FREE_BUCKETS).new(Pointer(Void).null)
      @heap_size.set(0_u64)
      @free_bytes.set(0_u64)
      @total_bytes.set(0_u64)
      @bytes_since_gc.set(0_u64)
      @large_free_bytes = 0_u64
      @large_mapped_bytes = 0_u64
      @large_reserved_bytes = 0_u64
      @live_objects.set(0_u64)
      @nursery_alloc_bytes.set(0_u64)
      @tlab_hits.set(0_u64)
      @large_cache_hits.set(0_u64)
      @large_cache_misses.set(0_u64)
      unless @chunk_index.null?
        LibC.free(@chunk_index.as(Void*))
        @chunk_index = Pointer(ChunkHeader*).null
      end
      @chunk_index_count = 0
      @chunk_index_cap = 0
      # No bitmap teardown: the mark bitmaps live inside the chunks and are
      # unmapped with them. That is the whole point of putting them there.
      radix_destroy
    end

    # `GCRY_BITMAP=1`. Read with Gcry::OS.getenv, not ENV[] — see `initialize`.
    def self.bitmap_marks_from_env : Bool
      env_is_one?("GCRY_BITMAP")
    end

    # Implies `GCRY_BITMAP`. The process GC (`-Dgc_none`) has it **on** unless
    # `GCRY_BITMAP_ALLOC=0`: the five-arm paired run in
    # `bench/log/linux/2026-09-06-bitmap-default-ab/` put the freelist default
    # at 74.9% of Boehm at 1.87x its peak RSS with 1 671 faults per 1 000
    # requests, and this allocator on the same layout at 105.3% [99.2, 111.3]
    # at 1.30x with 2.7 - 141.9% [132.1, 151.6] of the freelist at 0.69x its
    # peak. Library heaps keep the freelist unless `GCRY_BITMAP_ALLOC=1`, so
    # the unit suite still exercises both paths by construction.
    def self.bitmap_alloc_from_env : Bool
      {% if flag?(:gc_none) %}
        !env_is_zero?("GCRY_BITMAP_ALLOC")
      {% else %}
        env_is_one?("GCRY_BITMAP_ALLOC")
      {% end %}
    end

    # `GCRY_CHUNK_RADIX=1`.
    def self.chunk_radix_from_env : Bool
      env_is_one?("GCRY_CHUNK_RADIX")
    end

    # The table is on by default under the bitmap allocator, because `realloc`
    # and `free` resolve their pointer through it without the index lock
    # (`chunk_for_owned`); `GCRY_CHUNK_RADIX=0` turns it off, `=1` turns it
    # on for the header allocator too.
    def self.chunk_radix_wanted?(bitmap_alloc : Bool) : Bool
      return false if env_is_zero?("GCRY_CHUNK_RADIX")
      bitmap_alloc || chunk_radix_from_env
    end

    private def self.env_is_one?(name : String) : Bool
      raw = Gcry::OS.getenv(name)
      return false if raw.null?
      raw.value == '1'.ord.to_u8 && (raw + 1).value == 0
    end

    private def self.env_is_zero?(name : String) : Bool
      raw = Gcry::OS.getenv(name)
      return false if raw.null?
      raw.value == '0'.ord.to_u8 && (raw + 1).value == 0
    end

    # Specs and `gc_override` may switch representation, but only before any
    # chunk has been carved: `data_offset` is baked into every chunk at
    # `map_chunk`, so flipping this under a live heap would leave chunks whose
    # blocks start somewhere the heap no longer believes they do.
    def bitmap_marks=(value : Bool) : Bool
      if value != @bitmap_marks && !@chunks.null?
        raise ArgumentError.new("bitmap_marks cannot change once chunks are mapped")
      end
      {% if !flag?(:gcry_block_headers) %}
        return value # headerless cannot run on the header representation
      {% end %}
      @bitmap_alloc = false unless value
      @bitmap_marks = value
    end

    getter? bitmap_alloc : Bool = false

    # TLAB is a freelist mechanism — per-thread freelist heads — and the pool
    # cursor replaces it outright. Enabling both would have two allocators
    # handing out the same blocks.
    def bitmap_alloc=(value : Bool) : Bool
      {% if !flag?(:gcry_block_headers) %}
        # Cannot be turned off: a headerless small block has no header for the
        # freelist to thread `next_free` through, so the freelist allocator
        # would write links into live objects.
        return true
      {% end %}
      if value != @bitmap_alloc && !@chunks.null?
        raise ArgumentError.new("bitmap_alloc cannot change once chunks are mapped")
      end
      if value
        @bitmap_marks = true
        @tlab_enabled = false
        # The streaming sweep settles a whole chunk's reclaim with one
        # `live_objects_sub(freed)`, where `freed` is a popcount over a bitmap
        # other threads are allocating into. The default counter path is a
        # non-atomic get/set — chosen deliberately to keep a LOCK off the EC1
        # alloc hot path — and a lost update there costs *one* object when the
        # header arm decrements per block, but the whole batch here. Measured as
        # `reported=0 walked=117`, the counter saturating at zero.
        @heap_counters_atomic = true
      end
      @bitmap_alloc = value
    end

    def malloc(size : Int) : Void*
      u = fast_alloc(size.to_u64, false)
      unless u.null?
        # The same hooks the slow path runs, so `GCRY_DEBUG_INVARIANTS=1`
        # and the trace cover the hit path rather than closing it.
        Invariant.after_malloc(self, u, size.to_u64)
        Trace.after_malloc(u, size.to_u64, atomic: false)
        return u
      end
      allocate_entry(size.to_u64, false, true)
    end

    # Bytes added to every atomic request. Boehm adds one byte to every
    # request (`EXTRA_BYTES` with all-interior pointers), and Crystal's
    # stdlib has come to rely on it for byte buffers: `String::Builder#to_s`
    # writes its terminator one past its buffer, and `BitArray#[](start,
    # count)` writes a word past `@bits`. gcry's size classes are exact, so
    # each landed on the next block
    # (`bench/log/linux/2026-10-05-string-builder-terminator/`). Atomic only:
    # the overruns found are all in pointer-free buffers. Slack on every
    # request cost binary-trees 36% more peak RSS; atomic only cost about 1%.
    # The process GC sets 1 (`GCRY_ATOMIC_SLACK=0` for exact classes); library
    # heaps stay exact.
    property atomic_slack : UInt64 = 0_u64

    def malloc_atomic(size : Int) : Void*
      # Saturating, as Boehm's `SIZET_SAT_ADD`: wrapped, `SIZE_MAX` asked for
      # 0 bytes and got a block; saturated, it fails as `malloc` does.
      n = sat_add(size.to_u64, @atomic_slack)
      u = fast_alloc(n, true)
      unless u.null?
        Invariant.after_malloc(self, u, n)
        Trace.after_malloc(u, n, atomic: true)
        return u
      end
      allocate_entry(n, true, false)
    end

    # The slow path of `malloc` and `malloc_atomic`: three tail calls, so that
    # no frame the hit path wrote is live across a collection the slow path
    # triggers, and no frame built for it reads what the hit path left.
    #
    # The hit path is inlined into the allocation entry (`GC.malloc_atomic` is
    # `Heap#malloc_atomic` with `fast_alloc` folded in), and it spills: block
    # addresses, the cursor's word base, a block size. On the slow path those
    # slots are not written, so when the entry called `allocate` itself they
    # sat in a live frame above `collect_entry_sp` holding whatever the last
    # frame at that depth had left there — and the conservative scan kept it.
    # Measured on crystal-metric (`bench/log/linux/2026-10-22-regexdna-peak/`):
    # RegexDna's 19% lower peak with the occupancy claim was one such slot
    # going away (the pre-claim `Heap#malloc_atomic`'s `0x58(%rsp)`, holding
    # the dead `Fasta` and so its 64 MiB buffer through three collections),
    # and on 0.39.0 the entry's slots hold Knuckeotide's dead hash buffers.
    #
    # Called in tail position, this is reached by a jump once the entry has
    # popped its frame. It reads how far down the wipe may go
    # (`Roots.wipe_limit`: the running fiber's stack, a thread-local load that
    # is a call, so this one has a frame) and jumps on to `allocate_wipe`.
    # That one has no frame (a frame record on Darwin): it zeroes the stack
    # below the SP it was entered with, which is where the entry's frame and
    # this one's were, and jumps on to `allocate_traced`, whose frame and the
    # collector's are then built over zeros and hold only what they write
    # (`Roots.wipe_below_sp`). The bound is read a frame above the wipe and
    # not in it because that frame has a slot nothing writes on aarch64
    # Darwin (`sub sp, #0x50`, four register pairs at `0x10`-`0x4f`, the
    # accessor's word at `0x8`, `[sp]` unwritten): wiped from below that
    # frame, as the first bounded version did, the word was left as it was
    # (regression 86's entry arm). Where the entry is inlined into its caller
    # instead, the caller's own frame is the caller's affair, as it is under
    # any conservative collector.
    #
    # `allocate_wipe` takes four arguments, `self` included, so that on
    # Windows x64, which passes four in registers, the jump to it is still a
    # sibling call: a fifth would go on the stack, in an area the entry's
    # caller never reserved, and LLVM would make it a call.
    #
    # In a debug build nothing is a tail call: the three frames stay, the wipe
    # (not inlined) clears below its own frame, and `allocate_traced` is built
    # over that. Regression 79 bounds what is left there.
    @[NoInline]
    private def allocate_entry(size : UInt64, atomic : Bool, clear : Bool) : Void*
      limit = @slow_entry_wipe ? Roots.wipe_limit(Roots.hardware_stack_pointer.address) : 0_u64
      flags = (atomic ? 1_u8 : 0_u8) | (clear ? 2_u8 : 0_u8)
      allocate_wipe(size, flags, limit)
    end

    @[NoInline]
    private def allocate_wipe(size : UInt64, flags : UInt8, limit : UInt64) : Void*
      if (watch = @slow_wipe_watch) != 0
        sp = Roots.hardware_stack_pointer.address
        @slow_wipe_sp = sp if @slow_wipe_sp == 0 && sp < watch && watch &- sp < 65536
      end
      Roots.wipe_below_sp(limit)
      return allocate_traced_below_gap(size, flags & 1 != 0, flags & 2 != 0) if @slow_wipe_gap
      allocate_traced(size, flags & 1 != 0, flags & 2 != 0)
    end

    # Research only, regression 86's known stale words: `allocate_traced`'s
    # frame and the collector's, built below `SLOW_WIPE_GAP_WORDS` words that
    # nothing writes, inside the band `allocate_wipe` clears (1 KiB below its
    # SP). Whatever the stack held there before the allocation (the pattern
    # the spec plants) is still there at the collection unless the wipe ran,
    # on every target and whatever the hit path's frame looks like.
    @[NoInline]
    private def allocate_traced_below_gap(size : UInt64, atomic : Bool, clear : Bool) : Void*
      gap = uninitialized StaticArray(UInt64, SLOW_WIPE_GAP_WORDS)
      asm("" :: "r"(gap.to_unsafe) : "memory" : "volatile")
      ptr = allocate_traced(size, atomic, clear)
      asm("" :: "r"(gap.to_unsafe) : "memory" : "volatile")
      ptr
    end

    SLOW_WIPE_GAP_WORDS = 32
    @[NoInline]
    private def allocate_traced(size : UInt64, atomic : Bool, clear : Bool) : Void*
      ptr = allocate(size, atomic: atomic, clear: clear)
      Invariant.after_malloc(self, ptr, size)
      Trace.after_malloc(ptr, size, atomic: atomic)
      ptr
    end

    # Research knob, `GCRY_SLOW_ENTRY_WIPE=0`: skip `allocate_wipe`'s wipe,
    # the control arm of the measurement and of its regression.
    property slow_entry_wipe : Bool = true

    # Regression 86's probe of where the wipe starts. While `slow_wipe_watch`
    # is an SP (not 0), the first slow path to run within 64 KiB below it
    # records the SP `allocate_wipe` ran at, the top of its wipe, in
    # `slow_wipe_sp` (reset to 0 to record again). Scoped to that stack
    # because gcry's own threads allocate too, and one load when off: a store
    # into the heap on every thread's slow path would share a line among
    # them. The regression checks it against the SP the allocation entry was
    # called with: the wipe must start within a frame record of it.
    property slow_wipe_watch : UInt64 = 0_u64
    property slow_wipe_sp : UInt64 = 0_u64
    # Regression 86: build the slow path's frames below an unwritten gap
    # (`allocate_traced_below_gap`).
    property slow_wipe_gap : Bool = false

    # Boehm's `GC_realloc`: null is `malloc(size)`, and size 0 frees
    # `pointer` and answers null (`mallocx.c`, as C's `realloc` does in glibc).
    def realloc(pointer : Void*, size : Int) : Void*
      if size == 0 && !pointer.null?
        free(pointer)
        return Pointer(Void).null
      end
      fresh = realloc_owned(pointer, size)
      raise ArgumentError.new("pointer is not a gcry allocation") if fresh.null?
      fresh
    end

    # Boehm's `GC_size`: the usable size of the live block containing
    # `pointer` — its base or any byte inside it, as Boehm accepts — at least
    # what was requested for it. 0 when no live block of this heap contains
    # `pointer` (null, freed — a cursor's claim included — LibC, another
    # heap). Crystal's std_spec asks it about a `String`'s data, which starts
    # inside the block.
    def usable_size(pointer : Void*) : UInt64
      found = find_live_object_with_chunk(pointer)
      return 0_u64 unless found
      header, chunk = found
      owned_size(chunk, header)
    end

    # What `realloc` copies and `usable_size` reports, for a block already
    # proven owned in `chunk`.
    private def owned_size(chunk : ChunkHeader*, header : BlockHeader*) : UInt64
      if ChunkHeader.large?(chunk)
        # A large block keeps its header in *both* builds, and its header
        # holds the size actually requested. `block_payload` would give the
        # mapping extent instead — an upper bound, and copying that many
        # bytes reads past the object.
        ChunkHeader.large_payload(chunk)
      else
        block_payload(chunk, header)
      end
    end

    # `realloc`, answering null instead of raising when `pointer` is not a
    # gcry allocation, so `GC.realloc` can route a bootstrap-era pointer to
    # LibC without a lookup of its own. A non-null `pointer` with size 0 is
    # the caller's to free, as `realloc` and `GC.realloc` do: null is this
    # method's "not mine", so it cannot also mean "freed".
    def realloc_owned(pointer : Void*, size : Int) : Void*
      new_size = size.to_u64
      return malloc(new_size) if pointer.null?

      header = BlockHeader.from_user(pointer)
      # One lookup, shared by the ownership test and by the size/atomicity
      # reads below — see `owns_user_pointer_in?` and `chunk_for_owned`.
      rchunk = chunk_for_owned(pointer)
      return Pointer(Void).null unless rchunk
      return Pointer(Void).null unless owns_user_pointer_in?(pointer, header, rchunk)

      # Size and atomicity from the chunk (7.2 / 7.6). Reading them from the
      # block returns the object's own first words under headerless — a garbage
      # `old_size` here becomes the length of the copy into the new block.
      old_size = owned_size(rchunk, header)
      # A large block's atomicity lives in its chunk's header, not at the user
      # pointer `from_user` gives under headerless.
      header = ChunkHeader.large_header(rchunk) if ChunkHeader.large?(rchunk)
      atomic = atomic_of(rchunk, header)
      # The same slack as `malloc_atomic`, so a buffer grown by `realloc`
      # keeps the byte past its end that Boehm would have given it. Saturating
      # for the same reason: wrapped, `realloc(p, SIZE_MAX)` became a zero-byte
      # request and lost the contents.
      new_size = sat_add(new_size, @atomic_slack) if atomic

      # A large block shrunk below half its size moves, as Boehm's
      # `GC_realloc` moves anything shrunk below half (`lb < sz/2`): clearing
      # the cut-off tail in place would write — and fault in — pages the
      # block may never have touched. `GC.malloc(512 MiB)` then
      # `GC.realloc(p, 8)` took RSS from 7 MB to 519 MB and 123 ms that way.
      shrink_move = !atomic && new_size < old_size && ChunkHeader.large?(rchunk) &&
                    new_size < (old_size >> 1)
      if new_size <= old_size && !shrink_move
        # In place, so the block keeps `old_size`, and a later `realloc` back
        # up to it returns in place too: whatever the shrink cut off has to
        # read as zeroes by then. Boehm's `GC_realloc` clears it here
        # (`mallocx.c`, `BZERO(p + lb, orig_sz - lb)`), and `gc.h` promises
        # the grown part of an object zeroed, "not guaranteed for atomic
        # object type". Left as it was, a 0xFF-filled block shrunk to 8 bytes
        # and grown back came back with 56, 4 088 and 99 992 of its bytes
        # still 0xFF at 64, 4 096 and 100 000, and the scan went on reading
        # those stale words as pointers. Atomic blocks keep them: nothing
        # scans them, `gc.h` does not ask, and `String::Builder#to_s` shrinks
        # every builder it finishes. At most half a large block is cleared
        # here; below half it moves (above).
        (pointer.as(UInt8*) + new_size).clear(old_size &- new_size) unless atomic
        return pointer
      end
      # A large block grows where it stands when its mapping has room: the
      # rest of its last page, or the address space reserved past it when
      # `realloc` made it (`grow_large`). The old pointer is the new one, so
      # nothing the caller still reads through it changes.
      if new_size > old_size && @realloc_in_place && ChunkHeader.large?(rchunk) &&
         grow_large(rchunk, header, pointer, old_size, new_size, atomic)
        return pointer
      end
      # What the new block takes from the old: all of it on a grow, the kept
      # prefix on a moving shrink.
      copy_size = shrink_move ? new_size : old_size

      # Pin across allocate. The reason first written here — that the type_id
      # gate rejects raw Pointer buffers as ambient stack roots — **no longer
      # holds**: `GC.init` sets `type_id_gate_stacks = false` precisely because
      # gating stacks dropped Channel/Deque buffers and crashed
      # `Log::AsyncDispatcher`. Stack roots are ungated, so a raw buffer in a
      # register or stack slot is already a root.
      #
      # What still holds is the second reason, spelled out below: a minor may
      # not re-scan an old-gen owner, and Crystal stores the result only after
      # `realloc` returns. Rooting `fresh` on the same (stale) argument was
      # tried and measured — 3 of 40 against 1 of 40, and
      # `realloc_collect_overlaps` is 0 — so it is not done.
      #
      # Also suppress auto-collect for the fresh allocate: under Parallel EC a
      # mark miss on the pin still let sweep free `pointer`, then allocate
      # handed the same block back as `fresh` → copy of freed memory
      # (String::Builder#resize on /json).
      #
      # Do NOT free `pointer` here. Crystal updates owners after realloc
      # returns (`@indices = @indices.realloc(n)`): until that store, the ivar
      # still holds `pointer`. Freeing immediately lets a peer Parallel collect
      # reuse the block (e.g. as a String) while Hash.@indices still points at
      # it → Headers#[]? / keep_alive? SEGV with ASCII garbage @indices (GDB
      # EC4). Leave the old block for the next sweep once the caller drops it.
      # With one mutator there is no peer to collect during the allocation
      # (`@suppress_collect` forbids a self-triggered one), and `pointer` is in
      # this frame for the conservative scan; the root list costs a malloc, a
      # free and a walk per call, on a path JSON building takes several times
      # per request. Captured once so a flip mid-call cannot unbalance it.
      # Measured 2026-09-05: skipping this list for the conservative frame
      # scan was worth +0.3% on Kemal `/json` (t = 0.2), so the registration
      # stays as it was.
      # The thread's own cursor first. A hit cannot start a collection (the
      # hit path returns null at the threshold rather than collecting), so
      # nothing above applies to it: there is no window for a peer to free
      # `pointer` before the copy that this frame does not already cover, and
      # the hit path is only open with the nursery off, so every collection is
      # a major that scans this frame. Measured before this: `realloc` always
      # took the locked `allocate`, which was 10% of all allocations on Kemal
      # `/json` (`bitmap_locked_allocations`), and the root list's malloc,
      # free and walk came with it.
      fresh = fast_alloc(new_size, atomic)
      unless fresh.null?
        realloc_copy_enter
        begin
          fresh.as(UInt8*).copy_from(pointer.as(UInt8*), copy_size)
        ensure
          realloc_copy_leave
        end
        return fresh
      end

      rooted = true
      add_root(pointer)
      begin
        @suppress_collect.add(1)
        begin
          # A block `move_large_contents` will move takes a fresh mapping: the
          # move unmaps the new block's pages under the old block's, so a
          # recycled chunk's would be thrown away.
          recycle = !(@realloc_move && ChunkHeader.large?(rchunk) &&
                      rchunk.value.mapped_bytes >= Platform.host_page_size &+ REALLOC_MOVE_MIN)
          # A growth reserves room past a large block for the next one to
          # take in place (`large_reserve_extent`); a moving shrink does not.
          fresh = allocate(new_size, atomic: atomic, clear: !atomic, recycle: recycle, reserve: !shrink_move)
        ensure
          @suppress_collect.sub(1)
        end
        # The counter stays even though the window came back empty: it answers
        # "did a collection begin while a raw buffer was being copied into"
        # directly, which a crash-rate A/B cannot do at these rates.
        realloc_copy_enter
        begin
          unless !shrink_move && move_large_contents(rchunk, pointer, fresh, old_size)
            fresh.as(UInt8*).copy_from(pointer.as(UInt8*), copy_size)
          end
        ensure
          realloc_copy_leave
        end
        fresh
      ensure
        delete_root(pointer) if rooted
      end
    end

    # Data pages a large block must hold before `realloc` moves them rather
    # than copies them (`move_large_contents`). Each `mremap` flushes the TLB
    # of every CPU running the process, so the break-even rises with the
    # threads that are busy elsewhere. Growing an `IO::Memory` to 512 KiB by
    # 1 KiB writes, three threads spinning beside it: moving from 64 KiB on
    # was +10% against copying, from 256 KiB on ±1%; to 1 MiB, −9%; to 4 MiB,
    # −32%. With nothing else running every size gains (−15%, −28%, −46%)
    # (`bench/log/linux/2026-10-06-realloc-page-move/`).
    REALLOC_MOVE_MIN = 262144_u64

    # `realloc` of a large block moves its pages (Linux). Off by default: a
    # growth that cannot take place where the block stands (`grow_large`)
    # copies; `GCRY_REALLOC_MOVE=1` turns it on. Unsafe for a program that
    # reads a buffer after growing it, and Crystal's stdlib is one
    # (`move_large_contents`).
    property realloc_move : Bool = false
    # Moves done, and the bytes they did not copy.
    getter realloc_moves : UInt64 = 0_u64
    getter realloc_moved_bytes : UInt64 = 0_u64

    # `realloc` grows a large block where it stands when its mapping has room
    # (`grow_large`), and a growth that has to copy reserves room past the
    # block it copies into (`large_reserve_extent`). `GCRY_REALLOC_IN_PLACE=0`
    # turns both off: every growth copies, as before 2026-10-14.
    property realloc_in_place : Bool = true
    # Growths done in place, and the bytes they did not copy.
    getter realloc_in_place_grows : UInt64 = 0_u64
    getter realloc_in_place_bytes : UInt64 = 0_u64
    # Chunks mapped with room reserved past them, and the reserved bytes
    # still past the live ones (committed bytes leave it as they are taken).
    getter large_reservations : UInt64 = 0_u64
    getter large_reserved_bytes : UInt64 = 0_u64
    # Reservations the system refused, each a fresh mapping without room.
    getter large_reserve_failures : UInt64 = 0_u64

    # Smallest mapping `realloc` reserves room past, and how many doublings
    # of it the room holds (`large_reserve_extent`).
    #
    # One doubling. Against copying every growth (one binary,
    # `GCRY_REALLOC_IN_PLACE=0`, 5 interleaved trials): peak RSS −6% on
    # Revcomp and −17% on JsonParseSerializable and JsonParsePull, minor
    # faults −7%, −26% and −24%, and the largest address space the process
    # held (VmPeak) unchanged or smaller, 843 / 739 / 747 MiB against 842 /
    # 821 / 823. Three doublings took 0-6% fewer faults, the same time and
    # peak RSS on those rows, and 1.5-1.9× the address space (Revcomp
    # 1 611 MiB); only JsonGenerate, whose last 256 MiB copy they avoid, ran
    # 4% faster for it, at 2 433 MiB against 1 673. Two lost Revcomp's RSS
    # gain, its last copy falling at 128 MiB. The minimum from 64 KiB to
    # 1 MiB moved no row past its noise
    # (`bench/log/linux/2026-10-14-realloc-in-place/`).
    LARGE_RESERVE_MIN       = 262144_u64
    LARGE_RESERVE_DOUBLINGS =          1
    property large_reserve_min : UInt64 = LARGE_RESERVE_MIN
    property large_reserve_doublings : Int32 = LARGE_RESERVE_DOUBLINGS

    # Address space to reserve from the base of a `mapped`-byte large chunk
    # that `realloc` is growing into, or 0 for none: its first page, and
    # past it the rest rounded up to a power of two and doubled
    # `large_reserve_doublings` times (`ChunkHeader.grow_extent_log`).
    # `IO::Memory` and `String::Builder` grow to powers of two, which the
    # chunk and block headers (and an atomic block's extra byte) carry one
    # page past: so a doubling buffer grows that many times in place before
    # it copies again, and an `Array` (a quarter each step) about three times
    # as many. Rounding the whole mapping up instead held one doubling fewer
    # in the same address space: at one doubling, the same faults and peak
    # RSS for 130-518 MiB more of it (Revcomp 1 099 MiB against 843).
    #
    # Only for a growth: `realloc` is how Crystal grows every `Array`,
    # `IO::Memory` and `String::Builder`, and a block it grew once is one it
    # tends to grow again, where a block `malloc` sized is most often done.
    # Only from `large_reserve_min` up: each reservation costs two system
    # calls more than a mapping (the `mprotect` that commits its front, the
    # `munmap` of the room it did not use) and a second kernel mapping (Linux
    # `vm.max_map_count`), which large growths can pay and a stream of small
    # buffers need not. None under a finite `RLIMIT_AS`: address space is the
    # budget there, and a reservation would spend it on memory nobody uses.
    private def large_reserve_extent(mapped : UInt64) : UInt64
      return 0_u64 unless @realloc_in_place && mapped >= @large_reserve_min
      doublings = @large_reserve_doublings
      return 0_u64 if doublings <= 0 || doublings > 16
      page = Platform.host_page_size
      return 0_u64 if mapped <= page
      # log2 of the data pages rounded up to a power of two, then doubled,
      # within 2^47 (`BlockHeader::LARGE_SIZE_LIMIT` is 2^48).
      log = 64 - (mapped &- page &- 1).leading_zeros_count + doublings
      return 0_u64 if log > 47
      return 0_u64 unless address_space_unlimited?
      (1_u64 << log) &+ page
    end

    # Bytes of address space reserved for a large chunk from its base, what
    # its block may grow to where it stands; 0 when nothing is reserved.
    # Public for the specs.
    def large_grow_extent(chunk : ChunkHeader*) : UInt64
      log = ChunkHeader.grow_extent_log(chunk)
      log == 0 ? 0_u64 : (1_u64 << log) &+ Platform.host_page_size
    end

    # No `RLIMIT_AS` on this process (Linux; elsewhere address space is not
    # limited that way). Asked at each reservation, which already costs a
    # mapping, so a limit set after start-up is honoured.
    private def address_space_unlimited? : Bool
      address_space_limit == UInt64::MAX
    end

    # The soft `RLIMIT_AS` in bytes; `UInt64::MAX` when there is none, when it
    # cannot be read, and off Linux.
    private def address_space_limit : UInt64
      {% if flag?(:linux) %}
        rl = uninitialized LibC::Rlimit
        # 9 is `RLIMIT_AS` on every Linux architecture gcry builds for.
        return UInt64::MAX unless LibC.getrlimit(9, pointerof(rl)) == 0
        rl.rlim_cur == LibC::RlimT::MAX ? UInt64::MAX : rl.rlim_cur.to_u64
      {% else %}
        UInt64::MAX
      {% end %}
    end

    # A large mapping of *rounded* bytes that no collection can make room
    # for, so `allocate` fails it without the emergency collection (#58: a
    # request for 123 GB paid a full `release_warm` collection, scanning the
    # whole heap, every time before its `OutOfMemoryError`, which a caller
    # can rescue and ask again). Each bound is one the mapping must fit and a
    # collection cannot move:
    #
    # - what a large header records (`alloc_large` refuses it before any
    #   `mmap`): a size just under 2^48 rounds up to it, so `allocate`'s own
    #   check on the request does not catch it;
    # - a finite `RLIMIT_AS`: a collection returns address space, but the
    #   mapping alone, *rounded* plus its header page at least, is larger
    #   than the limit;
    # - RAM plus swap under the default heuristic overcommit
    #   (`vm.overcommit_memory = 0`): the kernel refuses one writable private
    #   mapping larger than that whatever is free (`__vm_enough_memory`;
    #   older kernels compare with an estimate of free memory, which is no
    #   larger).
    #   Not under strict overcommit (2), whose commit limit a collection
    #   frees room under and which `overcommit_ratio` can set above RAM plus
    #   swap, nor under "always" (1), which refuses for address space only.
    #
    # Failure path only: a `getrlimit`, a `/proc` read and a `sysinfo` per
    # refused mapping, none of which allocates.
    private def large_mapping_hopeless?(rounded : UInt64) : Bool
      return true if rounded >= BlockHeader::LARGE_SIZE_LIMIT
      {% if flag?(:linux) %}
        return true if rounded >= address_space_limit
        return true if Platform.overcommit_mode == '0'.ord && rounded > Platform.ram_and_swap_bytes
      {% end %}
      false
    end

    # Address space of *extent* bytes for a large chunk, its first *mapped*
    # usable (`Gcry.os_reserve`). Null when the system refuses; the caller
    # maps without room instead.
    private def reserve_large_mapping(extent : UInt64, mapped : UInt64) : Void*
      at = Gcry.os_reserve_placed(extent, mapped)
      if Gcry.mmap_failed?(at)
        @large_reserve_failures &+= 1
        return Pointer(Void).null
      end
      # The advice `map_chunk` gives the mapped part, over the whole of it,
      # so the pages `grow_large` commits keep it and join that mapping
      # instead of starting one of their own.
      {% if flag?(:linux) %}
        LibC.madvise(at, LibC::SizeT.new(extent),
          @hugepages ? Platform::MADV_HUGEPAGE : Platform::MADV_NOHUGEPAGE)
      {% end %}
      at
    end

    # Gives back the room reserved past *chunk* that it never grew into, when
    # its block dies (`link_free_large`) or the heap goes (`destroy`). From
    # then on the chunk is as long as it is mapped, so every path that trims,
    # recycles, guards, quarantines or unmaps a cached chunk releases exactly
    # `mapped_bytes`, as it did before reservations existed. On Windows the
    # room cannot go back on its own; it goes with the chunk's release, which
    # releases a reservation whole.
    protected def release_large_reservation(chunk : ChunkHeader*) : Nil
      extent = large_grow_extent(chunk)
      return if extent == 0_u64
      mapped = chunk.value.mapped_bytes
      if extent > mapped
        Gcry.os_release_reserved(Pointer(Void).new(chunk.address &+ mapped), extent &- mapped)
        @large_reserved_bytes = sat_sub(@large_reserved_bytes, extent &- mapped)
      end
      ChunkHeader.clear_grow_extent(chunk)
    end

    # Grow the large block at *user*, which `realloc` owns, from *old_size*
    # to *new_size* where it stands: into the rest of its last page, or into
    # the room reserved past its mapping, committed now. True when it grew;
    # false, with the block as it was, when it cannot, and the caller copies.
    #
    # This is what `realloc` growth costs without moving anything: no copy,
    # no fault of fresh pages for the copy to land in, no old block left for
    # the next sweep, and the pointer the caller still holds is the result.
    # Revcomp's buffers double from 32 KiB to 126 MiB three times, and each
    # step mapped, faulted and copied a fresh chunk
    # (`bench/log/linux/2026-10-04-revcomp-large-realloc/`).
    #
    # Concurrency. The chunk's base, its index slot and its list link do not
    # change, only its extent and the block's size. The growth commits the
    # pages first, then publishes the extent under `@index_lock`, where
    # `map_chunk` publishes a chunk (`publish_large_growth`), then the size;
    # all under `@alloc_lock`, which the after-world sweep holds when it
    # rewrites a large header. A stopped world can find this thread anywhere
    # in between: every reader bounds the size by the extent
    # (`block_payload`), and until `realloc` returns nothing points into the
    # new bytes, so either answer is right for them. Not on a thread the stop
    # does not suspend, nor with the world stopped or a write barrier or an
    # incremental mark running (as `move_large_contents`): a mark would then
    # run beside the growth, or miss writes to pages the barrier never saw.
    private def grow_large(chunk : ChunkHeader*, header : BlockHeader*, user : Void*,
                           old_size : UInt64, new_size : UInt64, atomic : Bool) : Bool
      return false unless @barrier_backend.none?
      return false if @incremental_marking || @world_stopped
      return false if new_size >= BlockHeader::LARGE_SIZE_LIMIT
      thread = Thread.current?
      return false if thread.nil? || stw_signal_exempt?(thread)
      data = ChunkHeader.large_data_offset.to_u64
      need = align_up(data &+ new_size, Platform.host_page_size)
      # Neither moves under the owner: only it grows the block, and the room
      # goes back only when the block is dead.
      old_mapped = chunk.value.mapped_bytes
      return false if need > old_mapped && need > large_grow_extent(chunk)
      # The bytes past the block that its mapping already held may be a
      # previous object's (a cached chunk) or a shrink's (atomic blocks keep
      # what a shrink cut off). Fresh pages read zeroes. Atomic growth is
      # not cleared, as `realloc` into a fresh block does not clear it.
      unless atomic
        stale = old_mapped &- data
        stale = new_size if new_size < stale
        (user.as(UInt8*) + old_size).clear(stale &- old_size) if stale > old_size
      end
      with_alloc_lock do
        if need > old_mapped
          grown = need &- old_mapped
          return false unless Gcry.os_commit(Pointer(Void).new(chunk.address &+ old_mapped), grown)
          publish_large_growth(chunk, old_mapped, need)
          heap_size_add(grown)
          @large_mapped_bytes &+= grown
          @large_reserved_bytes = sat_sub(@large_reserved_bytes, grown)
          # Fresh pages, as a fresh mapping's: they spend the recycling
          # budget (`map_chunk`) and count toward what a major may keep.
          large_budget_sub(grown)
          large_since_add(grown)
          CrystalTrace.heap_resize(self, heap_size)
          if hook = @heap_resize_hook
            hook.call(heap_size)
          end
        end
        BlockHeader.grow_large_size(header, new_size)
        trace_large_grow(chunk, old_mapped, new_size) if @trace_large
      end
      note_grow_bytes(new_size &- old_size)
      @realloc_in_place_grows &+= 1
      @realloc_in_place_bytes &+= old_size
      true
    end

    # Publish a large chunk's new extent, *new_mapped* bytes from its base,
    # its pages already committed: the same `@index_lock` section and the
    # same readers as `map_chunk`'s `index_insert` and `note_mapped`. The
    # index stays sorted, since the base does not move and the room is this
    # chunk's own address space. The extent first: an entry or a bound for an
    # address past it is a miss until it lands, which nothing can ask about
    # before `realloc` returns.
    private def publish_large_growth(chunk : ChunkHeader*, old_mapped : UInt64, new_mapped : UInt64) : Nil
      note_index_lock_section
      StwWatchdog.note_index_lock_wait(chunk.address)
      @index_lock.sync do
        invalidate_chunk_cache
        Atomic::Ops.store(pointerof(chunk.value.@mapped_bytes), new_mapped, :release, true)
        radix_grow(chunk, old_mapped)
        finish = chunk.address &+ new_mapped
        @heap_max = finish if finish > @heap_max
        @heap_span_hi = finish if finish > @heap_span_hi
      end
      StwWatchdog.note_index_lock_done
    end

    # `note_alloc_bytes` for bytes a block grew by: no new object.
    private def note_grow_bytes(bytes : UInt64) : Nil
      if counters_atomic?
        @total_bytes.add(bytes)
        @bytes_since_gc.add(bytes)
      else
        @total_bytes.lazy_set(@total_bytes.lazy_get &+ bytes)
        @bytes_since_gc.lazy_set(@bytes_since_gc.lazy_get &+ bytes)
      end
    end

    # Grow a large block by handing the old block's pages to the new one
    # instead of copying them (Linux `mremap`, `Platform.move_pages`). True
    # when `fresh` holds the old contents; false when nothing moved and the
    # caller copies.
    #
    # Crystal grows every `Array`, `IO::Memory` and `String::Builder` through
    # `realloc`, and a copy into a fresh mapping faults in every page it
    # writes: JsonParseSerializable grows its 800 000-element array 29 times
    # (×1.25 a step, 105 MiB of fresh large mappings, 27k of the run's 36k
    # minor faults), JsonGenerate doubles a 256 MiB `IO::Memory`. A move costs
    # no copy and no fault, and the old pages leave the resident set at once
    # instead of at the next sweep.
    #
    # Both chunks stay whole. `fresh` is a registered large chunk before
    # anything moves; the old chunk keeps its header page and its data range
    # stays mapped, reading zeroes afterwards. A collection finds the contents
    # in the old block or in `fresh`, both rooted by the caller (`add_root`
    # and its frame); the instant between, the stop signal is blocked
    # (`Platform.move_pages`). Not on a thread the stop does not signal (the
    # Monitor, the idle collector, a thread not yet on Crystal's list): the
    # world could stop around it with the contents in neither block.
    #
    # What a reader of the old block sees changes: zeroes past its first
    # page, where the copy leaves the old bytes until the sweep. Boehm leaves
    # them as well (its `GC_realloc` frees the old block without clearing it),
    # and Crystal's stdlib reads them: `IO::Memory#write` of its own
    # `to_slice` grows the buffer and then copies from the slice, which is the
    # old block. A 300 KiB self-copy got 303 152 of its 307 200 bytes wrong
    # moving, none copying or under Boehm
    # (`process_spec/regression/30_realloc_old_block_readable_spec.cr`), which
    # is why the move is opt-in.
    #
    # The first page holds the old chunk's header, so its share of the data is
    # copied; the bytes past the old size in the moved pages are zeroed, as a
    # fresh mapping's would be.
    private def move_large_contents(old_chunk : ChunkHeader*, old_user : Void*, fresh : Void*,
                                    old_size : UInt64) : Bool
      {% if flag?(:linux) %}
        return false unless @realloc_move && ChunkHeader.large?(old_chunk)
        # A page barrier (nursery, incremental mark) tracks writes per page:
        # under `mprotect` a moved page would carry its protection into the
        # new block, and a block handed out during an incremental cycle is
        # black, so its contents must arrive through the barrier. The same
        # holds for a `realloc` inside a stopped world — the collector's own,
        # or a thread the stop exempts — where the mark may yet scan the old
        # block and never scans the new one: the copy leaves the old contents
        # there to be found, a move would not.
        return false unless @barrier_backend.none?
        return false if @incremental_marking || @world_stopped
        page = Platform.host_page_size
        old_mapped = old_chunk.value.mapped_bytes
        return false if old_mapped < page &+ REALLOC_MOVE_MIN
        new_chunk = chunk_for_owned(fresh)
        return false unless new_chunk && ChunkHeader.large?(new_chunk)
        off = old_user.address &- old_chunk.address
        return false unless off < page && fresh.address &- new_chunk.address == off
        new_mapped = new_chunk.value.mapped_bytes
        return false if new_mapped < old_mapped
        thread = Thread.current?
        return false if thread.nil? || stw_signal_exempt?(thread)
        return false unless Platform.page_moves?

        len = old_mapped &- page
        src = old_chunk.address &+ page
        return false unless Platform.move_pages(src, len, new_chunk.address &+ page, new_mapped &- page, @hugepages)
        head = page &- off
        head = old_size if old_size < head
        fresh.as(UInt8*).copy_from(old_user.as(UInt8*), head)
        tail = off &+ old_size
        (new_chunk.as(UInt8*) + tail).clear(old_mapped &- tail) if old_mapped > tail
        ChunkHeader.set_moved(old_chunk)
        @realloc_moves &+= 1
        @realloc_moved_bytes &+= len
        true
      {% else %}
        false
      {% end %}
    end

    def free(pointer : Void*) : Nil
      return if pointer.null?
      raise ArgumentError.new("pointer is not a gcry allocation") unless free_owned?(pointer)
    end

    # What an explicit free did, for callers that must not raise: `GC.free` is
    # zlib's and GMP's C allocator callback, and an exception unwinding through
    # their frames is undefined behaviour.
    enum FreeResult
      # Released, or null (a no-op, as C's `free(NULL)`).
      Freed
      # Not a block this heap hands out: foreign, interior, or a block whose
      # chunk has already been released.
      Unowned
      # A block of a live chunk that is already free — a double free, or a
      # stale pointer to a block the sweep reclaimed.
      NotAllocated
      # The chunk header names no size class: corrupted collector metadata.
      BadSizeClass
    end

    # `free`, answering false instead of raising when `pointer` is not a gcry
    # allocation — the `GC.free` counterpart of `realloc_owned`. Still raises on
    # a double free and on a corrupted chunk; `free_result` never raises.
    def free_owned?(pointer : Void*) : Bool
      case free_result(pointer)
      in .freed?          then true
      in .unowned?        then false
      in .not_allocated?  then raise ArgumentError.new("double free")
      in .bad_size_class? then raise ArgumentError.new("bad size class on chunk")
      end
    end

    def free_result(pointer : Void*) : FreeResult
      return FreeResult::Freed if pointer.null?
      header = BlockHeader.from_user(pointer)
      # One lookup for the whole call. It used to be three — inside
      # `owns_user_pointer?`, again here, and a third in each arm below — and
      # `chunk_containing` takes `@index_lock` with the world running, which
      # cost +13% on `free` (measured against 287404d). See
      # `owns_user_pointer_in?` and `chunk_for_owned`.
      chunk = chunk_for_owned(pointer)
      return FreeResult::Unowned unless chunk
      return FreeResult::Unowned unless owns_user_pointer_in?(pointer, header, chunk)
      large = ChunkHeader.large?(chunk)
      # A large object's header sits behind the object in both builds; under
      # headerless `from_user` is the object itself, and reading its first
      # bytes as flags called live objects free and double frees allocated.
      header = ChunkHeader.large_header(chunk) if large
      # `BlockHeader.free?` is stale on a bitmap chunk for every block the
      # streaming sweep reclaimed, so occupancy is the chunk's to answer.
      return FreeResult::NotAllocated unless block_allocated?(chunk, header)
      if large
        # `header` is already the large header (resolved above), and its size
        # is the size actually requested rather than the mapping extent.
        payload = ChunkHeader.large_payload(chunk)

        bytes_since_gc_sub(payload)
        note_explicit_free(payload)
        live_objects_dec
        @finalizers.notice_reclaim(pointer, payload)
        @large_cached_by_free &+= 1
        # Marked for the in-place exact-size take recycling reserves to the
        # program's own frees (`alloc_large`).
        with_alloc_lock do
          ChunkHeader.set_freed(chunk, true)
          cache_large_chunk(chunk, header)
        end
        if @large_recycle
          keep = large_recycle_keep
          trim_large_cache(keep, cap: UInt64::MAX) if @large_free_bytes > keep
        elsif @large_free_bytes > @large_cache_retain &+ LARGE_FREE_TRIM_SLACK
          trim_large_cache
        end
        Invariant.after_free(self, pointer)
        Trace.after_free(pointer)
        return FreeResult::Freed
      end

      class_index = chunk.value.size_class.to_i32
      return FreeResult::BadSizeClass if class_index < 0 || class_index >= SIZE_CLASS_COUNT
      payload = SizeClasses.payload(class_index)

      @finalizers.notice_reclaim(pointer, payload.to_u64)

      # Per *chunk*, not on the heap-wide flag. A nursery chunk keeps the
      # freelist representation — `bitmap_alloc_chunk?` excludes it, because
      # `alloc_nursery` still allocates from `@nursery_freelists` and `occ` is
      # not maintained there. Taking the bitmap arm for one cleared bits in a
      # bitmap nothing reads and never linked the block onto the nursery
      # freelist, so it was lost for the life of the chunk while
      # `free_bytes_add` still counted it as available: measured, 2000 blocks
      # freed and reallocated grew the heap by a whole 128 KiB chunk while
      # reporting 208 896 bytes free.
      if bitmap_alloc_chunk?(chunk)
        # Clear the `occ` bit and mark the header FREE. No freelist link: the
        # block becomes available the moment its bit is clear, and the pool
        # cursor finds it from `~occ` without a chase through free memory.
        #
        # Asked again under the lock, and asked exactly: a set `occ` bit may
        # be a cursor's claim on a block it has not handed out (`bitmap_alloc.cr`,
        # "Occupancy is claimed a word at a time"), and freeing that — a double
        # or stale free landing on a claimed word — would clear the bit under
        # the cursor, which then hands the block out unoccupied, to be handed
        # out a second time once the cursor moves on. It is refused like the
        # double free the check above refuses. The lock is the one the
        # allocator takes for this chunk (a bitmap chunk is never a nursery
        # chunk, whatever a stale header says), so the chunk's cursor cannot
        # change hands while `block_allocated_exact?` reads it.
        freed = false
        with_freelist_lock(class_index, false) do
          if block_allocated_exact?(chunk, header)
            # `push_size_class_free` poisons on the freelist path and this path
            # does not go through it, so the knob would be armed and inert.
            poison_payload(pointer, payload.to_u64) if @poison_freed
            BlockHeader.set_free(header, Pointer(Void).null)
            bitmap_free_block(chunk, header)
            freed = true
          end
        end
        return FreeResult::NotAllocated unless freed
        free_bytes_add(payload.to_u64)
        bytes_since_gc_sub(payload.to_u64)
        note_explicit_free(payload.to_u64)
        live_objects_dec
        Invariant.after_free(self, pointer)
        Trace.after_free(pointer)
        return FreeResult::Freed
      end

      # The list is the *chunk's*, not the block's: a block promoted by a minor
      # keeps living in its nursery chunk, and every rebuild and page-run
      # unlink (`rebuild_size_class_freelist`, `unlink_free_only_page_runs`)
      # files a nursery chunk's FREE blocks under the nursery list. Pushing a
      # promoted block onto the old list left it there when its chunk went
      # dormant or was unmapped — `nursery_tlab_smoke` then allocated from
      # unmapped memory — and a nursery rebuild could link it a second time.
      nursery = ChunkHeader.nursery?(chunk)
      if @tlab_enabled
        # TLAB free is per-thread; counters are Atomic (no @alloc_lock).
        tlab_free_small(pointer, class_index, payload, nursery)
        bytes_since_gc_sub(payload.to_u64)
        note_explicit_free(payload.to_u64)
        live_objects_dec
      else
        # Non-TLAB: per-size-class freelist lock; counters are Atomic.
        with_freelist_lock(class_index, nursery) do
          push_size_class_free(class_index, nursery, header, pointer, payload)
        end
        free_bytes_add(payload.to_u64)
        bytes_since_gc_sub(payload.to_u64)
        note_explicit_free(payload.to_u64)
        live_objects_dec
      end
      Invariant.after_free(self, pointer)
      Trace.after_free(pointer)
      FreeResult::Freed
    end

    def is_heap_ptr(pointer : Void*) : Bool
      return false if pointer.null?
      !chunk_containing(pointer.address).nil?
    end

    # Address in the historic mmap span even if the chunk was already
    # index-removed / munmapped and @heap_min/@heap_max were tightened.
    # Used to refuse LibC.realloc/free fallback (glibc "invalid pointer").
    def in_heap_span?(pointer : Void*) : Bool
      return false if pointer.null? || @heap_span_hi == 0 || @heap_span_lo == UInt64::MAX
      addr = pointer.address
      addr >= @heap_span_lo && addr < @heap_span_hi
    end

    def self.round_size(size : UInt64) : UInt64
      SizeClasses.round(size)
    end

    def self.size_class_index(payload : UInt32) : Int32
      SizeClasses.index_of(payload)
    end

    # One emergency collection, run with **no allocator lock held**.
    #
    # `map_chunk` returns null when `mmap` refuses, and a collection may well
    # free the mappings that would let a retry succeed — but it can only run
    # from a caller that has already released its freelist / alloc lock, which
    # is why this is a step at the entry points and not a branch inside
    # `map_chunk`. Returns whether a retry is worth making at all.
    #
    # **Not reentrant, and the guard is its own flag rather than `@collecting`.**
    # A collection can allocate — the audits and reports do — and at the edge
    # of the address space those allocations fail too. Guarded only by `@collecting`, which is not set for
    # the whole of `collect`, the second failure asks for a third collection
    # and the process dies of stack overflow inside `run_collection` (measured,
    # 3 of 3). One emergency collection at a time, process-wide: a thread that
    # finds the flag taken raises instead, which is the honest answer when
    # another thread is already reclaiming everything there is to reclaim.
    private def retry_after_emergency_collect? : Bool
      return false if @destroyed || @collecting || !@enabled || @tlab_enabled
      return false unless @emergency_collecting.compare_and_set(0, 1)[1]
      begin
        @emergency_collects &+= 1
        collect(scan_stack: true, release_warm: true)
      ensure
        @emergency_collecting.set(0)
      end
      true
    end

    @emergency_collecting = Atomic(Int32).new(0)

    # **Raising out of the allocator allocates**, and that is a loop.
    #
    # `raise ex` fills in `ex.callstack ||= Exception::CallStack.new`, a
    # `CallStack` is an `Array`, and an `Array` is an allocation — asked for at
    # the one moment allocation is failing. It recurses: measured **174** frames
    # of `raise → CallStack#unwind → Array → allocate → alloc_old_small → raise`
    # before the stack overflowed, three runs of three, which is how an
    # out-of-memory process died instead of reporting that it was out of memory.
    #
    # So the first raise is the normal one, with a true backtrace, and any raise
    # nested inside it uses this instance — built at boot with its callstack
    # already set, so `raise` finds nothing left to allocate. Its backtrace is
    # the boot stack and says so.
    @oom_error : OutOfMemoryError = begin
      e = OutOfMemoryError.new(
        {% if flag?(:win32) %}
          "out of memory (nested raise; backtrace unavailable)"
        {% else %}
          "out of memory (nested raise; this backtrace is gcry's boot stack, not the allocation site)"
        {% end %}
      )
      {% if flag?(:win32) %}
        # DbgHelp initialisation needs Fiber.current, unavailable during GC.init.
        # An empty prebuilt trace still prevents allocation on the nested-OOM path.
        e.callstack = Exception::CallStack.new([] of Void*)
      {% else %}
        e.callstack = Exception::CallStack.new
      {% end %}
      e
    end
    # Research only — `GCRY_OOM_EAGER_MESSAGE=1`: the red arm of
    # `make oom-no-hang`'s exhausted arm. See `oom_refill!`.
    property oom_eager_message : Bool = false

    # The size-class refill failure. The research arm keeps the exact
    # interpolation every call site used before 2026-09-24, built here, before
    # `oom!` is entered — which is the defect it restores.
    private def oom_refill!(payload : UInt32) : NoReturn
      if @oom_eager_message
        oom!("failed to refill size class #{payload}")
      else
        oom!("failed to refill size class", payload.to_u64)
      end
    end

    # *message* must be a literal and *number* is appended inside: an
    # interpolated argument is built by the *caller*, before `oom!` knows a
    # report is under way, and a message that cannot be allocated then asks
    # the allocator again, fails again and builds the message again. Measured
    # 2026-09-24: three Parallel fibers exhausting a 1.5 GB address space —
    # `alloc_old_small → oom!("… #{payload}") → String::Builder → malloc(80) →
    # alloc_old_small → …` until the stack overflowed.
    #
    # Depth is per thread (`@@oom_depth`). At 0 this is the report proper,
    # with its own message and a true backtrace; its allocations come from
    # the reserve (`oom_reserve.cr`). At 1 one of those failed anyway and the
    # prebuilt `@oom_error` goes instead. At 2 even that raise could not
    # allocate its unwind record, and nothing that raises is left.
    private def oom!(message : String, number : UInt64? = nil) : NoReturn
      depth = @@oom_depth
      oom_abort if depth >= 2
      unless @oom_seen
        @oom_seen = true
        @fast_path = false if @oom_test_exhausted
      end
      @@oom_depth = depth + 1
      begin
        raise OutOfMemoryError.new(number ? "#{message} #{number}" : message) if depth == 0
        raise @oom_error
      ensure
        @@oom_depth = depth
      end
    end

    # How many times an allocation failure asked for a collection and retried.
    # Non-zero means the process has been to the edge of its address space,
    # which is worth knowing before reading anything else in `/gc-stats`.
    getter emergency_collects : UInt64 = 0_u64

    # `alloc_large` plus its byte accounting, under `@alloc_lock`. A separate
    # method only so the entry point can call it twice — once, then again after
    # an emergency collection — without repeating the block.
    # The large block being handed out right now, rooted by the collector; see
    # `alloc_large`. One slot suffices: large allocation is under `@alloc_lock`.
    @large_alloc_in_flight = Pointer(Void).null

    private def alloc_large_counted(rounded : UInt64, flags : UInt32, recycle : Bool, clear : Bool,
                                    reserve : Bool) : {Void*, UInt64}
      with_alloc_lock do
        u, fc = alloc_large(rounded, flags, recycle, clear, reserve)
        # From here `u` is in the caller's registers or frame, which the scan
        # accepts; the collector's copy is no longer needed.
        @large_alloc_in_flight = Pointer(Void).null
        note_alloc_bytes(rounded) unless u.null?
        {u, fc}
      end
    end

    # A `memset` call for a 16-64 byte block costs more than the block; the
    # common classes get unrolled stores the optimiser can keep in registers.
    @[AlwaysInline]
    private def clear_block(user : Void*, rounded : UInt64) : Nil
      w = user.as(UInt64*)
      case rounded
      when 16_u64 then w[0] = 0_u64; w[1] = 0_u64
      when 32_u64 then w[0] = 0_u64; w[1] = 0_u64; w[2] = 0_u64; w[3] = 0_u64
      when 48_u64 then 6.times { |i| w[i] = 0_u64 }
      when 64_u64 then 8.times { |i| w[i] = 0_u64 }
      else             user.as(UInt8*).clear(rounded)
      end
    end

    # The hit path for a thread-owned bitmap cursor, through the largest
    # small size class. Ownership removes the class lock, and the word's
    # claim (`cursor_claim_word`) removes the per-block occupancy write: a
    # hand-out stores only to this thread's slot. Nursery/collection paths
    # still use allocate. Any other case returns null and the caller
    # takes `allocate`, which also recomputes `@fast_path` from the current
    # configuration on every slow call, so the first allocation after any
    # change goes the slow way and the flag is never stale.
    #
    # Accounting parity with the slow path: bytes are the class payload
    # rather than the 8-byte-aligned size, which brings a collection forward
    # by at most the per-class slack.
    @[AlwaysInline]
    private def fast_alloc(size : UInt64, atomic : Bool) : Void*
      return Pointer(Void).null unless @fast_path
      if @collecting || @incremental_marking || @lazy_sweep_pending
        @fast_miss_collecting &+= 1
        return Pointer(Void).null
      end
      if size > FAST_PATH_MAX
        @fast_miss_size &+= 1
        return Pointer(Void).null
      end
      set = cursor_set_hit
      if set.null? || set.value.no_hit_path != 0_u8
        @fast_miss_no_set &+= 1
        return Pointer(Void).null
      end
      payload, index = if size <= 2048_u64
                         i = ((size &+ 7) >> 3).to_i32
                         {@fit_payload[i], @fit_index[i].to_i32}
                       else
                         SizeClasses.fit_medium(size)
                       end
      s = CursorSet.slot(set, atomic ? index + SIZE_CLASS_COUNT : index)
      if s.value.free_mask == 0_u64 && s.value.chunk.null?
        # No chunk in hand: only the locked path takes one from the pool.
        @fast_miss_refill &+= 1
        return Pointer(Void).null
      end
      local = set.value.bytes_local &+ payload
      # Wrapped (a free subtracted ahead of a credit) reads as zero, as it does
      # for every reader (`bytes_since_gc_now`); with this set's uncredited
      # bytes added, a wrap this thread's own frees caused is already undone.
      # The clamp is asked second, and out of line: a clamped value is never
      # above the raw one, so the raw comparison alone keeps every allocation
      # under the threshold on the hit path. Inlined, the two comparisons
      # cost 64-byte allocation-only churn 1.7% (6.465 → 6.575 ns/alloc,
      # median of 12 interleaved runs); out of line, 6.455 → 6.460.
      debt = @bytes_since_gc.lazy_get &+ (local &- set.value.bytes_credited)
      if debt >= @gc_threshold && debt_at_threshold?(debt)
        @fast_miss_threshold &+= 1
        return Pointer(Void).null
      end
      # Mid-allocation from here: a stop-the-world that finds the sentinel
      # pins this set rather than retiring it, so the slot is re-read after
      # the store — a suspension between the check above and here may have
      # retired it. The fence keeps the compiler from hoisting the re-read.
      s.value.in_flight = CursorSet.sentinel
      Atomic::Ops.fence(LLVM::AtomicOrdering::SequentiallyConsistent, true)
      mask = s.value.free_mask
      if mask == 0_u64
        # The word is used up; the next word of the held chunk needs no lock.
        mask = cursor_advance_word(s, index)
        if mask == 0_u64
          s.value.in_flight = Pointer(Void).null
          @fast_miss_refill &+= 1
          return Pointer(Void).null
        end
      end
      bit = mask.trailing_zeros_count
      addr = s.value.word_base &+ bit.to_u64 &* @block_bytes[index]
      user = Pointer(Void).new(addr &+ BlockHeader::SIZE)
      # Rooted before it is handed out, and the compiler fence keeps the two
      # stores in that order for a stop that lands between them: the block is
      # then still in the mask, which the settle marks (`cursor_premark_claim`).
      s.value.in_flight = user
      Atomic::Ops.fence(LLVM::AtomicOrdering::SequentiallyConsistent, true)
      # The pop is the allocation: the block's `occ` bit has been set since
      # the claim. Until 2026-10-17 a `lock or` into `occ` followed here, 16%
      # of Binarytrees on Linux (`bitmap_alloc.cr`, "Occupancy is claimed a
      # word at a time").
      CursorSlot.store_mask(s, mask & (mask &- 1))
      set.value.bytes_local = local
      set.value.objects_local = set.value.objects_local &+ 1_u64
      if (pfw = @alloc_pfw) > 0
        Kernels.prefetch_write(Pointer(Void).new(addr &+ pfw))
      end
      header = Pointer(BlockHeader).new(addr)
      BlockHeader.set_used(header, payload, atomic ? BlockHeader::Flags::ATOMIC : 0_u32)
      # Re-read after the pop, not only at entry: a stop-the-world that began
      # an incremental cycle while this thread sat between the sentinel and
      # here pinned the set, and the cycle's finishing slice sweeps inside its
      # own stopped world and rescans dirty pages, not stacks. The settle
      # already marked the block (in the claim it marks, or as `in_flight`);
      # this keeps the promise the locked path makes per block, that every
      # block handed out while marking is black, without leaning on that.
      heap_set_mark_allocating(header) if @incremental_marking || @collecting
      clear_block(user, payload.to_u64) unless atomic
      s.value.in_flight = Pointer(Void).null
      user
    end

    # The hit path's threshold test for a raw *debt* already at or above the
    # threshold: true unless it is a wrapped counter, which reads as zero.
    @[NoInline]
    private def debt_at_threshold?(debt : UInt64) : Bool
      Heap.wrapped_as_zero(debt) >= @gc_threshold
    end

    FAST_PATH_MAX = 32768_u64

    # `@fast_path`, `@fit_index`, `@fit_payload`: `heap_hot.cr`.

    private def refresh_fast_path : Nil
      @fast_path = @bitmap_alloc && !@nursery_enabled && !@destroyed &&
                   !@clear_stack_enabled && @stress_every == 0 && !(@tight_grow && @tight_grow_gc) &&
                   !(@oom_test_exhausted && @oom_seen)
    end

    private def init_fast_path_tables : Nil
      i = 0
      while i <= 256
        _, index = SizeClasses.fit(i.to_u64 &* 8)
        @fit_index[i] = index.to_u8
        @fit_payload[i] = SizeClasses.payload(index)
        i += 1
      end
    end

    {% if flag?(:win32) && flag?(:gc_none) %}
      # Never freed: the process exits once the report is printed.
      @[NoInline]
      private def crash_report_alloc(size : UInt64, clear : Bool) : Void*
        ptr = LibC.malloc(size)
        LibC._exit(1) if ptr.null?
        ptr.as(UInt8*).clear(size) if clear
        ptr
      end
    {% end %}

    # *reserve*: a large block gets room past it to grow into
    # (`large_reserve_extent`); `realloc` asks for it when it grows a block.
    private def allocate(size : UInt64, atomic : Bool, clear : Bool, recycle : Bool = true,
                         reserve : Bool = false) : Void*
      {% if flag?(:win32) && flag?(:gc_none) %}
        # The thread whose fatal exception is being reported allocates from
        # the C heap (`Gcry::CrashGuard`): it may have faulted holding the lock
        # this path takes, and a report must not start a collection. Here and
        # not in `GC.malloc`, where the check stopped `GC.malloc` being inlined
        # into allocation sites; the hit path takes no lock.
        return crash_report_alloc(size, clear) if CrashGuard.reporting?
      {% end %}
      refresh_fast_path
      raise OutOfMemoryError.new("heap destroyed") if @destroyed
      # No mapping can hold it, and the rounding below (a word, the large
      # header, a page) would overflow: Boehm saturates such a request and
      # fails it, as this does. The bound is what a large header records
      # (2^48), not `Int64::MAX`: `alloc_large` refuses anything from there
      # on before any `mmap`, so failing it here also skips the automatic
      # collection below, which nothing it frees could help (#58). A literal
      # bound: `Platform.host_page_size` is a lazily initialised constant on
      # Linux, and reading it here put `__crystal_once` on the first
      # allocation, made in `GC.init` before `Crystal.init_runtime` sets up
      # `Crystal::Once`: every Linux process hung at start (CI, 2026-10-07).
      if size >= BlockHeader::LARGE_SIZE_LIMIT
        oom!("allocation too large:", size)
      end

      # Cooperative STW for signal-exempt threads (SYSMON): do not mutate the
      # heap while the collector holds the world stopped.
      wait_if_world_stopped_other_thread

      maybe_collect
      maybe_clear_stack_on_alloc

      rounded, class_index = SizeClasses.fit(size)
      flags = atomic ? BlockHeader::Flags::ATOMIC : 0_u32

      # Skip memset when memory is still MAP_ANONYMOUS-zeroed (fresh chunk /
      # fresh large mmap). Freelist reuse / large-cache hits still clear.
      # Freelist allocation returns its cleanliness while holding the class
      # lock: a peer may refill the class before this caller clears its block.
      user = Pointer(Void).null
      needs_clear = clear
      clear_bytes = rounded
      if class_index < 0
        user, dirty = alloc_large_counted(rounded, flags, recycle, clear, reserve)
        if user.null?
          # `map_chunk` returned null rather than raising under `@alloc_lock`;
          # the lock is gone by now, so the collection and the error both
          # belong here. No collection for a mapping none could make room for
          # (`large_mapping_hopeless?`).
          oom!("mmap failed") if large_mapping_hopeless?(rounded) || !retry_after_emergency_collect?
          user, dirty = alloc_large_counted(rounded, flags, recycle, clear, reserve)
          oom!("mmap failed") if user.null?
        end
        # Only the bytes a previous object wrote: past them a large chunk is
        # still the kernel's zero pages (`alloc_large`).
        needs_clear = clear && dirty != 0_u64
        clear_bytes = dirty
      elsif @nursery_enabled
        user, clean = if @tlab_enabled && !@world_stopped
                        # A thread-local list can contain recycled blocks even
                        # when another thread has a fresh global freelist.
                        {tlab_alloc_small(rounded.to_u32, flags | BlockHeader::Flags::NURSERY, class_index, true, rounded), false}
                      else
                        alloc_nursery(rounded.to_u32, flags | BlockHeader::Flags::NURSERY, class_index, rounded)
                      end
        needs_clear = clear && !clean
      else
        # TLAB is a freelist mechanism; bitmap allocation must maintain occ.
        #
        # Not while the world is stopped: whoever allocates then — the
        # collector, or a thread the stop missed in its birth window — would
        # refill a TLAB the flush had just emptied, the sweep's rebuild would
        # link the same blocks back onto the class list, and the next flush
        # would splice that list into a cycle `scrub_freelists` walks forever.
        # `tlab_alloc_small` checks again for a thread already inside it.
        user, clean = if @tlab_enabled && !@bitmap_alloc && !@world_stopped
                        {tlab_alloc_small(rounded.to_u32, flags, class_index, false, rounded), false}
                      else
                        alloc_old_small(rounded.to_u32, flags, class_index, rounded)
                      end
        needs_clear = clear && !clean
      end
      # Fresh mappings since the last major spend the recycling budget; the
      # cache gives back what they spent (`large_recycle_keep`). A relaxed
      # load: this runs on every allocation, and a plain `mov`/`ldr` is what
      # the field cost before it was atomic (an ordered load is `ldar` on
      # arm64). A stale budget only moves the trim by one allocation.
      if @large_recycle && @large_free_bytes > @large_recycle_budget.get(:relaxed) && !@collecting && !@world_stopped
        keep = large_recycle_keep
        trim_large_cache(keep, cap: UInt64::MAX) if @large_free_bytes > keep
      end

      clear_block(user, clear_bytes) if needs_clear
      user
    end

    # Atomic counters are *implied* by the bitmap allocator, expressed here as a
    # read rather than as an assignment in `initialize`.
    #
    # Two attempts to set the flag there both failed, and both only under
    # `-Dgc_none`: an ivar write before the declared default makes Crystal infer
    # `Bool | Nil` and breaks `@@default_heap ||= Heap.new`, and the property
    # setter trips "self was used before initializing @freelists". Neither is
    # visible to `crystal spec`, which runs under Boehm and never reaches that
    # line — the same blind spot that hid the radix boot crash.
    #
    # Why it is implied at all: the streaming sweep settles a whole chunk's
    # reclaim with one `live_objects_sub(freed)` over a bitmap other threads are
    # allocating into. The default non-atomic get/set is chosen deliberately to
    # keep a LOCK off the EC1 alloc path, and a lost update there costs one
    # object when the header arm decrements per block — but the entire batch
    # here.
    @[AlwaysInline]
    private def counters_atomic? : Bool
      # The bitmap sweep settles a chunk with one batched subtraction, which
      # needs atomics against other mutators — not against itself: with one
      # mutator the sweep runs on that thread.
      (@heap_counters_atomic || @bitmap_alloc) && !@debug_plain_counters
    end

    # Parallel: Atomic RMW. EC1: plain get/set (no LOCK on the alloc hot path).
    private def note_alloc_bytes(rounded : UInt64) : Nil
      if counters_atomic?
        @total_bytes.add(rounded)
        @bytes_since_gc.add(rounded)
        @live_objects.add(1_u64)
      else
        # `lazy_*`: plain loads and stores. `set` is an `xchg`, locked whether
        # asked or not, which is why this branch never used to be cheaper.
        @total_bytes.lazy_set(@total_bytes.lazy_get &+ rounded)
        @bytes_since_gc.lazy_set(@bytes_since_gc.lazy_get &+ rounded)
        @live_objects.lazy_set(@live_objects.lazy_get &+ 1_u64)
      end
    end

    private def free_bytes_sub(n : UInt64) : Nil
      if counters_atomic?
        loop do
          cur = @free_bytes.get
          nxt = cur >= n ? cur - n : 0_u64
          break if @free_bytes.compare_and_set(cur, nxt)[1]
        end
      else
        cur = @free_bytes.lazy_get
        @free_bytes.lazy_set(cur >= n ? cur - n : 0_u64)
      end
    end

    # Never saturates, for the reason `live_objects_sub` gives: an allocation
    # on the hit path reaches `@bytes_since_gc` only when its cursor set is
    # credited, and a free subtracts at once. Saturating at zero dropped the
    # bytes freed ahead of their credit from the subtraction but not from the
    # credit, so the counter stood that much above what was allocated and
    # held, and the next collection came that much early: one thread
    # allocating and freeing 819 200 bytes of 64-byte blocks right after a
    # reset left it at 246 272 instead of 0, 3 of 3 runs
    # (process_spec/regression/72); eight threads left 1.47 to 1.70 MB.
    #
    # Unlike `@live_objects`, this counter is reset at every major, so a free
    # of a block allocated before the reset also takes it below zero, and it
    # stays there until as many bytes are allocated again — the counter is
    # net allocation since the collection. It always was while above zero:
    # a free was never told apart by the age of its block. Readers see a
    # wrapped value as zero (`bytes_since_gc_now`).
    private def bytes_since_gc_sub(n : UInt64) : Nil
      if counters_atomic?
        @bytes_since_gc.sub(n)
      else
        @bytes_since_gc.set(@bytes_since_gc.get &- n)
      end
    end

    # Only a stopped world permits the collector's non-atomic updates.
    # @collecting remains true through lazy sweep and post-STW flush, while
    # mutators debit these same counters. Bitmap heaps imply atomicity even
    # when the explicit heap_counters_atomic setting is false.
    private def live_objects_dec : Nil
      live_objects_sub(1_u64)
    end

    # Never saturates. An allocation on the hit path reaches `@live_objects`
    # only when its cursor set is credited (a refill, a stop, a reader), and a
    # free subtracts at once, so the counter can stand below the blocks that
    # are live — below the very decrement being applied — and is right again
    # once the credit lands. Saturating at zero dropped that decrement for
    # good instead, and the counter stayed that many above the walk. The
    # credit taken first when the counter read below `n` covered one thread,
    # not two: both read 1, both skipped it, and the second subtraction found
    # 0. `make counter-loss` measured the counter 3 to 7 above the walk after
    # six rounds of 40 threads freeing a quarter of what they allocate,
    # exactly the number of subtractions that had saturated; 8 threads, each
    # freeing 51 200 blocks of a class of its own, lost 21 to 68 decrements on
    # 2 CPUs and 569 to 796 on 12, in 10 of 10 runs each
    # (process_spec/regression/68). A wrapped counter is transient, and the
    # public reader reads it as zero.
    private def live_objects_sub(n : UInt64) : Nil
      return if n == 0
      if @world_stopped || !counters_atomic?
        @live_objects.set(@live_objects.get &- n)
      else
        @live_objects.sub(n)
      end
    end

    private def free_bytes_add(n : UInt64) : Nil
      if @world_stopped || !counters_atomic?
        @free_bytes.set(@free_bytes.get &+ n)
      else
        @free_bytes.add(n)
      end
    end

    private def alloc_nursery(payload : UInt32, flags : UInt32, index : Int32, rounded : UInt64) : {Void*, Bool}
      user, clean = alloc_nursery_locked(payload, flags, index)
      if user.null?
        oom!("failed to refill nursery size class", payload.to_u64) unless retry_after_emergency_collect?
        user, clean = alloc_nursery_locked(payload, flags, index)
        oom!("failed to refill nursery size class", payload.to_u64) if user.null?
      end
      free_bytes_sub(payload.to_u64)
      @nursery_alloc_bytes.add(payload.to_u64)
      note_alloc_bytes(rounded)
      {user, clean}
    end

    private def alloc_nursery_locked(payload : UInt32, flags : UInt32, index : Int32) : {Void*, Bool}
      with_freelist_lock(index, true) do
        u = @nursery_freelists[index]

        if u.null?
          refill_size_class(index, payload, nursery: true)
          u = @nursery_freelists[index]
          return {Pointer(Void).null, false} if u.null?
        end

        if @blacklist_enabled
          taken = take_non_blacklisted(u, index, true)
          if taken.null?
            header = BlockHeader.from_user(u)
            @nursery_freelists[index] = header.value.next_free
          else
            u = taken
          end
        else
          header = BlockHeader.from_user(u)
          @nursery_freelists[index] = header.value.next_free
        end

        header = BlockHeader.from_user(u)
        BlockHeader.set_used(header, payload, flags)
        if @incremental_marking || @collecting
          heap_set_mark(header)
        end
        {u, @nursery_freelist_clean[index]}
      end
    end

    private def alloc_old_small(payload : UInt32, flags : UInt32, index : Int32, rounded : UInt64) : {Void*, Bool}
      # `&& !@bitmap_alloc`: the batched path builds and drains a freelist run,
      # so it would bypass `occ` entirely. The comment below used to claim
      # alloc_batch was "inert by construction" under the bitmap representation;
      # it is not — `bitmap_alloc=` forces `@tlab_enabled = false`, which *opens*
      # this gate rather than closing it.
      if @alloc_batch > 0 && !@tlab_enabled && !@bitmap_alloc
        return {alloc_old_small_batched(payload, flags, index, rounded), false}
      end

      # Tight-grow: never collect under the freelist lock (STW vs lock deadlock).
      # If both prefer+global are empty, GC once outside the lock, then refill.
      #
      # Freelist allocator only. A bitmap heap has no freelist, so `empty`
      # would be true at every locked allocation; what kept this from
      # collecting there was `small_free_bytes` reading about 0 on that layout
      # until 2026-10-14 (`bitmap_credit_capacity`). With the capacity counted
      # it reads what is free, and the check would fire a collection per
      # `min_bsg` allocated under `GCRY_TIGHT_GROW=1`, a knob calibrated on the
      # header allocator and never measured on this one.
      if @tight_grow && @tight_grow_gc && !@bitmap_alloc && !@collecting && @enabled && !@tlab_enabled
        empty = with_freelist_lock(index, false) do
          @prefer_freelists[index].null? && @freelists[index].null?
        end
        # Collect before grow only when the small heap is already sparse —
        # otherwise this becomes a thr-killing STW storm (seen: ~1k majors/30s).
        # Floor at the 8 MiB this was calibrated at (a quarter of the old
        # fixed 32 MiB); under the adaptive threshold a quarter can be 2 MiB,
        # which opened the collect-before-grow far more often (11 → 38 majors).
        min_bsg = @gc_threshold >> 2
        min_bsg = 8_388_608_u64 if min_bsg < 8_388_608_u64
        sm = small_mapped_bytes
        sf = small_free_bytes
        sparse = sm > 0 && sf * 100 >= sm * @tight_grow_gc_pct.to_u64
        if empty && sparse && bytes_since_gc_now >= min_bsg
          @tight_grow_collects &+= 1
          collect(scan_stack: true)
        end
      end

      user, clean = with_freelist_lock(index, false) do
        claimed = alloc_old_small_locked(payload, flags, index)
        {claimed, @freelist_clean[index]}
      end
      if user.null?
        # The freelist lock is gone by now, so both the collection and the
        # raise are legal here — neither was inside `map_chunk`.
        oom_refill!(payload) unless retry_after_emergency_collect?
        user, clean = with_freelist_lock(index, false) do
          claimed = alloc_old_small_locked(payload, flags, index)
          {claimed, @freelist_clean[index]}
        end
        oom_refill!(payload) if user.null?
      end
      # `user` is in this frame now, which the scan accepts, so the pool slot's
      # copy has done its job (see `@pool_in_flight`). Clearing it here rather
      # than inside the lock keeps the publish → hand-over span covered for the
      # whole of `alloc_old_small_locked`, including its refill.
      clear_bitmap_alloc_in_flight(index, flags, user) if @bitmap_alloc
      free_bytes_sub(payload.to_u64)
      note_alloc_bytes(rounded)
      {user, clean}
    end

    # Freelist lock held. Prefer-list first (tight_grow), then global, then map.
    private def alloc_old_small_locked(payload : UInt32, flags : UInt32, index : Int32) : Void*
      # Bitmap representation: the pool cursor replaces the freelist outright.
      # Not *beside* it — an `occ` bitmap maintained alongside a freelist is the
      # 2026-08-01 design that went to 54k->44k on /json. See bitmap_alloc.cr.
      #
      # tight_grow and prefer_freelists are freelist-shaped and unreachable from
      # here; alloc_batch is excluded explicitly at the entry point above,
      # because it is *not* inert by construction.
      # Old generation only. `alloc_nursery` keeps the freelist because nursery
      # chunks keep the header representation — see `sweep_small_blocks`.
      if @bitmap_alloc
        return bitmap_alloc_locked(index, payload, flags)
      end

      u = Pointer(Void).null
      prefer_hit = false
      if @tight_grow
        u = @prefer_freelists[index]
        prefer_hit = !u.null?
      end
      if u.null?
        u = @freelists[index]
        prefer_hit = false
      end

      if u.null?
        refill_size_class(index, payload, nursery: false)
        if @tight_grow
          u = @prefer_freelists[index]
          prefer_hit = !u.null?
        end
        if u.null?
          u = @freelists[index]
          prefer_hit = false
        end
        # Null, not a raise: the freelist lock is held here and `raise`
        # allocates. `alloc_old_small` turns this into an `OutOfMemoryError`
        # after the lock is gone.
        return Pointer(Void).null if u.null?
      end

      if @blacklist_enabled
        if @tight_grow
          fold_prefer_into_global(index)
          prefer_hit = false
          u = @freelists[index]
          if u.null?
            refill_size_class(index, payload, nursery: false)
            fold_prefer_into_global(index) if @tight_grow
            u = @freelists[index]
            return Pointer(Void).null if u.null?
          end
        end
        taken = take_non_blacklisted(u, index, false)
        if taken.null?
          header = BlockHeader.from_user(u)
          @freelists[index] = header.value.next_free
        else
          u = taken
        end
      else
        header = BlockHeader.from_user(u)
        nxt = header.value.next_free
        if prefer_hit
          @prefer_freelists[index] = nxt
          @tight_grow_prefer_allocs &+= 1
        else
          @freelists[index] = nxt
        end
      end

      header = BlockHeader.from_user(u)
      BlockHeader.set_used(header, payload, flags)
      heap_set_mark_allocating(header) if @incremental_marking || @collecting
      u
    end

    # Fill a block's payload with a pattern that is neither zero nor a pointer,
    # so that a use-after-free reads something no one can mistake for data and
    # dereferences to an address no one can mistake for a heap address. The
    # 2026-08-10 soak died on `0x7f1700000149` — a value plausible enough that
    # three sessions have argued about what it was. `0xdeadf2ee…` is not.
    #
    # Sound because the freelist link lives in the *header* (`next_free`), not in
    # the payload, so nothing the collector reads afterwards is in this range —
    # and because every path that gets here sets `@freelist_clean` false, so a
    # later `malloc(clear: true)` still zeroes what it hands out. That pairing is
    # the whole safety argument: `bench/poison_freed.cr` gates both halves.
    POISON_WORD = 0xDEADF2EEDEADF2EE_u64

    # Tagged poison (`GCRY_POISON_TAG=1`). Same job as `POISON_WORD` and one more:
    # the low 48 bits carry the address of the block that was freed, so a crash
    # that reads it can say *which* free wrote it instead of only that some free
    # did. `POISON_WORD` answers "use-after-free"; this answers "of what".
    #
    # Still non-canonical — bits 63:48 are `0xDEAD` and bit 47 of a user-space
    # address is 0 — so it faults exactly like the untagged word, with the same
    # `si_addr == 0` from #GP that made the register scan necessary in the first
    # place. And 48 bits is the whole of an x86_64 user address, so nothing about
    # the block is lost. `POISON_WORD >> 48` is `0xDEAD` too, which is why the
    # reader checks the exact word first and only then reads the tag.
    POISON_TAG       = 0xDEAD_u64 << 48
    POISON_TAG_MASK  = 0xFFFF_u64 << 48
    POISON_ADDR_MASK = (1_u64 << 48) - 1

    # Default **on**; `GCRY_STAGED_WAIT=0` opts out. See
    # `wait_for_staged_threads` and
    # `bench/log/linux/2026-08-17-thread-birth-window/FINDINGS.md`.
    property staged_wait : Bool = true

    # Collections that waited for a staged thread, and those that gave up.
    getter stw_staged_waits : UInt64 = 0_u64
    getter stw_staged_wait_timeouts : UInt64 = 0_u64

    # Spin, briefly, while a thread is known to exist and not be published.
    # Called from `stop_world` **before** `Thread.lock` — see the note there.
    STAGED_WAIT_SPINS = 2000

    # What the wait saw, for the collection that is about to run. Read after the
    # fact by the dying-type audit's precondition report
    # (src/gcry/thread_block_audit.cr), and recorded here because it cannot be
    # recovered later: this wait either drains a staged entry or drops it, so
    # `Platform.staged_count` is **zero by construction** by the time anything
    # downstream looks. The first version of that report asked it anyway and got
    # a zero it could not have got anything else from.
    getter staged_seen_at_stop : UInt64 = 0_u64
    getter staged_timed_out_at_stop : Bool = false

    # The ids themselves, not just how many. A dying `Thread` whose
    # `@system_handle` is one of these *is* the thread that was being born —
    # which is the difference between a coincidence in the same collection and
    # an identification. Recorded at wait entry because the timeout path drops
    # every entry before anything downstream could read them.
    STAGED_SNAPSHOT_SLOTS = 8

    @staged_ids_at_stop = uninitialized StaticArray(UInt64, STAGED_SNAPSHOT_SLOTS)
    getter staged_ids_at_stop_count : Int32 = 0

    def staged_id_at_stop?(id : UInt64) : Bool
      i = 0
      while i < @staged_ids_at_stop_count
        return true if @staged_ids_at_stop[i] == id
        i += 1
      end
      false
    end

    # Tried and rejected, recorded so it is not tried again: a second phase
    # that yielded the CPU to a staged thread once the spin budget ran out.
    # The reasoning was sound — a thread that has not published is usually
    # one that has not been scheduled, and `Intrinsics.pause` denies it the
    # only thing it needs — and the measurement said no. Eight runs of 400
    # collections each way, against 3 200 short-lived threads: 2 timeouts in
    # 3 191 waits with a 2 ms yield budget, 2 in 3 185 without, and every
    # time the yield phase engaged it timed out anyway. What actually moved
    # this number from 398-of-400 to 2-of-3 191 was the occupancy drift in
    # `Platform`'s staging table (src/gcry/platform/thread_staging.cr).
    private def wait_for_staged_threads : Nil
      @staged_seen_at_stop = Platform.staged_count.to_u64
      @staged_timed_out_at_stop = false
      @staged_ids_at_stop_count = 0
      Platform.each_staged do |id|
        next if @staged_ids_at_stop_count >= STAGED_SNAPSHOT_SLOTS
        @staged_ids_at_stop[@staged_ids_at_stop_count] = id
        @staged_ids_at_stop_count += 1
      end
      return if Platform.staged_count == 0
      @stw_staged_waits &+= 1
      spins = 0
      while Platform.staged_count > 0
        # Release whatever has published itself since the last look. Without
        # this the loop cannot ever succeed: staging entries were only dropped
        # by `stop_world`'s own walk, which runs *after* this wait, so the count
        # could not fall while the wait watched it. Measured before the fix —
        # 68 waits, 68 timeouts, every one — and the census gap closing anyway,
        # which made it look like the wait worked when what worked was the delay.
        drain_published_staged
        break if Platform.staged_count == 0
        if spins >= STAGED_WAIT_SPINS
          @stw_staged_wait_timeouts &+= 1
          @staged_timed_out_at_stop = true
          # Drop what did not answer. A thread that dies before publishing
          # leaves an entry nothing will ever release, and without this every
          # later collection would pay the full spin and time out again — a
          # permanent cost bought by a thread that no longer exists. Dropping
          # loses the record, which is the lesser harm and is counted.
          Platform.each_staged { |id| Platform.unstage_thread(id) }
          return
        end
        spins += 1
        Intrinsics.pause
      end
    end

    # A staged id that now appears in Crystal's list has published itself; the
    # ordinary path covers it from here. `Thread.unsafe_each` without the list
    # mutex on purpose — this runs *before* `Thread.lock`, and taking it here
    # would deadlock against the very push being waited for.
    private def drain_published_staged : Nil
      Platform.each_staged do |id|
        published = false
        Thread.unsafe_each do |thread|
          published = true if thread.to_unsafe.unsafe_as(UInt64) == id
        end
        Platform.unstage_thread(id) if published
      end
    end

    # `GCRY_THREAD_CENSUS=1`. See src/gcry/platform/linux_thread_census.cr.
    property thread_census : Bool = false

    # `GCRY_THREAD_CENSUS_NAMES=0` — the twin. Count the gap and do not walk
    # `/proc/self/task` for the names, which is what this census did until
    # 2026-09-19. It is the arm that says the names are what produced the
    # evidence: without it a gap is a number, and a gap of exactly one on
    # every aarch64 collection stayed an open question for a month because
    # nothing could say which thread it was.
    property thread_census_names : Bool = true

    # Collections where the OS reported more threads than Crystal's list
    # yielded, and the largest such difference. A gap is a thread running
    # through the stopped world.
    getter thread_census_checks : UInt64 = 0_u64
    getter thread_census_gaps : UInt64 = 0_u64
    getter thread_census_gap_max : Int32 = 0
    # Collections where /proc could not answer — counted, so "no gaps" can
    # never be the result of never having looked.
    getter thread_census_unanswered : UInt64 = 0_u64
    # Gaps gcry's own staging record accounted for.
    getter thread_census_staged_covered : UInt64 = 0_u64
    # Tasks the walk found wearing gcry's own helper name, summed over the
    # collections that had a gap. A mark helper is a raw pthread by
    # construction, so it is outside Crystal's list on every collection it is
    # alive for and the raw gap counts it as an unscanned mutator.
    getter thread_census_own : UInt64 = 0_u64
    # Collections whose gap is still unexplained once gcry's own threads are
    # taken out. **This** is the soundness number; `thread_census_gaps` is the
    # raw difference and has counted gcry's mark helpers since it was written.
    getter thread_census_unexplained : UInt64 = 0_u64
    # The largest unexplained gap, as `_gap_max` is for the raw one. A count
    # of collections cannot discriminate on a host that already has an
    # unlisted thread — `_unexplained` then increments on every collection
    # whether or not a gate planted anything, which is how the first version
    # of `make thread-census-names` came out red on aarch64 for a correct
    # reason it could not express. Magnitudes subtract; collection counts do
    # not.
    getter thread_census_unexplained_max : Int32 = 0
    # Gaps the walk could not name because `/proc/self/task` would not open.
    # The same rule `_unanswered` exists for, one level down: without it a
    # naming arm passes when the walk is dead, because "nothing was
    # attributed" and "nothing could be looked at" produce identical counts.
    # Measured while breaking this gate on purpose — the plant arm went green
    # with the walk stubbed out until this counter existed.
    getter thread_census_unwalked : UInt64 = 0_u64
    # Printing budget. A flat "first N gaps" cap is wrong on a host that gaps
    # on *every* collection: aarch64 has one thread outside Crystal's list
    # from the start, so the budget was spent on that before anything
    # interesting happened and a planted thread was never printed at all
    # (run `35449252433`, "the census did not name the planted raw pthread",
    # with the counters correct in the same run). A changed gap is news; a
    # repeat of the same one is noise.
    CENSUS_REPORT_LIMIT = 32
    @thread_census_reports : Int32 = 0
    # Locating is the expensive half — one `/proc/self/task/<tid>/syscall` read
    # per task plus a `/proc/self/maps` walk to name the pc — so it runs only
    # when the gap is a shape this process has not reported yet, a few times.
    # Naming a task said *that* an unlisted thread exists; this says where it
    # is sitting, which is the question a name leaves open.
    CENSUS_LOCATE_LIMIT = 4
    @thread_census_locates : Int32 = 0
    # Set by `census_threads` when this stop found a task it cannot account
    # for; `census_end_of_stop` looks at the tasks again before the resume.
    @thread_census_recheck = false
    @thread_census_rechecks : Int32 = 0
    # The **last** gap observed, and the last unexplained one, rather than the
    # largest. A gate that plants a thread and compares maxima across two
    # phases can be fooled by a transient: a thread that exists during the
    # baseline and is gone by the planted phase leaves both maxima at 1, and
    # the plant reads as having changed nothing. Seen once while break-testing
    # this gate, `did not widen the gap (1 -> 1)` on a tree whose only change
    # was in a reporting path. A last sample cannot be inflated by something
    # that has already gone.
    getter thread_census_gap_now : Int32 = 0
    getter thread_census_unexplained_now : Int32 = 0

    private def census_threads(listed : Int32) : Nil
      @thread_census_checks &+= 1
      os = Platform.os_thread_count
      unless os
        @thread_census_unanswered &+= 1
        return
      end
      gap = os - listed
      gap = 0 if gap < 0
      staged = Platform.staged_count
      # Updated on every check, including the ones with no gap: a host that
      # stops gapping has said something, and a reader that only sees the
      # maxima cannot tell that from a host that never did.
      shape_changed = gap != @thread_census_gap_now
      @thread_census_gap_now = gap
      if gap == 0
        @thread_census_unexplained_now = 0
        return
      end
      @thread_census_gaps &+= 1
      @thread_census_gap_max = gap if gap > @thread_census_gap_max
      # The first few unconditionally — so a short run says something even if
      # its gap never changes — and after that only when the shape changes,
      # bounded by `CENSUS_REPORT_LIMIT`. The walk itself keeps running: the
      # counters below are what a gate reads, and capping them would make a
      # long run look cleaner than a short one.
      report = (@thread_census_gaps <= 4 || shape_changed) &&
               @thread_census_reports < CENSUS_REPORT_LIMIT
      @thread_census_reports &+= 1 if report
      name_them = @thread_census_names
      locate = report && name_them && shape_changed &&
               @thread_census_locates < CENSUS_LOCATE_LIMIT
      @thread_census_locates &+= 1 if locate

      names = uninitialized UInt8[RawOut::LIMIT]
      nlen = 0
      nlen = RawOut.append(names.to_unsafe, nlen, "gcry: thread census — OS tasks:") if report && name_them
      own = 0
      walked = false
      if name_them
        walked = Platform.each_os_thread do |tid, comm, comm_len|
          if Platform.own_thread_comm?(comm, comm_len)
            own += 1
          end
          if report
            nlen = RawOut.append(names.to_unsafe, nlen, " ")
            nlen = RawOut.append_u64(names.to_unsafe, nlen, tid.to_u64)
            nlen = RawOut.append(names.to_unsafe, nlen, ":")
            nlen = RawOut.append_bytes(names.to_unsafe, nlen, comm, comm_len)
          end
          report_task_site(tid, comm, comm_len) if locate
        end
      end
      @thread_census_own &+= own.to_u64
      @thread_census_unwalked &+= 1 if name_them && !walked
      unexplained = gap - own
      unexplained = 0 if unexplained < 0
      @thread_census_unexplained &+= 1 if unexplained > 0
      @thread_census_unexplained_max = unexplained if unexplained > @thread_census_unexplained_max
      @thread_census_unexplained_now = unexplained
      @thread_census_recheck = unexplained > 0 && name_them
      # Against the **unexplained** gap, not the raw one. A gap made entirely
      # of gcry's own raw threads needs no staging record to be accounted
      # for, and measuring it against the raw gap made this line contradict
      # the one below it on `test (aarch64 native)`: "at least one is
      # unrecorded" printed directly above "1 is gcry's own, leaving 0
      # unexplained". The verdict a reader acts on has to be the corrected
      # one.
      @thread_census_staged_covered &+= 1 if unexplained > 0 && staged >= unexplained
      return unless report

      buf = uninitialized UInt8[512]
      len = 0
      len = RawOut.append(buf.to_unsafe, len, "gcry: thread census — the OS reports ")
      len = RawOut.append_u64(buf.to_unsafe, len, os.to_u64)
      len = RawOut.append(buf.to_unsafe, len, " thread(s) and Crystal's list yielded ")
      len = RawOut.append_u64(buf.to_unsafe, len, listed.to_u64)
      len = RawOut.append(buf.to_unsafe, len, ", so ")
      len = RawOut.append_u64(buf.to_unsafe, len, gap.to_u64)
      len = RawOut.append(buf.to_unsafe, len, " thread(s) are outside Crystal's list; ")
      if unexplained == 0
        len = RawOut.append(buf.to_unsafe, len,
          "every one of them is gcry's own, so none is unrecorded. collection ")
      else
        len = RawOut.append_u64(buf.to_unsafe, len, unexplained.to_u64)
        len = RawOut.append(buf.to_unsafe, len,
          unexplained == 1 ? " of them is not gcry's and it has staged " : " of them are not gcry's and it has staged ")
        len = RawOut.append_u64(buf.to_unsafe, len, staged.to_u64)
        len = RawOut.append(buf.to_unsafe, len,
          staged >= unexplained ? ", so it knows they exist. collection " : ", fewer — at least one is unrecorded. collection ")
      end
      len = RawOut.append_u64(buf.to_unsafe, len, @collections)
      len = RawOut.append(buf.to_unsafe, len, "\n")
      RawOut.flush(buf.to_unsafe, len)

      # The second line is the one that can be acted on. Without it a gap of
      # one is a month-old open question; with it the task is named, and a
      # helper gcry created itself is told apart from a mutator it has never
      # heard of.
      return unless name_them
      if walked
        nlen = RawOut.append(names.to_unsafe, nlen, " — ")
        nlen = RawOut.append_u64(names.to_unsafe, nlen, own.to_u64)
        nlen = RawOut.append(names.to_unsafe, nlen,
          own == 1 ? " is gcry's own" : " are gcry's own")
        nlen = RawOut.append(names.to_unsafe, nlen, ", leaving ")
        nlen = RawOut.append_u64(names.to_unsafe, nlen, (unexplained > 0 ? unexplained : 0).to_u64)
        nlen = RawOut.append(names.to_unsafe, nlen, " unexplained\n")
      else
        # A fresh line: the buffer holds a half-written "OS tasks:" header that
        # never got a task, and appending to it produced one run-on line.
        nlen = 0
        nlen = RawOut.append(names.to_unsafe, nlen,
          "gcry: thread census — /proc/self/task could not be walked, so the gap is unnamed\n")
      end
      RawOut.flush(names.to_unsafe, nlen)
    end

    # The same tasks again, at the end of the stop, just before the resume.
    #
    # `census_threads` runs at the start of the stop, when a thread born a
    # moment earlier is still in glibc's `start_thread` or in `thread_proc`, and
    # reports as "on-CPU". What matters is what it does *during* the stop: a
    # thread outside Crystal's list is not suspended, so if it could reach the
    # heap it would race the collector. Crystal's `Thread#start` pushes itself
    # onto the list before anything else, and the push takes the list's mutex,
    # which the collector holds from before the signals until after the
    # resume. So by this point such a thread should be parked in `futex`
    # inside that push. A suspended mutator is in `rt_sigsuspend`; every other
    # task is reported by the same code as at the start.
    protected def census_end_of_stop : Nil
      return unless @thread_census_recheck
      @thread_census_recheck = false
      return if @thread_census_rechecks >= CENSUS_LOCATE_LIMIT
      @thread_census_rechecks &+= 1
      buf = uninitialized UInt8[RawOut::LIMIT]
      len = RawOut.append(buf.to_unsafe, 0, "gcry: thread census — end of the stop, collection ")
      len = RawOut.append_u64(buf.to_unsafe, len, @collections)
      len = RawOut.append(buf.to_unsafe, len, ":\n")
      RawOut.flush(buf.to_unsafe, len)
      Platform.each_os_thread do |tid, comm, comm_len|
        report_task_site(tid, comm, comm_len)
      end
    end

    # Where one task is sitting: the syscall it is parked in and the user pc
    # it will return to, with that pc resolved against `/proc/self/maps`.
    #
    # The census can say a task exists and what it calls itself. On aarch64
    # that produced a thread wearing the process's own `comm` — which is what
    # a raw pthread inherits — and a name is where the trail stopped. A pc in
    # a named mapping is the next fact: it says which library created the
    # frame the thread is parked in, and gcry creates raw threads in exactly
    # one place.
    private def report_task_site(tid : Int32, comm : UInt8*, comm_len : Int32) : Nil
      buf = uninitialized UInt8[RawOut::LIMIT]
      p = buf.to_unsafe
      len = RawOut.append(p, 0, "gcry: thread census — task ")
      len = RawOut.append_u64(p, len, tid.to_u64)
      len = RawOut.append(p, len, ":")
      len = RawOut.append_bytes(p, len, comm, comm_len)

      # The collector is the thread doing the asking, and asking means it is
      # inside `read` on the very file it is reading — it came out as "parked
      # in syscall 0", which is this report describing itself. Say so instead.
      if tid == Platform.current_tid
        len = RawOut.append(p, len, " is the collector, stopped here to ask\n")
        RawOut.flush(p, len)
        return
      end

      site = Platform.thread_syscall_site(tid)
      unless site
        # On-CPU: a spinning thread has no syscall frame. Not an error. The
        # state letter and the lifetime CPU time narrow it down: gone means
        # the task exited, and 0 ns means it has never run. `R` with CPU time
        # does not say the thread is running user code. A suspended mutator
        # preempted inside the handler, between its acknowledgement and
        # `sigsuspend`, reads exactly that on a loaded host.
        len = RawOut.append(p, len, " is on-CPU, so it has no syscall frame to report (state ")
        state = Platform.task_state(tid)
        if state == 0_u8
          len = RawOut.append(p, len, "gone")
        else
          buf[len] = state
          len += 1
          if cpu = Platform.task_cpu_ns(tid)
            len = RawOut.append(p, len, ", ")
            len = RawOut.append_u64(p, len, cpu)
            len = RawOut.append(p, len, " ns on a CPU")
          end
        end
        len = RawOut.append(p, len, ")\n")
        RawOut.flush(p, len)
        return
      end

      nr, sp, pc = site
      if nr < 0
        len = RawOut.append(p, len, " is in the kernel outside a syscall")
      else
        len = RawOut.append(p, len, " is parked in syscall ")
        len = RawOut.append_u64(p, len, nr.to_u64)
      end
      len = RawOut.append(p, len, ", returning to 0x")
      len = RawOut.append_hex(p, len, pc)
      held = Platform.pc_mapping(pc) do |name, name_len, offset|
        if name_len > 0
          len = RawOut.append(p, len, " in ")
          len = RawOut.append_bytes(p, len, name, name_len)
        else
          len = RawOut.append(p, len, " in an anonymous mapping")
        end
        len = RawOut.append(p, len, "+0x")
        len = RawOut.append_hex(p, len, offset)
      end
      # "No mapping holds it" and "an anonymous one holds it" are different
      # answers, and the second is not the absence of the first.
      len = RawOut.append(p, len, " — no mapping holds that pc") unless held
      len = RawOut.append(p, len, "\n")
      RawOut.flush(p, len)
      report_task_callers(tid, sp)
    end

    # Frames above a sleeping thread's SP, named.
    #
    # The pc is the libc wrapper the thread is asleep in — on aarch64 the
    # unlisted task and `SYSMON` report the *same* offset in the *same*
    # library, which says both are sleeping and nothing about who asked them
    # to. The callers are on the stack, and the one that lands in the main
    # binary is the thing that created the thread's work.
    #
    # Conservative and reported as such: any stale word that happens to point
    # into an executable mapping is included, so this is the set of frames the
    # thread returns through and not a backtrace. Every read goes through
    # `process_vm_readv`, so a stack being unmapped underneath it answers
    # EFAULT rather than killing the collector.
    CENSUS_CALLER_FRAMES = 4

    private def report_task_callers(tid : Int32, sp : UInt64) : Nil
      return if sp == 0
      buf = uninitialized UInt8[RawOut::LIMIT]
      p = buf.to_unsafe
      len = RawOut.append(p, 0, "gcry: thread census — task ")
      len = RawOut.append_u64(p, len, tid.to_u64)
      len = RawOut.append(p, len, " returns through:")
      found = 0
      last = 0_u64
      walked = Platform.each_stack_code_address(sp, CENSUS_CALLER_FRAMES) do |addr|
        # A return address repeated in adjacent slots is one frame seen twice.
        unless addr == last
          last = addr
          found += 1
          len = RawOut.append(p, len, " ")
          named = Platform.pc_mapping(addr) do |name, name_len, offset|
            if name_len > 0
              len = RawOut.append_bytes(p, len, name, name_len)
            else
              len = RawOut.append(p, len, "anon")
            end
            len = RawOut.append(p, len, "+0x")
            len = RawOut.append_hex(p, len, offset)
          end
          len = RawOut.append_hex(p, len, addr) unless named
        end
      end
      if !walked
        len = RawOut.append(p, len, " the stack could not be walked")
      elsif found == 0
        len = RawOut.append(p, len, " nothing above its SP points into code")
      end
      len = RawOut.append(p, len, "\n")
      RawOut.flush(p, len)
    end

    # Opt-in on top of `@poison_freed`: it makes every freed block's payload
    # differ, which a future reader might be tempted to rely on for equality.
    property poison_tag_addr : Bool = false

    private def poison_payload(pointer : Void*, payload : UInt64) : Nil
      word = if @poison_tag_addr
               POISON_TAG | (pointer.address & POISON_ADDR_MASK)
             else
               POISON_WORD
             end
      words = pointer.as(UInt64*)
      n = payload // sizeof(UInt64)
      i = 0_u64
      while i < n
        words[i] = word
        i += 1
      end
      @poisoned_blocks &+= 1
    end

    # *swept* records which path gave the block back — the sweep's freelist link
    # or an explicit `Heap#free`. It rides in the header (`Flags::SWEPT`) so a
    # crash report can say it; nothing in the allocator reads it back.
    private def push_size_class_free(class_index : Int32, nursery : Bool, header : BlockHeader*, pointer : Void*, payload : UInt32, swept : Bool = false) : Nil
      poison_payload(pointer, payload.to_u64) if @poison_freed
      flags = BlockHeader::Flags::FREE
      flags |= BlockHeader::Flags::SWEPT if swept
      if nursery
        header.value = BlockHeader.new(payload, flags, @nursery_freelists[class_index])
        @nursery_freelists[class_index] = pointer
        @nursery_freelist_clean[class_index] = false
        return
      end
      if @tight_grow && tight_addr_in_grow?(class_index, pointer.address)
        header.value = BlockHeader.new(payload, flags, @prefer_freelists[class_index])
        @prefer_freelists[class_index] = pointer
        @freelist_clean[class_index] = false
      else
        header.value = BlockHeader.new(payload, flags, @freelists[class_index])
        @freelists[class_index] = pointer
        @freelist_clean[class_index] = false
      end
    end

    private def tight_addr_in_grow?(index : Int32, addr : UInt64) : Bool
      lo = @grow_lo[index]
      return false if lo == 0
      addr >= lo && addr < @grow_hi[index]
    end

    private def fold_prefer_into_global(index : Int32) : Nil
      splice = @prefer_freelists[index]
      return if splice.null?
      tail = splice
      loop do
        th = BlockHeader.from_user(tail)
        nxt = th.value.next_free
        break if nxt.null?
        tail = nxt
      end
      th = BlockHeader.from_user(tail)
      th.value = BlockHeader.new(th.value.size, BlockHeader::Flags::FREE, @freelists[index])
      @freelists[index] = splice
      @prefer_freelists[index] = Pointer(Void).null
    end

    # `alloc_held`: the caller already holds `@alloc_lock` (the TLAB refill
    # does), so the dormant revival must not take it again. The lock is a
    # spin lock and not reentrant; taking it twice spins forever.
    private def refill_size_class(index : Int32, payload : UInt32, nursery : Bool = false,
                                  alloc_held : Bool = false) : Nil
      if revive_dormant_chunk(index, payload, nursery, alloc_held)
        return
      end

      block_bytes = BlockHeader::SIZE.to_u64 + payload.to_u64
      chunk_flags = nursery ? ChunkHeader::Flags::NURSERY : 0_u32
      chunk = map_chunk(@small_chunk_bytes, index.to_u32, chunk_flags)
      # Out of address space. The freelist stays empty and the caller sees a
      # null allocation, which is what the entry point retries on.
      return if chunk.null?
      cursor = ChunkHeader.data_start(chunk).as(UInt8*)
      limit = ChunkHeader.data_end(chunk).as(UInt8*)

      free_head = Pointer(Void).null
      added = 0_u64

      while (cursor + block_bytes) <= limit
        header = cursor.as(BlockHeader*)
        user = (cursor + BlockHeader::SIZE).as(Void*)
        header.value = BlockHeader.new(payload, BlockHeader::Flags::FREE, free_head)
        free_head = user
        cursor += block_bytes
        added += payload
      end

      # Every block FREE and on no list until the store below: a stop that
      # froze this thread here, with its class lock held, finds a chunk to
      # call empty. It leaves the class alone (`note_frozen_freelists`).
      if hook = @refill_publish_hook
        hook.call(chunk)
      end

      if nursery
        @nursery_freelists[index] = free_head
        @nursery_freelist_clean[index] = true
      elsif @tight_grow
        # Merge prior prefer into global, then install new chunk as prefer.
        splice = @prefer_freelists[index]
        unless splice.null?
          # append global onto end of prefer chain, then move all to global
          tail = splice
          loop do
            th = BlockHeader.from_user(tail)
            nxt = th.value.next_free
            break if nxt.null?
            tail = nxt
          end
          th = BlockHeader.from_user(tail)
          th.value = BlockHeader.new(th.value.size, BlockHeader::Flags::FREE, @freelists[index])
          @freelists[index] = splice
          @prefer_freelists[index] = Pointer(Void).null
        end
        @grow_lo[index] = ChunkHeader.data_start(chunk).address
        @grow_hi[index] = ChunkHeader.data_end(chunk).address
        @prefer_freelists[index] = free_head
        @freelist_clean[index] = true
        @tight_grow_maps &+= 1
      else
        @freelists[index] = free_head
        @freelist_clean[index] = true
      end
      @free_bytes.add(added)
    end

    # Fault a dormant empty chunk back in and install its freelist.
    #
    # The chunk stays DORMANT until its freelist is installed, and both happen
    # under `@alloc_lock` with the flag flipped last. Until 2026-09-27 the flag
    # went first and the headers were rewritten after it. A reviver suspended
    # there left a chunk the STW sweep reads as not dormant and entirely free,
    # so the sweep made it dormant again and rebuilt the class freelist without
    # it. The reviver then resumed and installed its chain — blocks handed out
    # of a chunk flagged DORMANT, which the post-STW flush DONTNEEDs (zeroing
    # the objects just written) and the next sweep skips without clearing marks.
    # Measured as `root N cookie broken` in 4 of 79 headered TLAB runs with
    # `GCRY_PARALLEL_DORMANT=1` and 5 of 600 in a local stress
    # (`bench/log/linux/2026-09-27-dormant-revive-race/`). The bitmap path pins
    # the same transition with the cursor flag (`bitmap_revive_dormant`).
    #
    # With the flag still set, the sweep skips the chunk whole and the class
    # rebuild leaves it out, so a suspension anywhere in here costs at most a
    # chunk left off the freelist until its next sweep. The post-STW flush may
    # DONTNEED these pages while the headers are being written (not on the
    # TLAB path, which holds `@alloc_lock` and so keeps the walk from
    # starting); the walk counter catches that and the revival is refused.
    private def revive_dormant_chunk(index : Int32, payload : UInt32, nursery : Bool, alloc_held : Bool) : Bool
      chunk = dormant_chunk_for_allocation(index, nursery)
      return false unless chunk
      # Read under the lock: a walk that was in flight here and ends before
      # the install would otherwise go unseen.
      walks = 0_u64
      in_walk = false
      if alloc_held
        walks, in_walk = @live_walk_spans, @live_chunk_walk
      else
        @alloc_lock.sync { walks, in_walk = @live_walk_spans, @live_chunk_walk }
      end
      if in_walk
        @dormant_revive_during_flush &+= 1
        return false
      end

      # Announce the reuse before the first header write (Darwin reusable pages).
      lo, hi = dormant_release_range(chunk)
      Platform.reuse_released_pages(lo, hi - lo) if hi > lo

      block_bytes = BlockHeader::SIZE.to_u64 + payload.to_u64
      cursor = ChunkHeader.data_start(chunk).as(UInt8*)
      limit = ChunkHeader.data_end(chunk).as(UInt8*)
      free_head = Pointer(Void).null
      free_tail = Pointer(Void).null
      while (cursor + block_bytes) <= limit
        header = cursor.as(BlockHeader*)
        user = (cursor + BlockHeader::SIZE).as(Void*)
        # Touch page (recommit after DONTNEED) and link freelist.
        header.value = BlockHeader.new(payload, BlockHeader::Flags::FREE, free_head)
        free_head = user
        free_tail = user if free_tail.null?
        cursor += block_bytes
      end

      # Under the TLAB refill the caller already holds the lock; taking it
      # again was a self-deadlock (the spin lock is not reentrant).
      if alloc_held
        install_revived_chunk(chunk, index, nursery, free_head, free_tail, walks)
      else
        @alloc_lock.sync { install_revived_chunk(chunk, index, nursery, free_head, free_tail, walks) }
      end
    end

    # Caller holds `@alloc_lock`, which is what sets and clears the walk flag:
    # a walk in flight now, or one that ran since `walks` was read, may have
    # released the pages the headers were just written to.
    #
    # The chain goes in front of whatever the class list holds rather than
    # over it: a sweep that ran while the headers were written can have
    # rebuilt that list, and overwriting it would strand its blocks.
    private def install_revived_chunk(chunk : ChunkHeader*, index : Int32, nursery : Bool,
                                      free_head : Void*, free_tail : Void*, walks : UInt64) : Bool
      if @live_chunk_walk || @live_walk_spans != walks
        @dormant_revive_during_flush &+= 1
        return false
      end
      # Physical release excludes the page containing chunk metadata,
      # and Darwin's reusable pages need not lose their contents at all.
      # Relinking headers therefore does not make these payloads zero.
      if nursery
        link_revived_tail(free_tail, @nursery_freelists[index])
        @nursery_freelists[index] = free_head
        @nursery_freelist_clean[index] = false
      elsif @tight_grow
        fold_prefer_into_global(index)
        @grow_lo[index] = ChunkHeader.data_start(chunk).address
        @grow_hi[index] = ChunkHeader.data_end(chunk).address
        @prefer_freelists[index] = free_head
        @freelist_clean[index] = false
      else
        link_revived_tail(free_tail, @freelists[index])
        @freelists[index] = free_head
        @freelist_clean[index] = false
      end
      mapped = chunk.value.mapped_bytes
      dormant_bytes_sub(mapped)
      # Last: from here the sweep walks this chunk's blocks again.
      ChunkHeader.set_dormant(chunk, false)
      true
    end

    private def link_revived_tail(tail : Void*, rest : Void*) : Nil
      return if tail.null? || rest.null?
      header = BlockHeader.from_user(tail)
      header.value = BlockHeader.new(header.value.size, BlockHeader::Flags::FREE, rest)
    end

    # Clear DORMANT outside a revival, taking the released pages back first.
    # The bytes leave `@dormant_chunk_bytes` with the flag: the counter is
    # kept by the transitions alone (`dormant_bytes_sub`).
    private def reuse_dormant(chunk : ChunkHeader*) : Nil
      lo, hi = dormant_release_range(chunk)
      Platform.reuse_released_pages(lo, hi - lo) if hi > lo
      ChunkHeader.set_dormant(chunk, false)
      dormant_bytes_sub(chunk.value.mapped_bytes) if @@shared_counters_atomic
    end

    # `a - b`, or 0 where that would wrap, reading `a` once and never raising.
    #
    # Several byte counters are written from more than one lock domain — a
    # reviver under its class lock, the lazy sweep recounting with mutators
    # running — so `x -= n if x >= n` can pass its check and then underflow.
    # A raise there is worse than a wrong count: it happens with the class
    # freelist lock held, `raise` allocates, and the allocation spins on that
    # same lock. Measured 2026-09-28: `bitmap_revive_dormant` raised
    # `OverflowError` under the lock and a `dormant_flush_race` child hung
    # with every thread spinning in `alloc_old_small`
    # (`bench/log/linux/2026-09-28-dormant-flush-large-release/`).
    @[AlwaysInline]
    protected def sat_sub(a : UInt64, b : UInt64) : UInt64
      a > b ? a &- b : 0_u64
    end

    @[AlwaysInline]
    protected def sat_add(a : UInt64, b : UInt64) : UInt64
      s = a &+ b
      s < a ? UInt64::MAX : s
    end

    # Research only: called by every read-modify-write of a shared counter
    # (`def_shared_counter`) between its load and its store, with the
    # counter's name, so a test can park a thread exactly where a stop used to
    # find one (process_spec/regression/88). Nil in production: one load and
    # a branch, on paths that map, unmap, revive or `GC.free`.
    #
    # Both knobs are the class's, not each heap's: as two instance variables
    # more (with the counters declared by initializer) they moved the hit
    # path's fields (`@fast_path`, `@gc_threshold`,
    # `@fit_index`, ...) by 8 to 24 bytes, and Binarytrees ran 1-2% slower on
    # three runners and 7% on macos-15-intel, which code padding did not
    # bring back (`bench/log/linux/2026-10-23-frozen-counter-rmw/FINDINGS.md`).
    class_property shared_counter_hook : Proc(Symbol, Nil)? = nil
    # Research only: false makes the shared counters' read-modify-writes
    # plain loads and stores again, and has the major sweep zero and recount
    # `@dormant_chunk_bytes` — the code before 2026-10-23, and the control
    # arm of process_spec/regression/88.
    class_property shared_counters_atomic : Bool = true

    # Read-modify-writes of a byte counter that more than one lock domain
    # writes and that the stop writes too: `@heap_size`, `@dormant_chunk_bytes`,
    # `@expl_freed_bytes_since_gc`. Each was a plain `+=` or `= sat_sub(...)`,
    # and a stop suspends by signal, so it can freeze a thread between the
    # load and the store. The stop then writes the counter — the in-stop
    # sweep's unmap takes a chunk out of `@heap_size`, makes a chunk dormant,
    # zeroes `@expl_freed_bytes_since_gc` — and the thread, resumed, stores
    # what it had computed from the value before the stop: the stop's write
    # is lost for good. An atomic add cannot be frozen half done, and a
    # compare-and-set frozen after its load fails against the stop's value
    # and is recomputed from it. The collector's writes go through the same
    # calls: the after-world sweep and the flushes run beside the mutators,
    # and in the stop they cost a locked instruction per chunk.
    #
    # `_add` returns the new value. `_sub` saturates at zero, as `sat_sub`
    # did, and for the reason it gives. `_take` is the collector's
    # read-and-reset of a per-cycle count: one swap, so a count made between
    # the read and the reset goes to the next cycle instead of to neither;
    # the control arm is the code before it, a load and a plain store of 0.
    #
    # The large-cache counters (`@large_recycle_budget`,
    # `@large_alloc_since_major`, `@large_cache_hits`/`_misses`) use these
    # too, for running threads rather than a frozen one: the collector resets
    # them after the flushes with no lock while the large paths count under
    # `@alloc_lock` and `map_chunk` spends the budget under a class lock.
    macro def_shared_counter(name, ivar)
      private def {{name.id}}_add(n : UInt64) : UInt64
        if (hook = @@shared_counter_hook) || !@@shared_counters_atomic
          cur = {{ivar}}.get
          hook.try &.call({{name.id.symbolize}})
          unless @@shared_counters_atomic
            {{ivar}}.set(cur &+ n)
            return cur &+ n
          end
        end
        {{ivar}}.add(n) &+ n
      end

      private def {{name.id}}_sub(n : UInt64) : Nil
        cur = {{ivar}}.get
        if hook = @@shared_counter_hook
          hook.call({{name.id.symbolize}})
        end
        unless @@shared_counters_atomic
          {{ivar}}.set(cur > n ? cur &- n : 0_u64)
          return
        end
        loop do
          seen, swapped = {{ivar}}.compare_and_set(cur, cur > n ? cur &- n : 0_u64)
          break if swapped
          cur = seen
        end
      end

      private def {{name.id}}_take : UInt64
        return {{ivar}}.swap(0_u64) if @@shared_counters_atomic
        cur = {{ivar}}.get
        {{ivar}}.set(0_u64)
        cur
      end
    end

    def_shared_counter heap_size, @heap_size
    def_shared_counter dormant_bytes, @dormant_chunk_bytes
    def_shared_counter expl_freed, @expl_freed_bytes_since_gc

    # The pages a dormant chunk's release covers, and so the pages a revival
    # takes back: whole host pages from the first at or above `data_start`
    # (the metadata page stays resident) to the end of the mapping.
    protected def dormant_release_range(chunk : ChunkHeader*) : {UInt64, UInt64}
      page = Platform.host_page_size
      base = ChunkHeader.data_start(chunk).address
      finish = chunk.address + chunk.value.mapped_bytes
      {(base + page - 1) & ~(page - 1), finish & ~(page - 1)}
    end

    # The same for a cached large chunk (`release_large_freelist_pages`).
    protected def large_release_range(chunk : ChunkHeader*) : {UInt64, UInt64}
      page = Platform.host_page_size
      data_lo = @large_release_from_base ? chunk.address : ChunkHeader.data_start(chunk).address
      data_hi = chunk.address + chunk.value.mapped_bytes
      {(data_lo + page - 1) & ~(page - 1), data_hi & ~(page - 1)}
    end

    # Returns {user, dirty}: how many of the object's leading bytes a previous
    # object may have written, 0 when all of it is fresh `mmap` zero pages.
    # Mapped size is host-page aligned (16 KiB on Apple Silicon) so Darwin
    # free-page reclaim and munmap stay page-correct. *recycle*: a cached
    # chunk of another size may be resized for it (`recycle_large_mapping`).
    # *clear*: the caller zeroes `dirty` bytes, so a recycled chunk's pages
    # nothing wrote are found and left out of them (`large_written_bytes`);
    # without it they are not looked for. An exact fit taken in place clears
    # all of its payload, as it always did: zlib's blocks there are written
    # through, and asking the kernel cost the gzip loop 5% for nothing.
    # *reserve*: map with room past the chunk for `grow_large`
    # (`large_reserve_extent`). A cached chunk taken in place has none.
    private def alloc_large(payload : UInt64, flags : UInt32, recycle : Bool, clear : Bool,
                            reserve : Bool = false) : {Void*, UInt64}
      # Past what a large header records, and past what any mapping can hold:
      # the mmap failure it would otherwise be.
      return {Pointer(Void).null, 0_u64} if payload >= BlockHeader::LARGE_SIZE_LIMIT
      # The large chunk's data offset, not ChunkHeader::SIZE + BlockHeader::SIZE.
      # Under headerless the block header is reserved *inside* the metadata
      # region, so the object starts 16 bytes later than that sum suggests and
      # sizing by it leaves the object's tail outside the mapping.
      need = ChunkHeader.large_data_offset.to_u64 + payload
      mapped = align_up(need, Platform.host_page_size)
      large_since_add(mapped)

      # Under recycling the cache is the recycler's: it hands even an exact
      # fit out at a fresh address (`recycle_large_mapping`), so a stale word
      # naming a block the sweep found dead cannot name its successor. A
      # chunk the program freed itself is taken in place, as without
      # recycling: between majors that is all the cache holds, and a fresh
      # mapping per allocation cost a gzip loop 2× (`bench/gzip_free_loop.cr`).
      taken = if @large_recycle
                recycle ? take_large_free(mapped, freed_only: true) : nil
              else
                take_large_free(mapped)
              end
      if user = taken
        header = BlockHeader.large_header_from_user(user)
        # A cached chunk's pages may have been released reusable at the last
        # major; take them back before anything writes the object.
        lo, hi = large_release_range(ChunkHeader.from_large_header(header))
        Platform.reuse_released_pages(lo, hi - lo) if hi > lo
        # Root the block until the caller holds its user pointer: a mutator
        # stopped by signal between `set_used_large` and its return holds only
        # `header`/`chunk`, which `base_only` rejects, and the sweep would take
        # the USED, unmarked block for dead (`dormant-flush-race`, 2026-09-04).
        @large_alloc_in_flight = user
        BlockHeader.set_used_large(header, payload, flags | BlockHeader::Flags::LARGE)
        heap_set_mark_allocating(header) if @incremental_marking || @collecting
        return {user, payload}
      end

      large_misses_add(1_u64)

      reused = 0_u64
      written = 0_u64
      extent = reserve ? large_reserve_extent(mapped) : 0_u64
      fresh_room = false
      at = recycle ? recycle_large_mapping(mapped, clear, extent) : Pointer(Void).null
      if !at.null?
        reused = @recycled_from
        written = @recycled_written
        extent = @recycled_extent
        # The old chunk's block header is FREE with a stale link. A fresh
        # mapping publishes zeroes there, which the sweep reads as an
        # allocation not yet filled in (`sweep_large_one`).
        (at.as(UInt8*) + ChunkHeader.large_header_offset).clear(BlockHeader::LARGE_HEADER_BYTES)
      elsif extent > mapped
        at = reserve_large_mapping(extent, mapped)
        fresh_room = !at.null?
        extent = 0_u64 unless fresh_room
      else
        extent = 0_u64
      end
      room = extent == 0_u64 ? 0_u32 : ChunkHeader.grow_extent_flags((extent &- Platform.host_page_size).trailing_zeros_count.to_i32)
      chunk = map_chunk(mapped, UInt32::MAX, room, at)
      if chunk.null?
        # A recycled or reserved mapping is off every list, and `map_chunk`
        # leaves it to its caller; the old chunk's pages it carried leave the
        # heap with it.
        unless at.null?
          Gcry.os_release_reserved(Pointer(Void).new(at.address &+ mapped), extent &- mapped) if extent > mapped
          Gcry.os_unmap(at, mapped)
          @unmapped_bytes += reused
        end
        return {Pointer(Void).null, 0_u64}
      end
      # `map_chunk` spends the recycling budget only on a mapping it made.
      large_budget_sub(mapped) if fresh_room
      if extent > mapped
        @large_reservations &+= 1
        @large_reserved_bytes &+= extent &- mapped
      end
      trace_large_map(chunk, mapped, payload, reused, extent) if @trace_large
      header = ChunkHeader.large_header(chunk)
      @large_alloc_in_flight = ChunkHeader.large_user(chunk)
      BlockHeader.set_used_large(header, payload, flags | BlockHeader::Flags::LARGE)
      heap_set_mark_allocating(header) if @incremental_marking || @collecting
      dirty = 0_u64
      if written > 0_u64
        kept = written < mapped ? written : mapped
        dirty = kept &- ChunkHeader.large_data_offset.to_u64
        dirty = payload if dirty > payload
      end
      {ChunkHeader.large_user(chunk), dirty}
    end

    # Large allocations reuse the resident pages of large chunks the last
    # major freed instead of mapping and faulting in fresh ones (Linux).
    property large_recycle : Bool = false
    getter large_recycles : UInt64 = 0_u64
    # Resident bytes at the front of the mapping the last
    # `recycle_large_mapping` returned.
    @recycled_from = 0_u64
    # Of those, the front that may hold what the old chunk's objects wrote;
    # the rest reads zeroes (`large_written_bytes`).
    @recycled_written = 0_u64
    # Bytes of address space reserved from its base, or 0 (`large_grow_extent`).
    @recycled_extent = 0_u64
    # Cached large bytes recycling may keep: what the last major left in the
    # cache, less every byte mapped fresh since. Without recycling those
    # bytes would have gone back at the sweep, so a cache that gives back
    # what fresh mappings take keeps the heap where it stood at the major.
    #
    # Atomic, as are `@large_alloc_since_major` and the hit and miss counts
    # (`def_shared_counter` below). The collector resets all four after the
    # flushes with no lock, beside running mutators: the large paths spend
    # the budget and count under `@alloc_lock`, and `map_chunk` spends it
    # for a size-class chunk under the class lock only. A plain
    # `x = sat_sub(x, n)` that loaded before the reset stored the previous
    # cycle's value back over it (process_spec/regression/89,
    # `bench/log/linux/2026-11-01-large-cache-counters/FINDINGS.md`).
    @large_recycle_budget : Atomic(UInt64) = Atomic(UInt64).new(0_u64)

    def large_recycle_budget : UInt64
      @large_recycle_budget.get
    end

    def large_recycle_budget=(bytes : UInt64) : UInt64
      @large_recycle_budget.set(bytes)
      bytes
    end

    # Mapped bytes of every large allocation since the last major: what a
    # major keeps for recycling at most. Declared by initializer, as it was
    # as a plain `UInt64`, so the heap's layout does not move.
    @large_alloc_since_major = Atomic(UInt64).new(0_u64)

    def_shared_counter large_budget, @large_recycle_budget
    def_shared_counter large_since, @large_alloc_since_major
    def_shared_counter large_hits, @large_cache_hits
    def_shared_counter large_misses, @large_cache_misses

    # What the cache may hold between majors under recycling: the budget, but
    # never less than the exact-size cache keeps without recycling
    # (`@large_cache_retain` plus `LARGE_FREE_TRIM_SLACK`). The budget only
    # covers what a major freed, so with a floor of zero a block freed by
    # `GC.free` went straight back to the kernel and the next allocation of
    # its size mapped and faulted in a fresh one: zlib's stream state comes
    # and goes that way, and a gzip loop ran 2.4× slower than with recycling
    # off (`bench/gzip_free_loop.cr`).
    private def large_recycle_keep : UInt64
      floor = @large_cache_retain &+ LARGE_FREE_TRIM_SLACK
      budget = @large_recycle_budget.get(:relaxed)
      budget > floor ? budget : floor
    end

    # Leading bytes of the first `len` of a cached large chunk at `base` that
    # may hold a previous object's writes; past them the chunk reads zeroes
    # (`Gcry.os_written_prefix`). An allocation that reuses the chunk clears
    # only those. It used to clear the whole of what it reused, and a block
    # the program wrote a byte of before `GC.free` cost its successor of
    # another size a fault and a write of zeroes per page it never touched:
    # a loop over 16 sizes from 256 KiB to 1.7 MiB took 580-680 ms, 90-115
    # now, 60-67 mapping fresh each time and 215-260 under Boehm
    # (`process_spec/regression/46`). A block written through clears as much
    # as before: that loop stays at 1 015-1 110 ms, Boehm 550-600. The
    # pages that hold the chunk's headers count as written: nothing may drop
    # them. The whole of `len` while a release audit wants every release to
    # go through `guard_release`, and off Linux.
    private def large_written_bytes(base : Void*, len : UInt64) : UInt64
      {% if flag?(:linux) %}
        return len if @release_quarantine != 0 || @release_ledger || @unmap_guard
        meta = align_up(ChunkHeader.large_data_offset.to_u64, Platform.host_page_size)
        return len if len <= meta
        meta &+ Gcry.os_written_prefix(base + meta, len &- meta)
      {% else %}
        len
      {% end %}
    end

    # A remainder at least this long becomes a cached chunk of its own when a
    # cached chunk is split; a shorter one is unmapped.
    LARGE_RECYCLE_SPLIT_MIN = 65536_u64

    # A `mapped`-byte mapping at an address the kernel picked, holding the
    # resident pages of a cached large chunk: the front of the smallest cached
    # chunk that holds `mapped`, the rest cached again as a chunk of its own;
    # else the whole of the largest that does not, the tail fresh zero pages.
    # Null when nothing may be taken now. The chunk leaves the list and the
    # index first, so nothing finds it while it changes; the caller registers
    # the result as a new chunk.
    #
    # The pages move to a fresh address (`Gcry.os_move`), page tables only, so
    # a recycled object never starts where a dead one did. Taking the old
    # chunk in place did: Revcomp's third `seq.to_s` grew the second one's
    # 39 MB chunk where it stood, a stack slot left with the second string's
    # address now named the third, and 5 of 20 runs kept its 65 MB through
    # two more majors (peak 588 MiB against 526; 0 of 20 with recycling off).
    # Moved, 0 of 20 (`bench/log/linux/2026-10-06-large-recycle/`).
    #
    # *clear*: the allocation zeroes what the old chunk wrote, so
    # `@recycled_written` is that much (`large_written_bytes`), not all it
    # kept. *extent*: the pages go into a mapping with that much room
    # reserved (`large_reserve_extent`), or a plain one when the room cannot
    # be had; `@recycled_extent` says which. A cached chunk has no room of its
    # own to bring (`release_large_reservation`).
    private def recycle_large_mapping(mapped : UInt64, clear : Bool, extent : UInt64 = 0_u64) : Void*
      {% if flag?(:linux) %}
        return Pointer(Void).null unless @large_recycle && @large_free_bytes != 0_u64
        # Walks of `@chunks` with the world running read chunk headers without
        # the lock (`during_live_chunk_walk`); a stopped world, a collection's
        # post-stop passes and an incremental cycle read them too.
        return Pointer(Void).null if @live_chunk_walk || @world_stopped || @collecting || @incremental_marking
        return Pointer(Void).null unless @barrier_backend.none?
        # The release audits want every release to go through `guard_release`.
        return Pointer(Void).null if @release_quarantine != 0 || @release_ledger || @unmap_guard
        # A thread the stop does not signal could be resizing while the
        # collector walks the list.
        thread = Thread.current?
        return Pointer(Void).null if thread.nil? || stw_signal_exempt?(thread)
        user = take_large_recycle(mapped)
        return Pointer(Void).null unless user
        old = ChunkHeader.from_large_header(BlockHeader.large_header_from_user(user))
        old_mapped = old.value.mapped_bytes
        heap_size_sub(old_mapped)
        @large_mapped_bytes = sat_sub(@large_mapped_bytes, old_mapped)
        unlink_chunk(old)
        kept = old_mapped < mapped ? old_mapped : mapped
        dst = extent > mapped ? reserve_large_mapping(extent, mapped) : Pointer(Void).null
        if dst.null?
          extent = 0_u64
          dst = mmap_anonymous(mapped)
        end
        @recycled_extent = extent
        moved, dst_kept = Gcry.mmap_failed?(dst) ? {false, false} : Gcry.os_move(old.as(Void*), kept, dst, mapped)
        unless moved
          Gcry.os_unmap(old.as(Void*), old_mapped)
          @unmapped_bytes += old_mapped
          update_heap_bounds_after_unmap
          @recycled_from = 0_u64
          @recycled_written = 0_u64
          unless dst_kept
            # The front went with the refusal (`Gcry.os_move`); the room past
            # it is still this heap's.
            Gcry.os_release_reserved(Pointer(Void).new(dst.address &+ mapped), extent &- mapped) if extent > mapped
            return Pointer(Void).null
          end
          large_budget_sub(mapped)
          return dst
        end
        if old_mapped > mapped
          rest = old_mapped &- mapped
          tail = old.address &+ mapped
          rchunk = Pointer(ChunkHeader).null
          if rest >= LARGE_RECYCLE_SPLIT_MIN
            # FREE before the chunk is published, as the sweep skips it.
            rheader = (tail &+ ChunkHeader.large_header_offset).to_u64
            Pointer(BlockHeader).new(rheader).value = BlockHeader.large(
              rest &- ChunkHeader.large_data_offset.to_u64,
              BlockHeader::Flags::FREE | BlockHeader::Flags::LARGE)
            rchunk = map_chunk(rest, UInt32::MAX, 0_u32, Pointer(Void).new(tail))
            link_free_large(rchunk, Pointer(BlockHeader).new(rheader)) unless rchunk.null?
          end
          # Too short to keep, or the index had no room for it.
          if rchunk.null?
            Gcry.os_unmap(Pointer(Void).new(tail), rest)
            @unmapped_bytes += rest
          end
        end
        update_heap_bounds_after_unmap
        # A grown tail is fresh pages, as a fresh mapping's are.
        large_budget_sub(mapped &- kept)
        @recycled_from = kept
        @recycled_written = clear ? large_written_bytes(dst, kept) : kept
        @large_recycles &+= 1
        dst
      {% else %}
        Pointer(Void).null
      {% end %}
    end

    # Off its bucket, the cached chunk `recycle_large_mapping` takes for
    # `mapped`. Buckets are powers of two, so the first bucket from
    # `mapped`'s upward that holds a chunk at least `mapped` long holds the
    # smallest such; downward, the first holding a shorter one, the longest.
    # Not a chunk whose pages a `realloc` moved out (`ChunkHeader.moved?`):
    # nothing is resident there.
    private def take_large_recycle(mapped : UInt64) : Void*?
      b = self.class.large_bucket(mapped)
      best = Pointer(Void).null
      best_prev = Pointer(Void).null
      best_bucket = -1
      best_mapped = 0_u64
      i = b
      while i < LARGE_FREE_BUCKETS && best.null?
        prev = Pointer(Void).null
        user = @large_freelists[i]
        while user
          c = ChunkHeader.from_large_header(BlockHeader.large_header_from_user(user))
          m = c.value.mapped_bytes
          if m >= mapped && (best.null? || m < best_mapped) && !ChunkHeader.moved?(c)
            best, best_prev, best_bucket, best_mapped = user, prev, i, m
          end
          prev = user
          user = large_next(user)
        end
        i += 1
      end
      i = b
      while i >= 0 && best.null?
        prev = Pointer(Void).null
        user = @large_freelists[i]
        while user
          c = ChunkHeader.from_large_header(BlockHeader.large_header_from_user(user))
          m = c.value.mapped_bytes
          if m < mapped && m > best_mapped && !ChunkHeader.moved?(c)
            best, best_prev, best_bucket, best_mapped = user, prev, i, m
          end
          prev = user
          user = large_next(user)
        end
        i -= 1
      end
      return nil if best.null?
      nxt = large_next(best)
      if best_prev.null?
        @large_freelists[best_bucket] = nxt
      else
        ph = BlockHeader.large_header_from_user(best_prev)
        pv = ph.value
        pv.next_free = nxt
        ph.value = pv
      end
      free_bytes_sub(best_mapped)
      @large_free_bytes = sat_sub(@large_free_bytes, best_mapped)
      best
    end

    # Bucket index for a mapped large-object size (powers of two from 8 KiB).
    protected def self.large_bucket(mapped : UInt64) : Int32
      v = mapped >> 13 # 8 KiB units
      v = 1_u64 if v == 0
      i = 0
      while v > 1 && i < LARGE_FREE_BUCKETS - 1
        v >>= 1
        i += 1
      end
      i
    end

    # Recycle a large chunk (stays mapped, stays on @chunks). No munmap.
    # Inserts at tail of freelist bucket for LRU eviction: trim_large_cache
    # pops from the head, evicting the least recently re-used entry.
    protected def cache_large_chunk(chunk : ChunkHeader*, header : BlockHeader*) : Nil
      # Already on a freelist. Inserting it a second time puts one block in the
      # bucket chain twice, and `take_large_free` then hands the same memory to
      # two owners while `trim_large_cache` is still free to unmap it under
      # both. Counted rather than raised: this runs inside the sweep.
      if BlockHeader.free_large?(header)
        @large_cached_twice &+= 1
        return
      end
      link_free_large(chunk, header)
    end

    # Mark `chunk`'s block FREE and append it to its bucket. Caller holds
    # `@alloc_lock`. The block is dead, so nothing grows it again: the room
    # reserved past it goes back first, and a cached chunk is only ever its
    # mapping (`release_large_reservation`).
    private def link_free_large(chunk : ChunkHeader*, header : BlockHeader*) : Nil
      release_large_reservation(chunk)
      mapped = chunk.value.mapped_bytes
      payload = BlockHeader.large_size(header)
      bucket = self.class.large_bucket(mapped)
      user = BlockHeader.large_user_from_header(header)
      # Find tail of bucket freelist. Every entry is an indexed chunk, so a
      # walk more than twice the index long has gone round a cycle: it did
      # once, spinning here for 900 s under the lazy sweep (`pattern_fuzz`
      # seed 20279, campaign-037, 2026-09-30). Stop and name it.
      tail = @large_freelists[bucket]
      limit = @chunk_index_count.to_u64 &* 2 &+ 64
      steps = 0_u64
      while tail
        th = BlockHeader.large_header_from_user(tail)
        tnxt = th.value.next_free
        break if tnxt.null?
        tail = tnxt
        steps &+= 1
        report_large_bucket_cycle(bucket, user, limit) if steps > limit
      end
      poison_payload(user, payload) if @poison_freed
      header.value = BlockHeader.large(payload, BlockHeader::Flags::FREE | BlockHeader::Flags::LARGE)
      if tail.null?
        @large_freelists[bucket] = user
      else
        th = BlockHeader.large_header_from_user(tail)
        tv = th.value
        tv.next_free = user
        th.value = tv
      end
      @free_bytes.add(mapped)
      @large_free_bytes += mapped
    end

    private def large_next(user : Void*) : Void*
      BlockHeader.large_header_from_user(user).value.next_free
    end

    # A large freelist bucket has a cycle: a walk over it passed *limit*,
    # either `cache_large_chunk`'s tail walk or `trim_large_cache`'s detach
    # (*doing*). Floyd over `next_free` from the bucket head, then one line:
    # where the cycle starts, its length, that entry's header, whether the
    # block in hand is on it, and the counters of the three ways a block can
    # reach a bucket twice. Aborts: the list cannot be repaired from here, and
    # the alternative is the spin.
    private def report_large_bucket_cycle(bucket : Int32, inserting : Void*, limit : UInt64,
                                          doing : String = "caching") : NoReturn
      head = @large_freelists[bucket]
      slow = head
      fast = head
      met = false
      i = 0_u64
      while !fast.null? && !large_next(fast).null? && i <= limit
        slow = large_next(slow)
        fast = large_next(large_next(fast))
        i &+= 1
        if slow == fast
          met = true
          break
        end
      end
      start = Pointer(Void).null
      tail = 0_u64
      length = 0_u64
      on_cycle = false
      if met
        start = head
        while start != slow && tail <= limit
          start = large_next(start)
          slow = large_next(slow)
          tail &+= 1
        end
        c = start
        loop do
          on_cycle = true if c == inserting
          c = large_next(c)
          length &+= 1
          break if c == start || length > limit
        end
      end
      buf = uninitialized UInt8[RawOut::LIMIT]
      n = RawOut.append(buf.to_unsafe, 0, "gcry: FATAL large freelist bucket ")
      n = RawOut.append_u64(buf.to_unsafe, n, bucket.to_u64)
      n = RawOut.append(buf.to_unsafe, n, " has a cycle while ")
      n = RawOut.append(buf.to_unsafe, n, doing)
      n = RawOut.append(buf.to_unsafe, n, " 0x")
      n = RawOut.append_hex(buf.to_unsafe, n, inserting.address)
      if start.null?
        n = RawOut.append(buf.to_unsafe, n, ": none from the head, the chain is just longer than the index")
      else
        h = BlockHeader.large_header_from_user(start)
        n = RawOut.append(buf.to_unsafe, n, ": enters at 0x")
        n = RawOut.append_hex(buf.to_unsafe, n, start.address)
        n = RawOut.append(buf.to_unsafe, n, " after ")
        n = RawOut.append_u64(buf.to_unsafe, n, tail)
        n = RawOut.append(buf.to_unsafe, n, ", length ")
        n = RawOut.append_u64(buf.to_unsafe, n, length)
        n = RawOut.append(buf.to_unsafe, n, ", entry size ")
        n = RawOut.append_u64(buf.to_unsafe, n, BlockHeader.large_size(h))
        n = RawOut.append(buf.to_unsafe, n, " flags 0x")
        n = RawOut.append_hex(buf.to_unsafe, n, BlockHeader.large_flags(h).to_u64)
        n = RawOut.append(buf.to_unsafe, n, on_cycle ? "; the block in hand is on it" : "; the block in hand is not on it")
      end
      n = RawOut.append(buf.to_unsafe, n, ". cached twice ")
      n = RawOut.append_u64(buf.to_unsafe, n, @large_cached_twice)
      n = RawOut.append(buf.to_unsafe, n, ", taken USED ")
      n = RawOut.append_u64(buf.to_unsafe, n, @large_taken_used)
      n = RawOut.append(buf.to_unsafe, n, ", cached by sweep ")
      n = RawOut.append_u64(buf.to_unsafe, n, @large_cached_by_sweep)
      n = RawOut.append(buf.to_unsafe, n, " / by free ")
      n = RawOut.append_u64(buf.to_unsafe, n, @large_cached_by_free)
      n = RawOut.append(buf.to_unsafe, n, @pending_large_cache.null? ? ", no sweep queue pending\n" : ", a sweep queue pending\n")
      RawOut.flush(buf.to_unsafe, n)
      LibC.abort
    end

    # Exact mapped-size match only — never reuse a fatter VMA for a smaller need
    # (that pinned live RSS for the oversized mapping until the object died).
    # *freed_only*: only a chunk the program freed (`ChunkHeader.freed?`).
    private def take_large_free(mapped_need : UInt64, freed_only : Bool = false) : Void*?
      b = self.class.large_bucket(mapped_need)
      prev = Pointer(Void).null
      user = @large_freelists[b]
      while user
        header = BlockHeader.large_header_from_user(user)
        chunk = ChunkHeader.from_large_header(header)
        nxt = header.value.next_free
        if chunk.value.mapped_bytes == mapped_need && (!freed_only || ChunkHeader.freed?(chunk))
          ChunkHeader.set_freed(chunk, false)
          # A bucket chain should only ever hold FREE blocks. A USED one means
          # the block was handed out already and something put it back, or
          # never took it off.
          @large_taken_used &+= 1 unless BlockHeader.free_large?(header)
          if prev.null?
            @large_freelists[b] = nxt
          else
            ph = BlockHeader.large_header_from_user(prev)
            pv = ph.value
            pv.next_free = nxt
            ph.value = pv
          end
          mapped = chunk.value.mapped_bytes
          free_bytes_sub(mapped)
          @large_free_bytes = sat_sub(@large_free_bytes, mapped)
          large_hits_add(1_u64)
          return user
        end
        prev = user
        user = nxt
      end
      nil
    end

    # Unmap a detached chain (linked by `next_free`). Caller holds
    # `@alloc_lock`, which is what keeps a flush walk from starting underneath.
    protected def release_large_chain(chain : Void*) : Nil
      user = chain
      while user
        header = BlockHeader.large_header_from_user(user)
        chunk = ChunkHeader.from_large_header(header)
        nxt = header.value.next_free
        mapped = chunk.value.mapped_bytes
        base = chunk.as(Void*).address
        unless guard_release(base, mapped, GUARD_KIND_LARGE) ||
               refuse_live_release(base, mapped, GUARD_KIND_LARGE) ||
               quarantine_release(base, mapped)
          Gcry.os_unmap(chunk.as(Void*), mapped.to_u64)
        end
        user = nxt
      end
    end

    # Splice a detached chain (linked by `next_free`) onto the pending-release
    # queue. Caller holds `@alloc_lock`.
    # `GCRY_TRACE_LARGE=1`. Raw `write(2)`: this runs on the allocation path and
    # must not allocate.
    # *recycled*: mapped bytes of the cached chunk resized into this one.
    # *reserved*: the address space reserved from its base, if any.
    private def trace_large_map(chunk : ChunkHeader*, mapped : UInt64, payload : UInt64, recycled : UInt64,
                                reserved : UInt64 = 0_u64) : Nil
      return if chunk.null?
      buf = uninitialized UInt8[RawOut::LIMIT]
      p = buf.to_unsafe
      len = RawOut.append(p, 0, "gcry: large map base=0x")
      len = RawOut.append_hex(p, len, chunk.as(Void*).address)
      len = RawOut.append(p, len, " mapped=")
      len = RawOut.append_u64(p, len, mapped)
      len = RawOut.append(p, len, " payload=")
      len = RawOut.append_u64(p, len, payload)
      len = RawOut.append(p, len, " coll=")
      len = RawOut.append_u64(p, len, @collections)
      if recycled > 0_u64
        len = RawOut.append(p, len, " recycled=")
        len = RawOut.append_u64(p, len, recycled)
      end
      if reserved > 0_u64
        len = RawOut.append(p, len, " reserved=")
        len = RawOut.append_u64(p, len, reserved)
      end
      len = RawOut.append(p, len, "\n")
      RawOut.flush(p, len)
    end

    # `GCRY_TRACE_LARGE=1` for a block `grow_large` grew where it stands: its
    # extent before and after, and the size it grew to.
    private def trace_large_grow(chunk : ChunkHeader*, old_mapped : UInt64, payload : UInt64) : Nil
      buf = uninitialized UInt8[RawOut::LIMIT]
      p = buf.to_unsafe
      len = RawOut.append(p, 0, "gcry: large grow base=0x")
      len = RawOut.append_hex(p, len, chunk.as(Void*).address)
      len = RawOut.append(p, len, " mapped=")
      len = RawOut.append_u64(p, len, old_mapped)
      len = RawOut.append(p, len, "->")
      len = RawOut.append_u64(p, len, chunk.value.mapped_bytes)
      len = RawOut.append(p, len, " payload=")
      len = RawOut.append_u64(p, len, payload)
      len = RawOut.append(p, len, " coll=")
      len = RawOut.append_u64(p, len, @collections)
      len = RawOut.append(p, len, "\n")
      RawOut.flush(p, len)
    end

    private def queue_large_release(chain : Void*) : Nil
      user = chain
      while user
        header = BlockHeader.large_header_from_user(user)
        chunk = ChunkHeader.from_large_header(header)
        nxt = header.value.next_free
        hv = header.value
        hv.next_free = @pending_large_release
        header.value = hv
        @pending_large_release = user
        @pending_large_release_bytes += chunk.value.mapped_bytes
        user = nxt
      end
    end

    # Munmap cached large objects until @large_free_bytes <= *limit*.
    # Call outside STW — munmap of many VMAs is slow on Linux.
    # Hard-capped by LARGE_CACHE_LIMIT even if retain is set higher.
    # Detach under `@alloc_lock`, unmap outside it.
    #
    # This used to do both without the lock, while `alloc_large` →
    # `take_large_free` walks the very same `@large_freelists` **holding**
    # `@alloc_lock`. So an allocating thread could take a chunk off the list and
    # hand it to the mutator while a peer trimming the cache walked past the
    # same entry and `munmap`ed it: a live buffer, just issued, unmapped under
    # its owner. That is the acikturkiye use-after-free — a 69 632-byte large
    # chunk released by this path with the write landing in the same collection
    # cycle, in a run where `GCRY_MARK_AUDIT` reported no missing heap edge and
    # `GCRY_SOUND=1` changed nothing, because the mark was never the problem
    # (`bench/log/linux/2026-08-23-acik-crash/FINDINGS.md`).
    #
    # The list mutation is serialised now; the syscalls still are not, which is
    # the property the old comment was protecting — `munmap` of many VMAs is
    # slow on Linux and holding the allocator across it would stall every
    # mutator. Same shape as the empty-chunk path: decide under the lock, tear
    # down after it.
    #
    # `GCRY_TRIM_UNLOCKED=1` restores the old behaviour for the gate.
    def trim_large_cache(limit : UInt64 = @large_cache_retain, defer : Bool = true,
                         cap : UInt64 = LARGE_CACHE_LIMIT) : Nil
      effective = limit > cap ? cap : limit
      return if @large_free_bytes <= effective

      # Bounded like `cache_large_chunk`'s walk: every entry is an indexed
      # chunk, so a walk longer than twice the index has gone round a cycle,
      # and a report says more than a spin. Defensive. The 900 s `pattern_fuzz`
      # stalls under this call were not a cycle but `unlink_chunk`'s O(n) walk
      # over a list that retention had grown to 30 000+ chunks
      # (`bench/log/linux/2026-10-01-large-free-quadratic/`).
      walk_limit = @chunk_index_count.to_u64 &* 2 &+ 64

      if @trim_unlocked
        # A faithful control has to reproduce the *interleaving*, not just the
        # missing lock: the original unmapped each chunk while still walking the
        # list, so a peer inside `take_large_free` could take an entry that was
        # about to be torn down. Detaching everything first and unmapping after
        # narrows that window even without the lock — the first version of this
        # control did exactly that and produced 0 of 24, which said nothing.
        b = LARGE_FREE_BUCKETS - 1
        while b >= 0 && @large_free_bytes > effective
          user = @large_freelists[b]
          while user && @large_free_bytes > effective
            header = BlockHeader.large_header_from_user(user)
            chunk = ChunkHeader.from_large_header(header)
            nxt = header.value.next_free
            @large_freelists[b] = nxt
            mapped = chunk.value.mapped_bytes
            unlink_chunk(chunk)
            heap_size_sub(mapped)
            free_bytes_sub(mapped)
            @large_free_bytes = sat_sub(@large_free_bytes, mapped)
            @large_mapped_bytes = sat_sub(@large_mapped_bytes, mapped)
            @unmapped_bytes += mapped
            unless guard_release(chunk.as(Void*).address, mapped, GUARD_KIND_LARGE)
              Gcry.os_unmap(chunk.as(Void*), mapped.to_u64)
            end
            user = nxt
          end
          b -= 1
        end
        update_heap_bounds_after_unmap
        return
      end

      # A method, not a closure: a closure's context is a heap allocation, and
      # `allocate` trims (`@large_recycle_budget`).
      #
      # And nothing at all while the after-world sweep rebuilds `@chunks` from
      # its walk (`@relink_walk`, raised under this lock before the walk reads
      # the head and lowered once the rebuild is published). The rebuild puts
      # every chunk the walk reaches into `kept` and cannot see an unlink, so a
      # chunk detached here mid-walk went back on the list — out of the index,
      # queued for release, and then unmapped by `flush_pending_large_release`
      # while still listed: the next walker read its header and faulted, in
      # `bitmap_pool_candidate?` at chunk+0x10, every time a `GC.free` landed
      # in that window (`make chunk-list-drift`, its window-free arm). Queueing
      # the unmap, below, is enough for the walks that only read; a rebuild
      # needs the list to hold still. Postponed, not lost: the next free or
      # allocation over budget trims, and so does the collector after its
      # walks. Only a relinking sweep — a collection that latched one mutator —
      # with a second thread freeing gets here.
      declined = false
      detached = with_alloc_lock do
        if @relink_walk
          @relink_trims_declined &+= 1
          declined = true
          Pointer(Void).null
        else
          detach_large_cache(effective, walk_limit)
        end
      end
      return if declined

      # Off the list and out of the index, but for a mutator that is as far as
      # it goes. After `start_world` the collector walks `@chunks` in the three
      # `flush_pending_*` passes holding no lock, reading — and, in the
      # mostly-empty pass, writing — each chunk's header before it looks at any
      # flag. A mutator that unmaps one of those chunks mid-walk is a use after
      # free at best; at worst the walk's `madvise(MADV_DONTNEED)`, computed
      # from a header the kernel has already reissued to somebody else's
      # `mmap`, zeroes live memory with nothing to show for it.
      #
      # So a mutator releases only when it can see that no walk is in flight,
      # and queues for the collector when one is. Deferring *unconditionally*
      # is not an option: the queue then drains once per collection, and a
      # `GC.free` loop parks gigabytes of detached-but-mapped chunks until the
      # next one — measured as a null `mmap` and a fault at 0x18.
      #
      # `defer: false` is for the collector's own trims, which run outside the
      # walks by construction and can keep their syscalls off the lock.
      if defer && !@trim_immediate
        deferred = false
        with_alloc_lock do
          if @live_chunk_walk
            @live_walk_queued &+= 1
            queue_large_release(detached)
            deferred = true
          else
            @live_walk_direct &+= 1
            release_large_chain(detached)
          end
        end
        if deferred
          return
        else
          with_alloc_lock { update_heap_bounds_after_unmap }
          return
        end
      end

      # Nothing can hand these out now.
      user = detached
      while user
        header = BlockHeader.large_header_from_user(user)
        chunk = ChunkHeader.from_large_header(header)
        nxt = header.value.next_free
        mapped = chunk.value.mapped_bytes
        base = chunk.as(Void*).address
        unless guard_release(base, mapped, GUARD_KIND_LARGE) ||
               refuse_live_release(base, mapped, GUARD_KIND_LARGE) ||
               quarantine_release(base, mapped)
          Gcry.os_unmap(chunk.as(Void*), mapped.to_u64)
        end
        user = nxt
      end
      # Also under the lock: it walks the chunk list and rewrites `@heap_min` /
      # `@heap_max`, which `find_block` reads to decide whether an address is
      # ours at all. Unsynchronised, a peer mapping or unmapping a chunk during
      # the walk leaves those bounds describing a heap that no longer exists.
      # Serialising the detach alone left `make large-cache-race` failing 2 of 5
      # on the locked arm; with this it is 0.
      if @trim_unlocked
        update_heap_bounds_after_unmap
      else
        with_alloc_lock { update_heap_bounds_after_unmap }
      end
    end

    # Off the buckets, the list and the index, largest bucket first, until
    # `@large_free_bytes <= effective`: the chain of users (`next_free`) for
    # `trim_large_cache` to release. Caller holds `@alloc_lock`.
    private def detach_large_cache(effective : UInt64, walk_limit : UInt64) : Void*
      detached = Pointer(Void).null # chain of users, linked by next_free
      detached_count = 0
      b = LARGE_FREE_BUCKETS - 1
      steps = 0_u64
      while b >= 0 && @large_free_bytes > effective
        user = @large_freelists[b]
        while user && @large_free_bytes > effective
          steps &+= 1
          report_large_bucket_cycle(b, user, walk_limit, "trimming") if steps > walk_limit
          header = BlockHeader.large_header_from_user(user)
          chunk = ChunkHeader.from_large_header(header)
          nxt = header.value.next_free
          @large_freelists[b] = nxt
          mapped = chunk.value.mapped_bytes
          heap_size_sub(mapped)
          free_bytes_sub(mapped)
          @large_free_bytes = sat_sub(@large_free_bytes, mapped)
          @large_mapped_bytes = sat_sub(@large_mapped_bytes, mapped)
          @unmapped_bytes += mapped
          hv = header.value
          hv.next_free = detached
          header.value = hv
          detached = user
          detached_count += 1
          user = nxt
        end
        b -= 1
      end
      unlink_detached_large(detached, detached_count)
      detached
    end

    # Release the cached chunks whose pages a `realloc` moved out
    # (`ChunkHeader.moved?`). Nothing recycles them, and left in the cache
    # they would count toward `@large_recycle_budget` as memory that is not
    # resident. The collector's, after the walks; their pages are gone, so the
    # unmaps are cheap enough to run under `@alloc_lock`.
    protected def release_moved_large : Nil
      with_alloc_lock do
        detached = Pointer(Void).null
        count = 0
        LARGE_FREE_BUCKETS.times do |b|
          prev = Pointer(Void).null
          user = @large_freelists[b]
          while user
            header = BlockHeader.large_header_from_user(user)
            chunk = ChunkHeader.from_large_header(header)
            nxt = header.value.next_free
            if ChunkHeader.moved?(chunk)
              if prev.null?
                @large_freelists[b] = nxt
              else
                ph = BlockHeader.large_header_from_user(prev)
                pv = ph.value
                pv.next_free = nxt
                ph.value = pv
              end
              mapped = chunk.value.mapped_bytes
              heap_size_sub(mapped)
              free_bytes_sub(mapped)
              @large_free_bytes = sat_sub(@large_free_bytes, mapped)
              @large_mapped_bytes = sat_sub(@large_mapped_bytes, mapped)
              @unmapped_bytes += mapped
              hv = header.value
              hv.next_free = detached
              header.value = hv
              detached = user
              count += 1
            else
              prev = user
            end
            user = nxt
          end
        end
        unless detached.null?
          unlink_detached_large(detached, count)
          release_large_chain(detached)
          update_heap_bounds_after_unmap
        end
      end
    end

    # Size-class mapped bytes (heap_size minus large VMAs).
    def small_mapped_bytes : UInt64
      size = heap_size
      size >= @large_mapped_bytes ? size - @large_mapped_bytes : 0_u64
    end

    # Freelist bytes in size-class chunks (excludes large freelist).
    def small_free_bytes : UInt64
      fb = @free_bytes.get
      fb >= @large_free_bytes ? fb - @large_free_bytes : 0_u64
    end

    # Null on failure, and **never a raise**: every caller holds a
    # non-reentrant `Crystal::SpinLock` across this call — `alloc_large` inside
    # `with_alloc_lock`, `refill_size_class` inside the size-class freelist
    # lock — and in Crystal `raise` allocates. It builds a `CallStack`, which
    # is an `Array`, which goes straight back into `allocate` and takes the
    # very lock this thread is holding. Measured under `ulimit -v`: **5 of 5**
    # children spinning at 100% CPU forever, `SpinLock#lock` under
    # `CallStack#unwind` under `raise` under `map_chunk`, with no output and no
    # OOM error. An emergency collection from here is the same mistake one step
    # further on — the after-world sweep takes `freelist_lock_ptr(class_index)`
    # and `flush_pending_large_release` opens with `with_alloc_lock` — and it
    # used to live right here, excluded only for TLAB although the TLAB-off
    # refill holds a freelist lock just the same.
    #
    # So: fail quietly, let the caller unwind out of its lock, and leave both
    # the collection and the raise to the allocation entry points, where no
    # allocator lock is held. `alloc_old_small` already states the rule at its
    # own tight-grow collect: never collect under the freelist lock. The rule
    # covers the chunk index's own `malloc` too (`index_reserve`): a failure
    # anywhere in here publishes nothing and keeps no mapping it made.
    # *at*: memory already mapped for this chunk (the out-of-memory reserve, a
    # recycled large mapping, a split tail); null maps a fresh one. A failure
    # leaves *at* mapped and the caller's.
    private def map_chunk(bytes : UInt64, size_class : UInt32, flags : UInt32 = 0_u32,
                          at : Void* = Pointer(Void).null) : ChunkHeader*
      ptr = at.null? ? mmap_anonymous(bytes) : at
      return Pointer(ChunkHeader).null if Gcry.mmap_failed?(ptr)

      # Linux: disable THP on GC-managed mmaps. THP can inflate RSS by
      # rounding 128 KiB chunks up to 2 MiB huge pages — madvise on a
      # partially-filled huge page does not reclaim the full 2 MiB even
      # when only 4 KiB is live. Base pages let MADV_DONTNEED / MADV_COLD
      # reclaim at 4 KiB granularity, keeping RSS proportional to the
      # live object set.
      {% if flag?(:linux) %}
        LibC.madvise(ptr, LibC::SizeT.new(bytes),
          @hugepages ? Platform::MADV_HUGEPAGE : Platform::MADV_NOHUGEPAGE)
      {% end %}
      {% if flag?(:linux) %}
        # Fault a fresh size-class chunk in with one call once the heap is
        # past `POPULATE_MIN_HEAP`: its cursor is about to write every block,
        # and 32 separate first-touch faults cost more than one
        # `MADV_POPULATE_WRITE` (Linux 5.14+; an older kernel returns EINVAL
        # and the pages fault in as before). The same faults, half the system
        # time on JsonParsePure: −5% wall there and −3% on Primes, peak RSS
        # +1%. Below the floor a chunk may stay mostly empty, so a small heap
        # (Kemal, Binarytrees: +14% RSS when populated) is left alone, and so
        # is a large object, whose tail an `IO::Memory` or `Array` may never
        # write (JsonParseSerializable +15% RSS, JsonGenerate +11%)
        # (`bench/log/linux/2026-10-05-alloc-storm-mark/`).
        if at.null? && size_class != UInt32::MAX && heap_size >= POPULATE_MIN_HEAP
          LibC.madvise(ptr, LibC::SizeT.new(bytes), Platform::MADV_POPULATE_WRITE)
        end
      {% end %}

      chunk = ptr.as(ChunkHeader*)

      # Carve the metadata region. `mmap` hands back zeroed pages, so both
      # bitmaps start clear with no work — a chunk is born with nothing marked
      # and nothing occupied, which is exactly right.
      #
      # Large chunks never get one: they hold a single object, so there is
      # nothing to amortise, and their layout is fixed instead
      # (`ChunkHeader.large_header_offset`, `ChunkHeader.large_data_offset`).
      bitmap_words = 0_u32
      # Large chunks: `ChunkHeader.large_data_offset`, not bare `ChunkHeader::SIZE`.
      #
      # Under headerless the large block's header is reserved *between* the
      # ChunkHeader and the object, so `data_start` sits 16 bytes further on.
      # Hardcoding `ChunkHeader::SIZE` here put the header slot and the object at
      # the same address, and the first `set_mark_large` wrote the mark
      # generation straight into the object's second word — two bytes at
      # `user+4`, which is exactly the corruption this chased.
      #
      # The header sits at `ChunkHeader.large_header_offset` in both builds,
      # behind the back-link slot (`ChunkHeader::LARGE_LINK_BYTES`), and every
      # site that recovers a chunk from it uses `ChunkHeader.from_large_header`
      # — it is `data_start` that differs between the builds, not the header.
      data_offset = if size_class == UInt32::MAX
                      # Where the chunk's *data* begins, which is not the same
                      # as where its object begins. With headers in front,
                      # `data_start` IS the block header (offset 48) and the
                      # object follows it. Under headerless the header is
                      # reserved between them, so data_start is the object at
                      # offset 64. `large_data_offset` is the chunk-to-object
                      # distance — 64 in both builds — and is what sizes the
                      # mapping; this is the field, and it differs.
                      {% if !flag?(:gcry_block_headers) %}
                        ChunkHeader.large_data_offset.to_u32
                      {% else %}
                        ChunkHeader.large_header_offset.to_u32
                      {% end %}
                    else
                      ChunkHeader::SIZE.to_u32
                    end
      if @bitmap_marks && size_class != UInt32::MAX &&
         size_class < SIZE_CLASS_COUNT.to_u32
        bitmap_words, data_offset =
          Heap.chunk_geometry(@block_bytes[size_class.to_i32], bytes, true)
      end

      # Prepend and index-insert under the **one** lock that guards `@chunks`.
      #
      # This list used to be mutated under two: `unlink_chunk` holds
      # `@alloc_lock`, and this path reaches here from `refill_size_class`
      # holding only the size-class freelist lock. A prepend interleaved with
      # an unlink can leave the unlinked chunk reachable through `next` — the
      # predecessor search reads a head that changes under it — and the chunk
      # is then unmapped while still on the list. Every later walker
      # dereferences freed memory; `large_cache_race` children die on the
      # chunk's own base with `update_heap_bounds_after_unmap` on the stack
      # (`bench/log/linux/2026-08-25-aarch64-large-cache-locked-arm`).
      #
      # A lock of its own, not `@alloc_lock` and not `@index_lock`. Not
      # `@alloc_lock`: the large path already holds it across `alloc_large` →
      # `map_chunk` and the spinlock is not reentrant. Not `@index_lock`: the
      # unlink walks the list to find a predecessor, and holding the index lock
      # across that starves every `chunk_containing` — measured as a Darwin job
      # going from 1m50s to a 20-minute timeout. Order is list → index.
      published = @chunk_list_lock.sync do
        # Before the header, the list and the radix table: past this point
        # nothing can fail, and short of it nothing has been written.
        next false unless index_reserve(chunk)
        # The denominator for the chunk-list divergence rate. A chunk is
        # stranded off `@chunks` only by a prepend that races the sweep's
        # walk, so the event scales with *mappings*, not with uptime or
        # collections: a heap that has reached its working size stops mapping
        # and stops losing. Free beside an mmap.
        @chunks_mapped &+= 1
        head = @chunks
        # Research only (`chunk_publish_hook`): a thread parked between its
        # head read and its head store, which is where a stop that freezes it
        # leaves the list mid-prepend.
        if hook = @chunk_publish_hook
          hook.call
        end
        chunk.value = ChunkHeader.new(head, bytes, size_class, flags, data_offset, bitmap_words)
        # The new head has nothing in front of it, and the old head now has
        # this chunk (`ChunkHeader.large_prev`). A recycled or split mapping
        # (*at*) carries a stale word in the slot, so it is written either way.
        ChunkHeader.set_back_link(chunk, Pointer(ChunkHeader).null)
        ChunkHeader.set_back_link(head, chunk)
        # In flight from here until the index has it, and whose
        # (`@chunk_publishing`). The publisher first: the release store
        # publishes it with the chunk.
        @chunk_publisher = (t = Thread.current?) ? t.object_id : 0_u64
        Atomic::Ops.store(pointerof(@chunk_publishing), chunk, :release, true)
        # Release store: the in-STW sweep and `each_chunk` walk this list
        # unlocked, and a mutator can be suspended between these two stores.
        # Frozen in SOURCE order the new chunk is merely invisible (it holds
        # nothing live yet), and *head* is still the head when it resumes:
        # the in-stop sweep does not relink the list while this lock is held
        # (`Heap#sweep`, `stop_sweep_relinks_declined`). Before it checked,
        # the store below put `@chunks` in front of a head the rebuild had
        # made the tail, and every other chunk fell off the list. But
        # nothing except this fence stops the compiler
        # sinking the header init past the head publish, and a frozen thread
        # between the REORDERED stores hands the walker an uninitialised
        # `next`. Same discipline as `index_insert_locked`'s count store.
        Atomic::Ops.store(pointerof(@chunks), chunk, :release, true)
        index_insert(chunk)
        # Release: a reader that sees null sees the index entry with it.
        Atomic::Ops.store(pointerof(@chunk_publishing), Pointer(ChunkHeader).null, :release, true)
        @chunk_publisher = 0_u64
        true
      end
      unless published
        # Nothing names the mapping, and no mapping was recorded against its
        # base (`note_map_base` is below), so it goes straight back.
        Gcry.os_unmap(ptr, bytes) if at.null?
        return Pointer(ChunkHeader).null
      end
      size = heap_size_add(bytes)
      # A compare-and-set: for a size-class chunk this runs under the class
      # lock only, beside the large paths and the collector's reset.
      large_budget_sub(bytes) if at.null?
      @large_mapped_bytes += bytes if size_class == UInt32::MAX
      CrystalTrace.heap_resize(self, size)
      if hook = @heap_resize_hook
        hook.call(size)
      end
      # Inline insert into sorted chunk index. Under TLAB MT this is called
      # from refill_size_class which already holds the size-class freelist
      # lock (via with_freelist_lock), so index_insert is serialised per class.
      # Under Boehm (library
      # heap) there is no contention.
      # `index_insert` invalidates the last-chunk cache **under `@index_lock`**.
      # A second `invalidate_chunk_cache` used to follow it here, outside the
      # lock — an unsynchronised `@last_chunk_idx = -1` on the path every
      # allocating thread takes when it maps a chunk, and the write the read in
      # `chunk_containing_unlocked` used to race. Restored only by the knob that
      # restores that read, so the gate has both halves of the old behaviour.
      invalidate_chunk_cache if @index_cache_unchecked
      note_mapped(chunk)
      # Cancel side must be armed wherever the record side is
      # (`guard_release` records under `@release_ledger || @unmap_guard`).
      # Gated on the ledger alone it recorded releases it never cancelled, so
      # every legal reuse of a base made the *next* release of that base look
      # like a double release: 21 of 24 children under `GCRY_UNMAP_GUARD=1`,
      # a reading with no defect behind it.
      note_map_base(ptr.address) if @release_ledger || @unmap_guard
      chunk
    end

    # Every heap mapping is kept off the 4 GiB boundaries (`Gcry.os_map_placed`):
    # a half-overwritten stack word names the boundary, and a block covering
    # it would be kept by that word. Size-class chunks too, not only large
    # ones: a dead small object there (an `IO::Memory`) keeps its buffer.
    private def mmap_anonymous(bytes : UInt64) : Void*
      Gcry.os_map_placed(bytes)
    end

    # Calls of `unlink_chunk`, and the steps their predecessor searches
    # walked down `@chunks`. A large chunk's back-link names its predecessor
    # (`ChunkHeader.large_prev`), so the search walks only when the link
    # cannot vouch for it (`back_linked_predecessor_locked`); before the link
    # it walked to every target, as deep as the target sat.
    # `process_spec/regression/71_large_unlink_walks_nothing_spec.cr` reads
    # both.
    getter chunk_unlinks : UInt64 = 0_u64
    getter unlink_walk_steps : UInt64 = 0_u64

    # Large chunks on `@chunks` whose back-link does not name the chunk in
    # front of them (`ChunkHeader.large_prev`). Zero while every list store
    # keeps the links. `unlink_chunk` checks a link before it trusts it, so
    # a wrong one costs a walk rather than the list; this is what says one
    # was wrong. A walk of the list under its lock, for gates and specs
    # (`make chunk-list-drift`, `process_spec/regression/71`).
    def chunk_back_link_faults : UInt64
      faults = 0_u64
      @chunk_list_lock.sync do
        # Bounded like `unlink_chunk`'s walk.
        limit = @chunk_index_count.to_u64 &* 2 &+ 64
        steps = 0_u64
        prev = Pointer(ChunkHeader).null
        c = @chunks
        while c && steps <= limit
          faults &+= 1 if ChunkHeader.large?(c) && ChunkHeader.large_prev(c) != prev
          prev = c
          c = c.value.next
          steps &+= 1
        end
      end
      faults
    end

    protected def unlink_chunk(target : ChunkHeader*) : Nil
      # Index removal and the list surgery in one section, for the reason
      # `map_chunk` spells out: the predecessor search reads `@chunks` and
      # every `next` along it, and a concurrent prepend under a *different*
      # lock can move the head out from under it. The search then walks a list
      # the target is no longer on, finds no predecessor, and returns having
      # removed the chunk from the index but **not** from the list — after
      # which the caller unmaps it and the next walker faults.
      @chunk_list_lock.sync do
        @chunk_unlinks &+= 1
        # `index_remove`, with the back-link's check in the same section: the
        # check reads the index and, if the chunk the link names is in it,
        # that chunk's `next`.
        prev = Pointer(ChunkHeader).null
        note_index_lock_section
        StwWatchdog.note_index_lock_wait(target.address)
        @index_lock.sync do
          index_remove_locked(target)
          prev = back_linked_predecessor_locked(target)
        end
        StwWatchdog.note_index_lock_done
        if @chunks == target
          @chunks = target.value.next
          ChunkHeader.set_back_link(@chunks, Pointer(ChunkHeader).null)
        else
          if prev.null?
            c = @chunks
            # Every chunk on the list is indexed, so a walk more than twice the
            # index long (slack for chunks mid-flight) has gone round a cycle.
            # It did once — `pattern_fuzz` seed 20102, spinning here for 900 s
            # with every other thread asleep (campaign-036, 2026-09-29) — and a
            # spin says nothing about how the cycle formed. Stop and name it.
            limit = @chunk_index_count.to_u64 &* 2 &+ 64
            steps = 0_u64
            while c
              if c.value.next == target
                prev = c
                break
              end
              c = c.value.next
              steps &+= 1
              report_chunk_list_cycle(target, limit) if steps > limit
            end
            @unlink_walk_steps &+= steps
          end
          # Flags are updated under the class lock. A whole-header copy
          # here could overwrite a concurrent cursor/dormant flag change.
          ChunkHeader.link(prev, target.value.next) unless prev.null?
        end
      end
    end

    # *target*'s predecessor on `@chunks` as its back-link names it
    # (`ChunkHeader.large_prev`), or null when the link cannot vouch for it
    # and the caller must search. Caller holds `@chunk_list_lock` and
    # `@index_lock`, and *target* is on the list.
    #
    # Every list store keeps the link, so it names the wrong chunk only where
    # the list's own `next`s are already in question: the
    # `GCRY_TRIM_UNLOCKED` control unlinking under the after-world rebuild.
    # (A writer frozen inside its locked section while an in-STW sweep
    # relinked was the other until the sweep stopped relinking under one,
    # `Heap#sweep`.)
    # The chunk a wrong link names may since have been unmapped, so the link
    # is checked before it is followed. The chunk must be in the index:
    # nothing unmaps an indexed chunk without taking it out under
    # `@index_lock` first, and the caller holds that, so its `next` can be
    # read. And that `next` must be *target*. A chunk off the list is out of
    # the index — `unlink_chunk` and `unlink_detached_large` take it out of
    # both in one `@chunk_list_lock` section — or is one the sweep dropped
    # into its release queue, whose `next` names only chunks queued with it
    # until the flush takes them out of the index. So an indexed chunk whose
    # `next` is a listed chunk is that chunk's predecessor on the list.
    private def back_linked_predecessor_locked(target : ChunkHeader*) : ChunkHeader*
      none = Pointer(ChunkHeader).null
      return none unless ChunkHeader.large?(target)
      prev = ChunkHeader.large_prev(target)
      return none if prev.null?
      return none unless indexed_locked?(prev)
      prev.value.next == target ? prev : none
    end

    # Take a trim's detached large chunks (a `next_free` chain of users) off
    # the chunk list and out of the index.
    #
    # One at a time, `unlink_chunk` shifts the sorted index down by one per
    # chunk, and before back-links it also walked the list from the head for
    # each chunk's predecessor: O(k·n) for k chunks among n. A collection
    # whose sweep frees k large objects trims all k, holding `@alloc_lock`,
    # so every allocating mutator waited on it: 2.3 s of `GC.collect` with
    # 40 000 large objects live and 5 000 dying (2026-10-03). Here the k
    # chunks are flagged, then the index is compacted in one pass and the
    # list in one pass, O(n + k). One chunk keeps `unlink_chunk`, which finds
    # the predecessor by the chunk's back-link.
    #
    # The lock order is `unlink_chunk`'s: list, then index.
    private def unlink_detached_large(chain : Void*, count : Int32) : Nil
      return if chain.null?
      if count == 1
        header = BlockHeader.large_header_from_user(chain)
        unlink_chunk(ChunkHeader.from_large_header(header))
        return
      end
      first = Pointer(ChunkHeader).null
      user = chain
      while user
        header = BlockHeader.large_header_from_user(user)
        chunk = ChunkHeader.from_large_header(header)
        first = chunk if first.null?
        ChunkHeader.set_unlinking(chunk)
        user = header.value.next_free
      end
      @chunk_list_lock.sync do
        note_index_lock_section
        StwWatchdog.note_index_lock_wait(first.address)
        @index_lock.sync do
          invalidate_chunk_cache
          user = chain
          while user
            header = BlockHeader.large_header_from_user(user)
            chunk = ChunkHeader.from_large_header(header)
            radix_remove(chunk)
            user = header.value.next_free
          end
          kept = 0
          i = 0
          n = @chunk_index_count
          while i < n
            c = (@chunk_index + i).value
            unless ChunkHeader.unlinking?(c)
              (@chunk_index + kept).value = c if kept != i
              kept += 1
            end
            i += 1
          end
          @chunk_index_count = kept
        end
        StwWatchdog.note_index_lock_done

        limit = @chunk_index_count.to_u64 &* 2 &+ count.to_u64 &* 2 &+ 64
        removed = 0
        steps = 0_u64
        prev = Pointer(ChunkHeader).null
        c = @chunks
        while c && removed < count
          nxt = c.value.next
          if ChunkHeader.unlinking?(c)
            if prev.null?
              @chunks = nxt
              ChunkHeader.set_back_link(nxt, Pointer(ChunkHeader).null)
            else
              ChunkHeader.link(prev, nxt)
            end
            removed += 1
          else
            prev = c
          end
          c = nxt
          steps &+= 1
          report_chunk_list_cycle(first, limit) if steps > limit
        end
      end
    end

    # The chunk list has a cycle (`unlink_chunk`'s walk passed *limit*).
    # Floyd from the head, bounded, then one line naming where the cycle
    # starts and how long it is, and the chunk there — a chunk linked in twice
    # is the likely shape, and its flags say which path linked it. Aborts: the
    # list cannot be repaired from here, and the alternative is the spin.
    private def report_chunk_list_cycle(target : ChunkHeader*, limit : UInt64) : NoReturn
      head = @chunks
      slow = head
      fast = head
      met = false
      i = 0_u64
      while fast && fast.value.next && i <= limit
        slow = slow.value.next
        fast = fast.value.next.value.next
        i &+= 1
        if slow == fast
          met = true
          break
        end
      end
      start = Pointer(ChunkHeader).null
      length = 0_u64
      tail = 0_u64
      if met
        start = head
        while start != slow && tail <= limit
          start = start.value.next
          slow = slow.value.next
          tail &+= 1
        end
        c = start.value.next
        length = 1_u64
        while c != start && length <= limit
          c = c.value.next
          length &+= 1
        end
      end
      buf = uninitialized UInt8[RawOut::LIMIT]
      n = RawOut.append(buf.to_unsafe, 0, "gcry: FATAL chunk list cycle while unlinking 0x")
      n = RawOut.append_hex(buf.to_unsafe, n, target.address)
      n = RawOut.append(buf.to_unsafe, n, " (")
      n = RawOut.append_u64(buf.to_unsafe, n, @chunk_index_count.to_u64)
      n = RawOut.append(buf.to_unsafe, n, " indexed): ")
      if start.null?
        n = RawOut.append(buf.to_unsafe, n, "no cycle from the head, so the walk was longer than the index — a listed chunk that is not indexed\n")
      else
        n = RawOut.append(buf.to_unsafe, n, "enters at 0x")
        n = RawOut.append_hex(buf.to_unsafe, n, start.address)
        n = RawOut.append(buf.to_unsafe, n, " after ")
        n = RawOut.append_u64(buf.to_unsafe, n, tail)
        n = RawOut.append(buf.to_unsafe, n, " from the head, length ")
        n = RawOut.append_u64(buf.to_unsafe, n, length)
        n = RawOut.append(buf.to_unsafe, n, "; that chunk: mapped ")
        n = RawOut.append_u64(buf.to_unsafe, n, start.value.mapped_bytes)
        n = RawOut.append(buf.to_unsafe, n, " size_class ")
        n = RawOut.append_u64(buf.to_unsafe, n, start.value.size_class.to_u64)
        n = RawOut.append(buf.to_unsafe, n, " flags 0x")
        n = RawOut.append_hex(buf.to_unsafe, n, start.value.flags.to_u64)
        n = RawOut.append(buf.to_unsafe, n, start == target ? " (the target itself)\n" : "\n")
      end
      RawOut.flush(buf.to_unsafe, n)
      LibC.abort
    end

    # Small-allocation searches hold their class lock, but trim holds the
    # alloc lock. Neither protects a walk past an unrelated large chunk.
    # Keep list removal excluded until the last dereference. Callbacks must
    # not acquire alloc/class locks: lock order is class -> alloc -> list ->
    # index. A stopped-world caller must not wait on a suspended lock owner.
    private def with_chunk_list_for_allocation(&) : Nil
      if @world_stopped
        yield
      else
        @chunk_list_lock.sync { yield }
      end
    end

    # `@chunk_list_lock` if it is free, without waiting: true when this call
    # took it. For the in-stop sweep, which may not wait on a lock a frozen
    # thread can hold and must not relink the list under one (`Heap#sweep`).
    private def try_lock_chunk_list : Bool
      try_lock_spinlock(pointerof(@chunk_list_lock))
    end

    # *lock* if it is free, without waiting: true when this call took it.
    # `Crystal::SpinLock` has no try, so this is its `lock` without the spin,
    # on its one field; the macro check turns a stdlib change to that layout
    # into a compile error rather than a store into the wrong word. Under
    # `-Dwithout_mt` off Windows the lock compiles to nothing and no other
    # thread can hold it.
    protected def try_lock_spinlock(lock : Crystal::SpinLock*) : Bool
      {% if flag?(:without_mt) && !flag?(:win32) %}
        true
      {% else %}
        {% ivars = Crystal::SpinLock.instance_vars %}
        {% unless ivars.size == 1 && ivars[0].name.stringify == "m" && ivars[0].type.stringify == "Atomic(Int32)" %}
          {% raise "Heap#try_lock_spinlock: Crystal::SpinLock is no longer one `@m : Atomic(Int32)`" %}
        {% end %}
        _, ok = Atomic::Ops.cmpxchg(lock.as(Int32*), 0, 1,
          LLVM::AtomicOrdering::SequentiallyConsistent, LLVM::AtomicOrdering::SequentiallyConsistent)
        ok
      {% end %}
    end

    private def each_chunk_for_allocation(& : ChunkHeader* ->) : Nil
      with_chunk_list_for_allocation do
        each_chunk { |chunk| yield chunk }
      end
    end

    # A selected dormant small chunk stays mapped after releasing the list
    # lock: the caller holds its class lock, and dormant chunks are retained
    # by the STW sweep. Release the list lock before the revival takes alloc.
    private def dormant_chunk_for_allocation(index : Int32, nursery : Bool,
                                             atomic : Bool? = nil) : ChunkHeader*?
      each_chunk_for_allocation do |chunk|
        next if ChunkHeader.large?(chunk)
        next unless ChunkHeader.dormant?(chunk)
        next unless chunk.value.size_class == index.to_u32
        next unless ChunkHeader.nursery?(chunk) == nursery
        next if !atomic.nil? && ChunkHeader.atomic?(chunk) != atomic
        return chunk
      end
      nil
    end

    # Public for the invariant checker — walks the chunk linked list.
    def each_chunk(& : ChunkHeader* ->) : Nil
      chunk = @chunks
      while chunk
        yield chunk
        chunk = chunk.value.next
      end
    end

    # Every chunk the **index** knows about, which is the set the marker
    # reaches: `chunk_containing` reads the index, so a chunk in it can have
    # its blocks marked whether or not it is on `@chunks`. Anything that has to
    # cover what the marker can touch — mark clearing above all — walks this
    # rather than the list.
    #
    # The two are the same set in every measurement but one: chunks on the list
    # and not indexed read **0** in every run, while indexed and not listed
    # reads 1 in about 14 (`GCRY_CHUNK_LIST_AUDIT=1`,
    # `bench/log/linux/2026-09-12-writer-frames/FINDINGS.md`). So the index is
    # the superset, and walking it can only cover more.
    #
    # Index entries are always mapped: `unlink_chunk` removes from the index
    # before anything releases the pages, and that ordering is load-bearing
    # here — a walk of stale entries would write into memory the kernel has
    # taken back.
    def each_indexed_chunk(& : ChunkHeader* ->) : Nil
      i = 0
      n = @chunk_index_count
      while i < n
        chunk = (@chunk_index + i).value
        yield chunk unless chunk.null?
        i += 1
      end
    end

    # Public for the invariant checker — returns the head of a size-class freelist.
    def freelist_for(class_index : Int32) : Void*
      return Pointer(Void).null if class_index < 0 || class_index >= SIZE_CLASS_COUNT
      @freelists[class_index]
    end

    # Public for the invariant checker — returns the head of a nursery freelist.
    def nursery_freelist_for(class_index : Int32) : Void*
      return Pointer(Void).null if class_index < 0 || class_index >= SIZE_CLASS_COUNT
      @nursery_freelists[class_index]
    end

    # Binary search over address-sorted chunk index, with a single-slot
    # last-chunk cache (pointer chasing in mark drains one chunk at a time).
    #
    # Mutators race `index_insert` / last-chunk cache under Parallel EC —
    # serialize with @index_lock (separate from @alloc_lock to avoid deadlock
    # when refill holds @alloc_lock and a concurrent realloc looks up a chunk).
    # Skip the lock only while the world is stopped (true STW). Do NOT skip
    # for `@collecting` alone: post-STW flush keeps `@collecting` with the
    # world restarted so mutators mmap/index_insert while peers realloc —
    # unlocked lookup → false `owns_user_pointer?` ("not a gcry allocation").
    # Is *addr* still inside a chunk this heap has mapped?
    #
    # For audits that hold an address from earlier and need to know whether
    # reading it is safe *before* reading it. Dereferencing a released chunk
    # faults, and a fault is a crash where an audit wants a finding — see
    # `bench/live_graph_audit.cr`, which lost the report it was built to make
    # because it read a node whose chunk had been unmapped.
    def address_in_live_chunk?(addr : UInt64) : Bool
      !chunk_containing(addr).nil?
    end

    # Spec accessor: does the chunk lookup resolve this address?
    def chunk_containing_public?(addr : UInt64) : Bool
      !chunk_containing(addr).nil?
    end

    protected def chunk_containing(addr : UInt64) : ChunkHeader*?
      if @world_stopped
        # See `@stw_owner_pthread`: whether that skip is safe depends on nobody
        # but the collector being able to get here, and two threads in this
        # codebase can.
        if @index_audit
          if Gcry::Platform.current_thread_id == @stw_owner_pthread
            @index_unlocked_owner &+= 1
          else
            @index_unlocked_foreign &+= 1
            @index_unlocked_foreign_id = Gcry::Platform.current_thread_id
          end
        end
        chunk_containing_unlocked(addr)
      else
        @index_lock.sync { chunk_containing_unlocked(addr) }
      end
    end

    private def chunk_containing_unlocked(addr : UInt64) : ChunkHeader*?
      return nil if @heap_max == 0 || addr < @heap_min || addr >= @heap_max

      # O(1) table, when it is on. Two dependent loads, then the same
      # containment check the search path applies to its own result — an entry
      # can legitimately name a neighbouring chunk for an address in the header
      # region, and a miss simply falls through to the authority below.
      #
      # `contains?` dereferences the chunk, so this is only as safe as the
      # caller's lock discipline — which is unchanged: `chunk_containing` still
      # takes `@index_lock` unless `@world_stopped`, and radix entries live and
      # die inside the same critical sections as the sorted index. See
      # `chunk_radix.cr` for the full argument.
      unless @radix_l1.null?
        hit = radix_lookup(addr)
        if !hit.null? && ChunkHeader.contains?(hit, addr)
          radix_note_fast_hit
          return hit
        end
        radix_note_slow
      end

      # Last-chunk fast path: most lookups during mark hit the same chunk that
      # produced the previous result.
      #
      # `@last_chunk_idx` is read **once**. The first version tested the field
      # and then read it again to index with, and those are two loads: a
      # concurrent `invalidate_chunk_cache` between them turns a guard that saw
      # a valid index into a read at `@chunk_index[-1]` — libc's malloc header
      # for the array, which is why the bad value was the same small constant
      # (`0x91`) every single time. That is the crash `find_block` has been
      # dying on: four threads calling it while collections run died in 5 runs
      # of 8, and plain allocation at the same rate died in 0.
      #
      # The three cache fields cannot be read atomically together either, so
      # even a valid index can be paired with the wrong bounds. The chunk is
      # therefore *checked* to contain the address rather than assumed to, and a
      # miss falls through to the binary search, which is the authority. The
      # search path already did exactly this check on its own result.
      if @index_cache_unchecked
        # The pre-2026-08-22 path, kept only so the gate can show the crash:
        # the field is tested and then read again to index with, and nothing
        # checks that the chunk contains the address.
        if @last_chunk_idx >= 0 && addr >= @last_chunk_lo && addr < @last_chunk_hi
          return (@chunk_index + @last_chunk_idx).value
        end
        return chunk_search_unlocked(addr)
      end

      idx = @last_chunk_idx
      if idx >= 0 && idx < @chunk_index_count && addr >= @last_chunk_lo && addr < @last_chunk_hi
        cached = (@chunk_index + idx).value
        return cached if !cached.null? && ChunkHeader.contains?(cached, addr)
        # The index, the bounds and the array did not agree. Counted, because a
        # rate here is the difference between a race that is rare and one that
        # is constant.
        @index_cache_torn &+= 1
      end

      chunk_search_unlocked(addr)
    end

    private def chunk_search_unlocked(addr : UInt64) : ChunkHeader*?
      lo = 0
      hi = @chunk_index_count
      while lo < hi
        mid = lo + (hi - lo) // 2
        chunk = (@chunk_index + mid).value
        base = chunk.address
        finish = base + chunk.value.mapped_bytes
        if addr < base
          hi = mid
        elsif addr >= finish
          lo = mid + 1
        else
          @last_chunk_idx = mid
          @last_chunk_lo = base
          @last_chunk_hi = finish
          return chunk if ChunkHeader.contains?(chunk, addr)
          return nil
        end
      end
      nil
    end

    private def invalidate_chunk_cache : Nil
      @last_chunk_idx = -1
      @last_chunk_lo = 0_u64
      @last_chunk_hi = 0_u64
    end

    # ----- Mark bits -----
    #
    # Two representations, chosen once at `Heap#initialize` and never per call.
    #
    # Header (default): the mark-generation byte in `BlockHeader.flags`. One
    # object per write, so a lost update can only ever affect that object.
    #
    # Bitmap (`GCRY_BITMAP=1`): one bit per block, in the chunk's own `mark`
    # bitmap. **64 blocks share a word**, which changes the concurrency
    # contract — see `chunk_set_mark`.
    #
    # Large chunks stay on the header generation under both. They hold exactly
    # one object, so there is nothing for a bitmap to amortise, and their
    # metadata layout stays fixed (`ChunkHeader.large_header_offset`).

    @[AlwaysInline]
    private def chunk_block_ordinal(chunk : ChunkHeader*, addr : UInt64) : UInt64
      class_index = chunk.value.size_class.to_i32
      offset = addr - ChunkHeader.data_start(chunk).address
      Heap.block_ordinal(offset, @block_magic[class_index])
    end

    @[AlwaysInline]
    private def chunk_marked?(chunk : ChunkHeader*, ordinal : UInt64) : Bool
      mark = ChunkHeader.mark_bitmap(chunk)
      return false if mark.null?
      ((mark[ordinal >> 6] >> (ordinal & 63)) & 1_u64) != 0
    end

    # Set one block's mark bit.
    #
    # The OR is atomic and it is not optional. 64 blocks share a word, and there
    # are two concurrent writers in configurations gcry ships: parallel mark
    # workers, and **allocate-black in the mutator** — `heap_set_mark(header) if
    # @incremental_marking || @collecting` at heap.cr and tlab.cr, seven sites,
    # where `tlab_alloc_small` holds only its per-slot lock. A plain `|=` there
    # drops a *different* object's mark, which the header representation
    # structurally cannot do: it would be a live object swept, presenting as a
    # rare load-dependent use-after-free.
    #
    # The relaxed load first is what keeps this cheap: re-marking an
    # already-marked object is the common case during a trace, and it skips the
    # locked instruction entirely.
    @[AlwaysInline]
    private def chunk_set_mark(chunk : ChunkHeader*, ordinal : UInt64) : Nil
      mark = ChunkHeader.mark_bitmap(chunk)
      return if mark.null?
      word = mark + (ordinal >> 6)
      bit = 1_u64 << (ordinal & 63)
      return if (word.value & bit) != 0
      Atomic::Ops.atomicrmw(LLVM::AtomicRMWBinOp::Or, word, bit,
        LLVM::AtomicOrdering::Monotonic, false)
    end

    # Zero a chunk's whole mark bitmap.
    #
    # This is the ONLY way marks are cleared on the bitmap path. There is no
    # per-block clear, because clearing one bit is a read-modify-write of a word
    # holding 63 other blocks' marks — the same lost-update hazard as the set,
    # in the other direction, and the after-world sweep clears marks with
    # mutators running.
    @[AlwaysInline]
    private def chunk_clear_marks(chunk : ChunkHeader*) : Nil
      mark = ChunkHeader.mark_bitmap(chunk)
      return if mark.null?
      words = chunk.value.bitmap_words.to_i32
      i = 0
      while i < words
        mark[i] = 0_u64
        i += 1
      end
    end

    # ----- The Phase 1 union, and why it exists -----
    #
    # An object is marked if the bitmap says so **or** the header generation
    # does. That is transitional, and it buys one specific thing: the mutator's
    # allocation path is not touched at all.
    #
    # Allocate-black (`heap_set_mark(header) if @incremental_marking ||
    # @collecting`, seven sites across heap.cr and tlab.cr) holds a header and
    # no chunk. Routing it to the bitmap would mean `chunk_containing` per
    # allocation — which takes `@index_lock` whenever the world is not stopped,
    # so during the post-STW flush window it is a lock on the allocation fast
    # path. That is the exact shape that took the 2026-08-01 experiment to
    # 56.3% of Boehm, and this plan's hard constraint forbids it.
    #
    # So allocate-black keeps writing the header generation, unchanged, and the
    # *readers* take the union. Sound because the generation is bumped every
    # cycle (`clear_all_marks`), so a mark from cycle N stops counting in N+1
    # exactly as it does today. Cheap because the sweep is still walking headers
    # in this phase and `mark_impl` already reads the header for the FREE check
    # and the type_id gate.
    #
    # Phase 3 retires it: once allocation is pool-cursor driven the chunk is in
    # hand for free, allocate-black writes the bitmap directly, and the sweep
    # stops reading headers at all. **The union must go when the sweep does** —
    # a bitmap-only sweep with allocate-black still on the header would reclaim
    # live objects.

    # Union read for callers holding only a header: diagnostics, finalizer
    # liveness, the audits. Pays a chunk lookup, which is why no
    # hot path uses it — `sweep_small_blocks` counts ordinals, and
    # `mark_impl_unlocked` gets its chunk from `find_block_with_chunk`.
    @[AlwaysInline]
    # Mark accessors for a block that still *has* a header — large blocks, whose
    # header is reserved in the chunk metadata region. Under headerless the
    # unsuffixed `BlockHeader.set_mark` / `marked?` are no-ops (a small block has
    # nowhere to keep a mark), so routing a large block through them left it
    # permanently unmarked and it was swept while live.
    @[AlwaysInline]
    private def hdr_set_mark(header : BlockHeader*) : Nil
      {% if !flag?(:gcry_block_headers) %}
        {% if flag?(:gcry_hl_assert) %}
          c = chunk_containing(header.address)
          if c && ChunkHeader.large?(c) && header != ChunkHeader.large_header(c)
            Gcry::OS.write(2, "HL: set_mark with non-header addr\n".to_unsafe.as(Void*), LibC::SizeT.new(34))
            Gcry::RawOut.print_backtrace
            LibC.exit(9)
          end
        {% end %}
        BlockHeader.set_mark_large(header)
      {% else %}
        BlockHeader.set_mark(header)
      {% end %}
    end

    @[AlwaysInline]
    private def hdr_marked?(header : BlockHeader*) : Bool
      {% if !flag?(:gcry_block_headers) %}
        BlockHeader.marked_large?(header)
      {% else %}
        BlockHeader.marked?(header)
      {% end %}
    end

    private def heap_marked?(header : BlockHeader*) : Bool
      return hdr_marked?(header) unless @bitmap_marks
      return true if !@bitmap_alloc && hdr_marked?(header)
      chunk = chunk_containing(header.address)
      return hdr_marked?(header) if chunk.nil? || !bitmap_chunk?(chunk)
      chunk_marked?(chunk, chunk_block_ordinal(chunk, header.address))
    end

    # Allocate-black's mark write.
    #
    # Phase 1 had this write only the header generation, with readers taking the
    # union, because the caller held no chunk and a lookup here is the 56.3%
    # shape. Phase 3's sweep reads **only** the bitmap, so the union is gone and
    # this has to reach the bitmap — and it now can, because the pool cursor
    # already resolved the chunk for the allocation this is marking.
    #
    # `@pool_chunk[class]` is that chunk, held under the same size-class lock
    # the allocation took, so this is a cached read rather than a lookup. The
    # containment check is what makes it safe to trust: a caller whose block is
    # not in the cursor's chunk (a large object, a TLAB slot, a free-list
    # residue) falls back to the header, which the header arm still reads.
    @[AlwaysInline]
    # `heap_set_mark` for the mutator's allocate-black write; see
    # `BlockHeader.set_mark_allocating`. The bitmap path is atomic already.
    private def heap_set_mark_allocating(header : BlockHeader*) : Nil
      unless @bitmap_alloc
        hdr_set_mark_allocating(header)
        return
      end
      chunk = chunk_containing(header.address)
      if chunk.nil? || !bitmap_chunk?(chunk)
        hdr_set_mark_allocating(header)
        return
      end
      chunk_set_mark(chunk, chunk_block_ordinal(chunk, header.address))
    end

    private def hdr_set_mark_allocating(header : BlockHeader*) : Nil
      {% if !flag?(:gcry_block_headers) %}
        BlockHeader.set_mark_large_allocating(header)
      {% else %}
        BlockHeader.set_mark_allocating(header)
      {% end %}
    end

    private def heap_set_mark(header : BlockHeader*) : Nil
      # Phase 1: the header generation, with readers taking the union, so no
      # lookup lands on the mutator's allocation path. Phase 3's sweep reads
      # only the bitmap, so the union is gone and this must reach it.
      unless @bitmap_alloc
        hdr_set_mark(header)
        return
      end
      # `index_of?`, not `index_of`: the raising twin allocates, and this runs
      # inside a collection where that deadlocks.
      class_index = SizeClasses.index_of?(header.value.size)
      if class_index >= 0
        set = cursor_set_cached
        chunk = set.null? ? Pointer(ChunkHeader).null : CursorSet.slot(set, class_index).value.chunk
        if !chunk.null? && ChunkHeader.contains?(chunk, header.address)
          chunk_set_mark(chunk, chunk_block_ordinal(chunk, header.address))
          return
        end
      end
      # No cursor for this block: resolve it. Reached only by large objects and
      # by blocks outside the current cursor's chunk, never by the steady-state
      # allocation path.
      chunk = chunk_containing(header.address)
      if chunk.nil? || !bitmap_chunk?(chunk)
        hdr_set_mark(header)
        return
      end
      chunk_set_mark(chunk, chunk_block_ordinal(chunk, header.address))
    end

    # Clears the header generation only. Bitmap marks are never cleared one bit
    # at a time — see `chunk_clear_marks`.
    @[AlwaysInline]
    private def heap_clear_mark(header : BlockHeader*) : Nil
      {% if !flag?(:gcry_block_headers) %}
        # Only a block that has a header can have its generation cleared, and
        # under headerless that means large. Writing to a small block here would
        # land on the object; its marks live in the bitmap and are cleared
        # wholesale by `chunk_clear_marks` anyway.
        chunk = chunk_containing(header.address)
        return if chunk.nil? || !ChunkHeader.large?(chunk)
        {% if flag?(:gcry_hl_assert) %}
          if header != ChunkHeader.large_header(chunk)
            Gcry::OS.write(2, "HL: clear_mark with non-header addr\n".to_unsafe.as(Void*), LibC::SizeT.new(36))
            Gcry::RawOut.print_backtrace
            LibC.exit(9)
          end
        {% end %}
        BlockHeader.clear_mark_large(header)
      {% else %}
        BlockHeader.clear_mark(header)
      {% end %}
    end

    # Is this block allocated?
    #
    # On a bitmap chunk `occ` is the authority, **not** `BlockHeader.free?`. The
    # streaming sweep publishes `occ = mark` and never writes FREE into the
    # headers of the blocks it reclaims — writing them would reintroduce the
    # O(blocks) walk the bitmap exists to remove, and the plan's answer is that
    # the flag becomes lazy and then goes away entirely (Phase 7).
    #
    # Consulting the stale header instead is not merely untidy. `find_object`
    # would hand a reclaimed block back as live, the mark phase would mark it,
    # and the next sweep's `occ = mark` would set its `occ` bit — resurrecting
    # a block nothing owns into the allocated set, permanently. A slow leak
    # driven by conservative false pointers, invisible in every counter.
    @[AlwaysInline]
    # Payload bytes of a block, derived from its **chunk** rather than its
    # header (Phase 7.6).
    #
    # `header.value.size` is the last field with no alternative source, and it
    # is what keeps the 16-byte header alive. For a small block the chunk's size
    # class already carries the answer; for a large block the object occupies
    # the whole mapping, so the size is the data extent.
    #
    # This derives from the chunk **in the header build too**, deliberately.
    # Every call site converted to it is behaviour-preserving today, so the
    # conversion is testable as it happens rather than only after the flip —
    # and `spec/block_payload_spec.cr` pins that the two sources agree for every
    # allocated block, which is the whole correctness argument for removing the
    # header.
    # The user pointer of a block, given its chunk.
    #
    # `BlockHeader.user_from` is identity under headerless, which is right for a
    # small block (its header is gone) and wrong for a large one (whose header
    # is reserved 16 bytes before the object). Anything that needs the object's
    # address while holding the chunk must come through here — using
    # `user_from` on a large block scans from 16 bytes early and 16 bytes past
    # the mapping, which is a SIGSEGV in the mark phase.
    # ----- Diagnostic accessors (Phase 7.8) -----
    #
    # The six diagnostics (mark_audit, invariant, poison_holders,
    # address_space_audit, heap_dump, segv_report) read block metadata straight
    # from the header, which under headerless is the object's own bytes. They
    # run in the stopped world and are not hot, so each of these does the one
    # chunk lookup a bare `BlockHeader*` needs and delegates to the same
    # chunk-derived accessors the collector uses. A diagnostic that answers from
    # a different source than the collector is worse than none — it argues with
    # the sweep about what is live.
    #
    # Chunk-in-hand callers should use `block_payload` / `user_of` /
    # `block_allocated?` / `atomic_of` directly; these are for the leaf helpers
    # that were only ever handed a header.

    def diag_chunk(header : BlockHeader*) : ChunkHeader*?
      chunk_containing(header.address)
    end

    def diag_payload(header : BlockHeader*) : UInt64
      block_payload(header)
    end

    def diag_user(header : BlockHeader*) : Void*
      if (chunk = diag_chunk(header))
        user_of(chunk, header)
      else
        BlockHeader.user_from(header)
      end
    end

    # Exact: a block a cursor has claimed and not handed out is not allocated
    # (`block_allocated_exact?`).
    def diag_allocated?(header : BlockHeader*) : Bool
      if (chunk = diag_chunk(header))
        block_allocated_exact?(chunk, header)
      else
        !BlockHeader.free?(header)
      end
    end

    def diag_atomic?(header : BlockHeader*) : Bool
      if (chunk = diag_chunk(header))
        atomic_of(chunk, header)
      else
        BlockHeader.atomic?(header)
      end
    end

    # Flags word for display. A large block has a real one; a headerless small
    # block has none, so its known bits are synthesized from the same sources
    # the collector reads, and unknown bits read as zero rather than as the
    # object's data.
    def diag_flags(header : BlockHeader*) : UInt64
      chunk = diag_chunk(header)
      return header.value.flags.to_u64 if chunk.nil?
      return BlockHeader.large_flags(header).to_u64 if ChunkHeader.large?(chunk)
      {% if !flag?(:gcry_block_headers) %}
        f = 0_u64
        f |= BlockHeader::Flags::FREE.to_u64 unless block_allocated_exact?(chunk, header)
        f |= BlockHeader::Flags::ATOMIC.to_u64 if atomic_of(chunk, header)
        f
      {% else %}
        header.value.flags.to_u64
      {% end %}
    end

    # Is this block atomic (unscanned)? Representation-neutral: a large block
    # carries the flag in its header in both builds; a small block's kind is
    # its chunk's (7.2), with the header flag as the header build's answer.
    @[AlwaysInline]
    def atomic_of(chunk : ChunkHeader*, header : BlockHeader*) : Bool
      if ChunkHeader.large?(chunk)
        BlockHeader.atomic_large?(header)
      else
        ChunkHeader.atomic?(chunk) || BlockHeader.atomic?(header)
      end
    end

    @[AlwaysInline]
    def user_of(chunk : ChunkHeader*, header : BlockHeader*) : Void*
      if ChunkHeader.large?(chunk)
        ChunkHeader.large_user(chunk)
      else
        BlockHeader.user_from(header)
      end
    end

    def block_payload(chunk : ChunkHeader*, header : BlockHeader*) : UInt64
      if ChunkHeader.large?(chunk)
        # The large header keeps the allocated size in both builds; the
        # mapping only bounds it. Scanning to the mapping's end would read a
        # cached mapping's stale tail (spec/large_scan_bounds_spec.cr).
        user = user_of(chunk, header).address
        finish = ChunkHeader.data_end(chunk).address
        return 0_u64 if finish <= user
        extent = finish - user
        size = ChunkHeader.large_payload(chunk)
        return size < extent ? size : extent
      end
      class_index = chunk.value.size_class.to_i32
      return 0_u64 if class_index < 0 || class_index >= SIZE_CLASS_COUNT
      SizeClasses.payload(class_index).to_u64
    end

    # Same, without a chunk in hand. O(1) under GCRY_CHUNK_RADIX, a binary
    # search otherwise — which is why hot paths should pass the chunk they
    # already have.
    def block_payload(header : BlockHeader*) : UInt64
      chunk = chunk_containing(header.address)
      return 0_u64 unless chunk
      block_payload(chunk, header)
    end

    # Occupied in `occ`: allocated, or claimed by a cursor and not handed out
    # yet. What the mark and the sweep read, where a claim is released or
    # marked before they run, and what a lookup of a pointer a program holds
    # needs (a block it was handed is never claimed). Callers asking whether
    # a block is allocated in the program's sense — `free`, `live?`, the
    # diagnostics — use `block_allocated_exact?`.
    @[AlwaysInline]
    protected def block_allocated?(chunk : ChunkHeader*, header : BlockHeader*) : Bool
      return !BlockHeader.free_large?(header) unless bitmap_alloc_chunk?(chunk)
      occ = ChunkHeader.occ_bitmap(chunk)
      return !BlockHeader.free_large?(header) if occ.null?
      ordinal = chunk_block_ordinal(chunk, header.address)
      ((occ[ordinal >> 6] >> (ordinal & 63)) & 1_u64) != 0
    end

    # Chunks whose *allocation* is bitmap-driven, i.e. whose `occ` is
    # maintained. Narrower than `bitmap_chunk?`, which only asks about marks.
    @[AlwaysInline]
    private def bitmap_alloc_chunk?(chunk : ChunkHeader*) : Bool
      @bitmap_alloc && !ChunkHeader.large?(chunk) && !ChunkHeader.nursery?(chunk)
    end

    # Mark read/write for a block whose chunk the caller already resolved: the
    # hot-path pair, reached from `mark_impl_unlocked`.
    # Large chunks and nursery chunks stay on the header generation: the first
    # because one object needs no bitmap, the second because its sweep is still
    # a header walk (see `sweep_small_blocks`). Both must agree with whichever
    # arm will read them.
    @[AlwaysInline]
    private def bitmap_chunk?(chunk : ChunkHeader*) : Bool
      @bitmap_marks && !ChunkHeader.large?(chunk) && !ChunkHeader.nursery?(chunk)
    end

    @[AlwaysInline]
    private def block_marked_in?(chunk : ChunkHeader*, header : BlockHeader*) : Bool
      return hdr_marked?(header) unless bitmap_chunk?(chunk)
      marked = chunk_marked?(chunk, chunk_block_ordinal(chunk, header.address))
      # The Phase 1 union, alive exactly while the sweep still reads headers.
      # Under `bitmap_alloc` the sweep reads only the bitmap and allocate-black
      # writes the bitmap, so the union is both unnecessary and wrong.
      marked ||= hdr_marked?(header) unless @bitmap_alloc
      marked
    end

    # The trace's mark write: bitmap for size-class blocks, header generation
    # for large. No lookup — the caller resolved the chunk anyway.
    @[AlwaysInline]
    private def set_block_mark_in(chunk : ChunkHeader*, header : BlockHeader*) : Nil
      unless bitmap_chunk?(chunk)
        hdr_set_mark(header)
        return
      end
      chunk_set_mark(chunk, chunk_block_ordinal(chunk, header.address))
    end

    # Public read for diagnostics, which live outside `Heap` and must not be
    # allowed to disagree with the collector about what is marked. Reading
    # `BlockHeader.marked?` directly reports the header generation, which under
    # `GCRY_BITMAP=1` is not what the sweep consults — a diagnostic that
    # confidently reports the wrong answer is worse than one that is absent,
    # and these are the tools reached for when something is already wrong.
    def marked_for_report?(header : BlockHeader*) : Bool
      heap_marked?(header)
    end

    # Research only — `GCRY_INDEX_GROW_FREE_FIRST=1`: free the old array
    # before publishing the new one, which is what the pre-2026-09-25
    # `realloc` did whenever it moved the block (in place it frees nothing,
    # which is why the defect was rare and why the red arm of
    # `make index-grow-race` does this directly instead of calling `realloc`).
    property index_grow_free_first : Bool = false
    # Research only — `GCRY_INDEX_GROW_TEST_STALL_MS=N`: hold each growth for
    # N ms at the point the old array is no longer the one the index is
    # about to name, so a collection lands there. Under `@index_lock`.
    property index_grow_stall_ms : UInt32 = 0_u32
    # Test only: the next growth of the sorted index fails as a refused
    # `malloc` would, once (`process_spec/regression/58`). Read only where the
    # index is about to grow, never on an allocation's own path.
    property test_fail_next_index_grow : Bool = false

    # Room in the sorted index for one more entry, *chunk*, before `map_chunk`
    # publishes anything. Caller holds `@chunk_list_lock`.
    #
    # Growth used to happen inside `index_insert_locked`, after `radix_insert`
    # had published the chunk and after `map_chunk` had put it on `@chunks`,
    # and a refused `malloc` there raised `OutOfMemoryError` with the caller's
    # class lock or `@alloc_lock`, `@chunk_list_lock` and `@index_lock` all
    # held. Building the error allocates; an allocation that needed a chunk
    # of its own spun on the `@chunk_list_lock` its own thread held — a
    # 400 000-`Array` program whose index `malloc(4096)` was refused hung at
    # 100% CPU, `index_ensure_cap → Exception.new → alloc_old_small →
    # bitmap_take_pool_chunk → SpinLock#lock`. Had the error got out, it
    # would have left a chunk on the list and in the radix table that the
    # sorted index and `@heap_size` never saw. Reserved first, a refusal is a
    # `false` with nothing published, and the caller's null.
    #
    # Every insert holds `@chunk_list_lock`, so nothing takes this room before
    # the caller does, and this is the only writer of `@chunk_index_cap`: the
    # check needs no `@index_lock`. A concurrent removal only lowers the count
    # read here, which over-reserves.
    private def index_reserve(chunk : ChunkHeader*) : Bool
      need = @chunk_index_count + 1
      return true if need <= @chunk_index_cap
      note_index_lock_section
      StwWatchdog.note_index_lock_wait(chunk.address)
      grown = @index_lock.sync { index_ensure_cap(need) }
      StwWatchdog.note_index_lock_done
      grown
    end

    # Grow by allocate, copy, publish, and only then free the old array.
    #
    # It was `realloc`, which frees the old array before this thread stores
    # the new pointer — and `chunk_containing` reads `@chunk_index` *unlocked*
    # while the world is stopped, so a mutator suspended between the two left
    # the collector marking through freed memory for a whole collection. glibc
    # has rewritten that block's first words by then: its tcache link (`block
    # >> 12` under safe-linking) and key, or arena pointers for a larger one.
    # The lowest chunks' entries read as garbage, the roots in them are not
    # found, and their live objects are reclaimed; a lookup that dereferences
    # the garbage faults at `block >> 12` plus a field offset. Both were seen
    # and unexplained: 13 pinned objects lost in one chunk
    # (`stw_mt_property_test --tlab`, 1 run in ~900), and the churn gate's two
    # faults at `0x55816aff0` / `0x55797df8d`
    # (`bench/log/linux/2026-09-25-index-grow-realloc/FINDINGS.md`).
    #
    # Now every state a suspended thread can leave names an intact array: the
    # old one until the release store, the fully copied new one after it.
    # Growth holds `@index_lock`, so locked readers never see either switch.
    #
    # False, with the index untouched, when the array cannot be had: the
    # caller holds spin locks an `OutOfMemoryError` would need
    # (`index_reserve`).
    private def index_ensure_cap(need : Int32) : Bool
      return true if need <= @chunk_index_cap
      new_cap = @chunk_index_cap == 0 ? 16 : @chunk_index_cap
      while new_cap < need
        return false if new_cap > Int32::MAX // 2
        new_cap *= 2
      end
      bytes = LibC::SizeT.new(sizeof(ChunkHeader*)) * new_cap
      old = @chunk_index
      fresh = if @test_fail_next_index_grow
                @test_fail_next_index_grow = false
                Pointer(ChunkHeader*).null
              else
                LibC.malloc(bytes).as(ChunkHeader**)
              end
      return false if fresh.null?
      fresh.copy_from(old, @chunk_index_count) unless old.null?
      if @index_grow_free_first && !old.null?
        index_free_old(old, @chunk_index_cap)
        old = Pointer(ChunkHeader*).null
      end
      index_grow_test_stall
      Atomic::Ops.store(pointerof(@chunk_index), fresh, :release, true)
      old_cap = @chunk_index_cap
      @chunk_index_cap = new_cap
      index_free_old(old, old_cap) unless old.null?
      true
    end

    # Under `GCRY_POISON_FREED` the old array is poisoned before it is freed,
    # as a freed heap block's payload is. Otherwise what a reader of freed
    # memory sees is up to glibc: a block binned there has its first words
    # rewritten, but one merged into the arena's top keeps every entry intact
    # and reads correctly. That made the red arm of `make index-grow-race` a
    # property of the machine: 5 of 5 on one CI runner, 0 of 5 on the next
    # (2026-09-28). With the poison, any read through it faults or misses.
    private def index_free_old(old : ChunkHeader**, cap : Int32) : Nil
      if @poison_freed
        old.as(UInt64*).fill(cap, POISON_WORD)
      end
      LibC.free(old.as(Void*))
    end

    private def index_grow_test_stall : Nil
      ms = @index_grow_stall_ms
      return if ms == 0
      start = Time.instant
      until (Time.instant - start).total_milliseconds >= ms
        Intrinsics.pause
      end
    end

    # First index i where chunk_index[i].address >= addr (or count).
    # Is any chunk that is still live sitting inside the range about to be
    # unmapped?
    #
    # `unlink_chunk` removes a chunk from the index *before* anything releases
    # it, so an index entry that overlaps a range on its way to `munmap` is by
    # construction a chunk that is still in use — and unmapping it takes live
    # objects with it, leaving the mutator to fault at whatever page boundary
    # it walks into. That is the one story that fits every negative result in
    # `bench/log/linux/2026-08-24-acikturkiye-live-string-uaf`: the object graph
    # is intact, nothing is marked wrong, nothing holds a dangling pointer, and
    # `GCRY_UNMAP_GUARD=1` — which makes no `munmap` calls at all — took the
    # crash from 3 of 6 to 0 of 11.
    #
    # The empty-chunk flush is where a range can grow beyond what was released:
    # it coalesces neighbours into one `munmap`, and the run end comes from
    # chunk headers.
    #
    # One binary search per release, so it stays on: refusing to unmap is a
    # leak, and a leak is a better outcome than tearing down live memory.
    #
    # Measured **zero** over 163 collections of acikturkiye under load while
    # the crash was still happening 3 runs in 4, so this is not that crash.
    # It stays as an invariant, not as a fix.
    protected def release_range_hits_live?(base : UInt64, len : UInt64) : Bool
      finish = base &+ len
      @index_lock.sync do
        pos = index_lower_bound(base)
        # The entry before `pos` starts below `base`; it overlaps if it reaches
        # into the range.
        if pos > 0
          prev = (@chunk_index + (pos - 1)).value
          return true if prev.address &+ prev.value.mapped_bytes > base
        end
        return false if pos >= @chunk_index_count
        (@chunk_index + pos).value.address < finish
      end
    end

    # Refuse the release and say so once. Returns true when the caller must not
    # unmap.
    protected def refuse_live_release(base : UInt64, len : UInt64, kind : UInt8) : Bool
      return false unless release_range_hits_live?(base, len)
      @release_hit_live &+= 1
      return true unless @release_hit_live == 1
      buf = uninitialized UInt8[RawOut::LIMIT]
      n = 0
      n = RawOut.append(buf.to_unsafe, n, "gcry: refusing to unmap [0x")
      n = RawOut.append_hex(buf.to_unsafe, n, base)
      n = RawOut.append(buf.to_unsafe, n, ", 0x")
      n = RawOut.append_hex(buf.to_unsafe, n, base &+ len)
      n = RawOut.append(buf.to_unsafe, n, ") — a chunk that is still indexed lives inside it. kind ")
      n = RawOut.append_u64(buf.to_unsafe, n, kind.to_u64)
      n = RawOut.append(buf.to_unsafe, n, ", collection ")
      n = RawOut.append_u64(buf.to_unsafe, n, @collections)
      n = RawOut.append(buf.to_unsafe, n, "\n")
      RawOut.flush(buf.to_unsafe, n)
      true
    end

    private def index_lower_bound(addr : UInt64) : Int32
      lo = 0
      hi = @chunk_index_count
      while lo < hi
        mid = lo + (hi - lo) // 2
        if (@chunk_index + mid).value.address < addr
          lo = mid + 1
        else
          hi = mid
        end
      end
      lo
    end

    # Whether *chunk* is in the sorted index, found by its base: reads the
    # index, never the chunk, so it is safe on a pointer to memory that may be
    # unmapped. Caller holds `@index_lock`.
    private def indexed_locked?(chunk : ChunkHeader*) : Bool
      at = index_lower_bound(chunk.address)
      at < @chunk_index_count && (@chunk_index + at).value == chunk
    end

    # Does the chunk index still describe the chunks that exist?
    #
    # `GCRY_INDEX_AUDIT=1`, from inside the stopped world so `@chunks` and the
    # index are both quiescent. Two questions, both of which a release is what
    # would break:
    #
    #   - **overlap.** Entries are sorted by base and a chunk owns
    #     `[base, base + mapped_bytes)`. Two entries that overlap mean one of
    #     them describes memory the other owns — which is what an index entry
    #     for a released chunk looks like once the kernel hands that base back
    #     to a later `mmap`. `chunk_containing` binary-searches this array, so
    #     from then on some addresses in the *new* chunk resolve through the
    #     *old* geometry.
    #   - **count.** The index and `@chunks` should hold the same chunks.
    #
    # Worth asking here because `GCRY_UNMAP_GUARD=1` — whose only effect is to
    # stop handing released address space back to the kernel — took the
    # acikturkiye crash from 3 of 6 to 0 of 4.
    private def report_index_overlap(base : UInt64, prev_end : UInt64) : Nil
      buf = uninitialized UInt8[RawOut::LIMIT]
      len = 0
      len = RawOut.append(buf.to_unsafe, len, "gcry: chunk index — entry 0x")
      len = RawOut.append_hex(buf.to_unsafe, len, base)
      len = RawOut.append(buf.to_unsafe, len, " starts inside the previous entry, which ends at 0x")
      len = RawOut.append_hex(buf.to_unsafe, len, prev_end)
      len = RawOut.append(buf.to_unsafe, len, ". collection ")
      len = RawOut.append_u64(buf.to_unsafe, len, @collections)
      len = RawOut.append(buf.to_unsafe, len, "\n")
      RawOut.flush(buf.to_unsafe, len)
    end

    protected def audit_chunk_index : Nil
      @index_audit_runs &+= 1
      prev_end = 0_u64
      i = 0
      while i < @chunk_index_count
        chunk = (@chunk_index + i).value
        base = chunk.address
        if i > 0 && base < prev_end
          @index_overlaps &+= 1
          report_index_overlap(base, prev_end) if @index_overlaps == 1
        end
        finish = base &+ chunk.value.mapped_bytes
        prev_end = finish if finish > prev_end
        i += 1
      end

      linked = 0
      walk = @chunks
      while walk
        linked += 1
        walk = walk.value.next
      end
      return if linked == @chunk_index_count
      @index_count_mismatch &+= 1
      return unless @index_count_mismatch == 1
      buf = uninitialized UInt8[RawOut::LIMIT]
      len = 0
      len = RawOut.append(buf.to_unsafe, len, "gcry: chunk index — ")
      len = RawOut.append_u64(buf.to_unsafe, len, @chunk_index_count.to_u64)
      len = RawOut.append(buf.to_unsafe, len, " indexed against ")
      len = RawOut.append_u64(buf.to_unsafe, len, linked.to_u64)
      len = RawOut.append(buf.to_unsafe, len, " linked. collection ")
      len = RawOut.append_u64(buf.to_unsafe, len, @collections)
      len = RawOut.append(buf.to_unsafe, len, "\n")
      RawOut.flush(buf.to_unsafe, len)
    end

    private def index_insert(chunk : ChunkHeader*) : Nil
      note_index_lock_section
      StwWatchdog.note_index_lock_wait(chunk.address)
      @index_lock.sync { index_insert_locked(chunk) }
      StwWatchdog.note_index_lock_done
    end

    # Index-lock sections entered with the world stopped, which is the only
    # configuration in which a mutator frozen holding that lock can wedge the
    # collector: with the world running the holder keeps running too, so the
    # cost is a stall bounded by whatever it is doing, not a deadlock. The
    # roadmap has carried the wedge as a shape without a number, and this is the
    # number — `make index-lock-wedge` reads it.
    getter index_lock_sections_in_stw : UInt64 = 0_u64
    getter index_lock_sections : UInt64 = 0_u64

    private def note_index_lock_section : Nil
      @index_lock_sections &+= 1
      @index_lock_sections_in_stw &+= 1 if @world_stopped
    end

    # Caller holds `@index_lock`.
    #
    # The store order here is load-bearing for a reader this lock does not
    # cover: `chunk_containing` reads the index *unlocked* while the world is
    # stopped, and `stop_world` can suspend a mutator anywhere inside this
    # method. The old order — shift right, write the slot, THEN
    # `@chunk_index_count += 1` — has a window in which the top entry has been
    # copied to `a[count]` while `count` still hides it: a mutator frozen
    # there leaves the collector a sorted array whose **last entry does not
    # exist**, for the whole collection. The topmost address is always the
    # boot chunk, so the object that loses its mark to this is always one of
    # the runtime's own — measured as the `Thread::LinkedList` `0x18` family:
    # 19 of 19 fatal children read "absent from the array, 0 order
    # inversions" one suspension after a healthy walk, with no index_remove
    # and every insert/remove verifying clean at completion
    # (`bench/log/linux/2026-08-27-thread-list-tripwire/`).
    #
    # New order: duplicate the top entry into the new slot, publish the new
    # count with a release store, then shift. Every intermediate state a
    # suspended thread can expose is a sorted array with at most one
    # *adjacent duplicate* — harmless to a binary search — and never one
    # with an entry hidden.
    #
    # No growth here: `map_chunk` reserved the slot (`index_reserve`) before
    # it published the chunk anywhere, so nothing below can fail.
    private def index_insert_locked(chunk : ChunkHeader*) : Nil
      invalidate_chunk_cache
      # Same critical section as the sorted index, deliberately. A reader that
      # sees a radix entry will dereference the chunk to verify it, so the entry
      # must not outlive the mapping — and matching the sorted index's lifetime
      # exactly is cheaper to reason about than a second protocol.
      radix_insert(chunk)
      pos = index_lower_bound(chunk.address)
      count = @chunk_index_count
      if count > pos
        (@chunk_index + count).value = (@chunk_index + (count - 1)).value
      else
        # Top insert (or empty index): the new slot is the new chunk itself.
        (@chunk_index + pos).value = chunk
      end
      # Release, for the slot store above; the suspension that makes the
      # unlocked read legal syncs the rest.
      Atomic::Ops.store(pointerof(@chunk_index_count), count + 1, :release, true)
      if count > pos
        i = count - 1
        while i > pos
          (@chunk_index + i).value = (@chunk_index + (i - 1)).value
          i -= 1
        end
        (@chunk_index + pos).value = chunk
      end
    end

    private def index_remove(chunk : ChunkHeader*) : Nil
      # Two plain stores around a lock acquisition, and they exist because of a
      # hang shape that has been open with no way to read it: `chunk_containing`
      # holds `@index_lock` for the length of a lookup, a suspend signal arrives
      # wherever it likes, and the sweep's own index surgery takes the same lock
      # unconditionally — so a mutator frozen holding it leaves the collector
      # spinning with the world stopped, forever. The watchdog could say
      # `phase=sweep` and no more. Now it can say which lock, and which chunk the
      # collector was there for. `make index-lock-wedge` is the reproducer.
      note_index_lock_section
      StwWatchdog.note_index_lock_wait(chunk.address)
      @index_lock.sync { index_remove_locked(chunk) }
      StwWatchdog.note_index_lock_done
    end

    # Caller holds `@index_lock`.
    private def index_remove_locked(chunk : ChunkHeader*) : Nil
      begin
        invalidate_chunk_cache
        # Retract before the caller's munmap, for the same reason the sorted
        # index does: a reader that still sees the entry dereferences it.
        radix_remove(chunk)
        # No cursor drop here. A chunk under a cursor is pinned live by the
        # sweep and never reaches this path — see `bitmap_cursor_on?`.
        pos = index_lower_bound(chunk.address)
        unless pos >= @chunk_index_count || (@chunk_index + pos).value != chunk
          i = pos
          last = @chunk_index_count - 1
          while i < last
            (@chunk_index + i).value = (@chunk_index + (i + 1)).value
            i += 1
          end
          @chunk_index_count -= 1
        end
      end
    end

    private def chunk_for(user : Void*) : ChunkHeader*?
      chunk_containing(user.address)
    end

    # The lookup for a pointer the caller *owns* — `realloc` and `free`.
    #
    # `chunk_containing` takes `@index_lock` because its result is
    # dereferenced and a chunk can be index-removed and unmapped under a
    # lock-free reader. An owned pointer cannot be in such a chunk: the
    # caller holds it in a frame or register, so the block is live at every
    # stop-the-world, its chunk is never fully free, and a chunk that is not
    # fully free is never unmapped. The radix entry for a page holding a live
    # block was written before the chunk was published and is only cleared
    # ahead of an unmap that cannot happen, so the two loads in
    # `radix_lookup` name the right, mapped chunk and the containment check
    # dereferences nothing that can go away. A pointer that is *not* owned —
    # `GC.realloc` on a bootstrap-era LibC pointer — misses the table
    # (address outside every chunk) and falls through to the locked lookup,
    # whose answer is authoritative.
    #
    # Measured before this existed: `GC.realloc` on Kemal `/json` spent 2% of
    # the main thread in `chunk_search_unlocked` + `chunk_containing`, two
    # locked binary searches per call (`is_heap_ptr` then `realloc`).
    private def chunk_for_owned(user : Void*) : ChunkHeader*?
      addr = user.address
      unless @radix_l1.null?
        hit = radix_lookup(addr)
        if !hit.null? && ChunkHeader.contains?(hit, addr)
          @radix_owned_hits &+= 1
          return hit
        end
      end
      chunk_for(user)
    end

    private def owns_user_pointer?(user : Void*, header : BlockHeader*) : Bool
      chunk = chunk_for(user)
      return false unless chunk
      owns_user_pointer_in?(user, header, chunk)
    end

    # The same test with the chunk already resolved.
    #
    # `chunk_containing` takes `@index_lock` and binary-searches the sorted
    # index with the world running, so a caller that needs the chunk anyway
    # must not pay for it twice: `realloc` and `free` both went from one
    # lookup to two and three respectively when they started reading size and
    # atomicity from the chunk, which cost **+36%** and **+13%** on those
    # calls (measured against 287404d, 40 000 ballast chunks, 400 000 ops).
    # `Pointer#realloc` is behind every Array/String/Hash growth.
    private def owns_user_pointer_in?(user : Void*, header : BlockHeader*, chunk : ChunkHeader*) : Bool
      if ChunkHeader.large?(chunk)
        # `header` here came from the generic `from_user`, which is identity
        # under headerless — so on a large block it is the *user* pointer, not
        # the header. Compare against the chunk's own answers instead of
        # round-tripping through the small-block accessors.
        return ChunkHeader.large_user(chunk) == user
      end

      class_index = chunk.value.size_class.to_i32
      return false if class_index < 0 || class_index >= SIZE_CLASS_COUNT

      block_bytes = @block_bytes[class_index]
      # Must agree with `find_block` (collect.cr) exactly — see the note there.
      data_start = ChunkHeader.data_start(chunk).address
      return false if header.address < data_start

      offset = header.address - data_start
      return false if (offset % block_bytes) != 0
      return false if header.address + block_bytes > chunk.address + chunk.value.mapped_bytes

      BlockHeader.user_from(header) == user
    end

    private def size_class_index(payload : UInt32) : Int32
      self.class.size_class_index(payload)
    end

    def self.align_up(value : UInt64, align : UInt64) : UInt64
      (value + align - 1) & ~(align - 1)
    end

    private def align_up(value : UInt64, align : UInt64) : UInt64
      self.class.align_up(value, align)
    end
  end
end

require "./collect"
require "./tlab"
require "./parallel_mark"
require "./stack_scrub"
require "./invariant"
require "./trace"
require "./heap_dump"
