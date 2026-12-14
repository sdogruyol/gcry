require "../../src/gcry"
require "spec"

# A large request no mapping can satisfy was failed only after an emergency
# collection: `allocate` mapped, the mapping failed, and
# `retry_after_emergency_collect?` ran a full `release_warm` collection,
# scanning the whole heap, before mapping again and raising (#58: a 123 GB
# request on a small heap, about 3.3 s of CPU per call as reported). The
# `OutOfMemoryError` can be rescued, so a caller passing a size it did not
# check paid that on every call. The only bound before the collection was
# `Int64::MAX`.
#
# Now the request is failed without one when nothing a collection frees could
# make the mapping fit (`Heap#large_mapping_hopeless?`): from 2^48, which no
# large header records, including a size just under it that rounds up to it;
# above a finite `RLIMIT_AS`; and above RAM plus swap under the heuristic
# overcommit mode. The `RLIMIT_AS` arm also keeps the collection where it
# helps: a request under the limit that fails only because garbage holds the
# address space still collects once and succeeds.
#
# Library heaps with no threshold, so the request under test is the only
# thing that can start a collection.

private IMPOSSIBLE_GIB = 1_u64 << 30

private def impossible_heap : Gcry::Heap
  heap = Gcry::Heap.new
  heap.gc_threshold = UInt64::MAX
  heap
end

private def refused_without_collection(heap : Gcry::Heap, & : -> Void*) : Nil
  collections = heap.collections
  emergency = heap.emergency_collects
  expect_raises(Gcry::OutOfMemoryError) { yield }
  (heap.emergency_collects - emergency).should eq(0)
  (heap.collections - collections).should eq(0)
end

{% if flag?(:linux) %}
  # 9 is `RLIMIT_AS` on every Linux architecture gcry builds for.
  private IMPOSSIBLE_RLIMIT_AS = 9

  # Out of line, so no frame the emergency collection scans holds the blocks.
  @[NoInline]
  private def impossible_garbage(heap : Gcry::Heap, count : Int32, bytes : UInt64) : Nil
    count.times { heap.malloc(bytes) }
  end

  private def impossible_meminfo_bytes(field : String) : UInt64
    line = File.read_lines("/proc/meminfo").find(&.starts_with?("#{field}:")).not_nil!
    line.split[1].to_u64 * 1024
  end
{% end %}

describe "Regression: a large request no collection could satisfy fails without one" do
  it "refuses sizes from what a large header records on without a collection" do
    limit = Gcry::BlockHeader::LARGE_SIZE_LIMIT
    heap = impossible_heap
    begin
      # Refused before `maybe_collect`.
      refused_without_collection(heap) { heap.malloc(limit) }
      refused_without_collection(heap) { heap.malloc(UInt64::MAX >> 1) }
      # Rounded up to the limit: refused by `alloc_large`, then by the hopeless
      # check rather than after an emergency collection.
      refused_without_collection(heap) { heap.malloc(limit - 1) }
      refused_without_collection(heap) { heap.malloc_atomic(limit - 1) }
      p = heap.malloc(64)
      refused_without_collection(heap) { heap.realloc(p, limit - 1) }
      heap.live?(p).should be_true
    ensure
      heap.destroy
    end
  end

  {% if flag?(:linux) %}
    it "refuses a mapping larger than RAM plus swap under heuristic overcommit without a collection" do
      pending! "vm.overcommit_memory is not 0" unless File.read("/proc/sys/vm/overcommit_memory").strip == "0"
      rl = uninitialized LibC::Rlimit
      LibC.getrlimit(IMPOSSIBLE_RLIMIT_AS, pointerof(rl)).should eq(0)
      # Under a limit the RLIMIT_AS arm decides it; this arm is about the other bound.
      pending! "RLIMIT_AS is set" unless rl.rlim_cur == LibC::RlimT::MAX
      total = impossible_meminfo_bytes("MemTotal") + impossible_meminfo_bytes("SwapTotal")
      heap = impossible_heap
      begin
        refused_without_collection(heap) { heap.malloc(total + IMPOSSIBLE_GIB) }
      ensure
        heap.destroy
      end
    end

    # In a process of its own: the limit is the whole process's.
    it "refuses a mapping above RLIMIT_AS without a collection and still collects under it" do
      captured = IO::Memory.new
      status = Process.run(Process.executable_path.not_nil!, ["-e", "impossible-size rlimit child"],
        env: {"GCRY_IMPOSSIBLE_SIZE_CHILD" => "rlimit"}, output: captured, error: captured)
      fail "child #{status.inspect}:\n#{captured}" unless status.success?
      captured.to_s.should contain("1 examples, 0 failures")
    end

    # The run, by the example above in a fresh process; a no-op anywhere else.
    it "impossible-size rlimit child" do
      next unless ENV["GCRY_IMPOSSIBLE_SIZE_CHILD"]? == "rlimit"
      heap = impossible_heap
      page = LibC.sysconf(LibC::SC_PAGESIZE).to_u64
      vsz = File.read("/proc/self/statm").split.first.to_u64 * page
      rl = uninitialized LibC::Rlimit
      LibC.getrlimit(IMPOSSIBLE_RLIMIT_AS, pointerof(rl)).should eq(0)
      limit = vsz + IMPOSSIBLE_GIB
      rl.rlim_cur = LibC::RlimT.new(limit)
      LibC.setrlimit(IMPOSSIBLE_RLIMIT_AS, pointerof(rl)).should eq(0)

      # The mapping alone exceeds the limit.
      refused_without_collection(heap) { heap.malloc(limit) }

      # Control: 896 MiB of garbage leaves about 128 MiB, a 512 MiB request
      # fails until the emergency collection unmaps at least six of the
      # fourteen blocks, and then it fits.
      impossible_garbage(heap, 14, 64_u64 << 20)
      emergency = heap.emergency_collects
      p = heap.malloc(512_u64 << 20)
      p.null?.should be_false
      (heap.emergency_collects - emergency).should eq(1)
      heap.destroy
    end
  {% end %}
end
