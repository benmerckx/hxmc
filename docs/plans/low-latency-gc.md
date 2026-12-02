# Plans: a low-latency collector

An opt-in mode, `-D hxmc.gc=low-latency`, for interactive programs
(helder's apps, the compilation server): the old space marked and swept in
slices rather than copied in one pause. Batch builds keep today's copying
collector ([The collector](../hxmc.md#the-collector)), whose throughput it
is built for. The model is OCaml's major heap (4.14's incremental one, then
5's shared heap), not a new design.

## Why

The nursery already matches OCaml's minor heap: bump allocation, TLABs, a
copying minor collection, remembered sets. The old space does not: a major
collection copies everything live into the other region, with the world
stopped, so its pause grows with the live heap. helder on the HTML
Standard (720 MB live): 200 to 345 ms a major on an M4 serially, 95 to 270
ms with the parallel copy (#245): the longest pause by far (helder's minors
average about 2 ms), and parallelism helps less once the heap holds large
arrays (each copied by one thread). A program that keeps a large heap and must answer
within a frame needs the major work in pieces.

OCaml's answer, which this follows:

- a **non-moving** old generation, allocated by size classes (5: pools
  of one size per page, `shared_heap.c`; 4.14: best-fit free lists);
- **incremental marking and sweeping**, in slices after each minor
  collection, each slice's work paced by what was promoted, against a
  `space_overhead` (how much garbage the heap may carry, 120% by default
  in 5);
- in 5, marking **concurrent** per domain: each domain marks on its own
  between minor collections, with a deletion barrier;
- compaction **rare and explicit** (5.2's `Gc.compact`), not part of the
  cycle;
- `Gc.major_slice n`: a program asks for a slice of work when it has time.

## The old space

**Pages by size class.** The old space becomes a set of 64 KB pages (a
huge-page-friendly 2 MB chunk holds 32), each holding objects of one size
class, plus large objects of their own. Size classes in words, as OCaml 5's
(`sizeclasses.h`): exact up to 16 words (header included), then spaced by
about 12.5% up to 128 words (1 KB, `Gc.PLAB_DIRECT` today); about 32
classes. A page has a small header out of line (in a page table indexed by
page number, so object pages stay whole and aligned): its class, its count
of free slots, its sweep state, and a pointer to its mark bitmap. Objects
over 1 KB get their own run of pages (rounded to 4 KB, `mmap`ped past a
few MB), listed for sweeping, freed whole.

**Allocation into the old space** is the minor collection's promotion (and
a large allocation's). Each copying thread keeps, per size class, a
current page and a free cursor: OCaml 5's allocation is a pop from the
page's free list, which the sweep builds by threading each free slot to the
next. Swept pages with free slots go on a per-class available list; a
class with none takes a fresh page. Promotion becomes a free-list pop
instead of a bump in a 32 KB PLAB: more instructions per object (a load and
a store), and objects of one subtree no longer contiguous. OCaml pays this
too; the measure is the self-build's minor time in both modes (below).

**Mark bits** live in a side bitmap, one bit per 8 bytes of a page (1/64
of the old space), not in the header: the header's 64 bits are full (type,
size, identity hash; [Object layout](../hxmc.md#object-layout)), a bitmap
is cleared a page at a time by the sweep, and parallel or concurrent
markers set bits with one atomic OR on a word they share with few others.
Colours: white (unmarked), black (marked, scanned), grey (marked, on a mark
stack): no third state in memory, as OCaml 5 (its grey is "on the stack").

**Sweeping** is lazy and incremental, as OCaml 5: after marking, every
page is unswept; an allocation that finds no available page sweeps the next
unswept page of its class (rebuilding the free list from the bitmap), and
each major slice sweeps a budget of pages. A page with nothing live goes
back to the free chunk (and its memory to the system past a threshold:
`MADV_FREE`/`DONTNEED`, as `RT_RELEASE` does today).

**Promoted during a cycle**: objects that minor collections promote while
marking is underway are allocated black (their bit set) as OCaml does, so a
cycle terminates; they are swept, if dead, by the next cycle.

**What stays.** The nursery, TLABs, minor collections (serial and
parallel), remembered sets, the release store of references, compressed
references, finalisers, weak slots, native handles and foreign peers keep
their shape; only "the old space" behind them changes. The copying old
space stays the default and the only one under `hxmc.gc=copying`; the two
are chosen at compile time (`Platform`-style constants), so a batch build
contains none of the low-latency code and pays nothing for it.

## Barriers

Incremental marking needs a write barrier that keeps the marker from
missing an object the mutator moves while marking. Two kinds:

- **Insertion** (Dijkstra): shade the new value. It needs a final
  re-scan of the roots (stacks, globals) with the world stopped, as Go's
  first concurrent collector found: that re-scan is a pause in proportion
  to the stacks.
- **Deletion** (Yuasa, snapshot at the beginning): shade the old value
  before it is overwritten. Everything reachable when marking starts is
  marked; nothing needs re-scanning at the end. OCaml 4 (`caml_modify`'s
  `caml_darken` of the old value in the mark phase) and OCaml 5 use this.

**hxmc takes the deletion barrier.** Its store already loads the old value
(`MemLower.setPtr`: `prev`, for the remembered set's skip of a slot that
held a young pointer), so the barrier adds one test of a global flag on
every reference store into a non-young object:

```
store val into slot of obj       (release store, as today)
if val young and obj not young and prev not young: remember slot   (today)
if marking and prev in the old space and prev unmarked: shade prev (new)
```

The fast path costs a load of `rt_marking` (a global the collector sets
at a cycle's start and clears at its end, kept in a register across a loop
where Opt can hoist it, which it cannot across a call) and a predicted
branch: about one instruction per reference store's cost today, which
x86-64 and arm64 fold into a compare-and-branch on memory where they can.
The slow path pushes `prev` onto the thread's mark buffer (an array like
the remembered set), drained by the next slice; it does not mark
itself, so the barrier's slow path stays a few instructions and never
takes a lock. Stores the barrier elides today keep eliding it where `prev`
is known to be young or null: Opt's dataflow of young objects (the
object allocated since the last GC point, `Frames`/`Opt`'s barrier
elimination) covers both barriers, since a young object's old fields are
never marked from it.

The cost to measure (step 2 below): the self-build in low-latency mode
with marking never active against the copying mode, which isolates the
barrier's fast path; then helder's frame times while a cycle runs.

**Other writes that drop references** need the same shading:
`barrierRange` (array blits, `rt_barrier_range`: the old contents of the
range shaded when marking, or the whole destination object greyed when
large), `Gc.storeCompact` (reflection into a compressed field),
`NativeArray` copies in the runtime, weak slot writes (`rt_weak_set`: a
weak slot is not a strong edge, so it needs none), and the runtime's own
stores into heap objects (maps' storage, StringBuf): any Haxe-level store
goes through the lowering and is covered; the runtime's hand-written ones
are listed in `Gc.hx`/`Arr`/`Maps` and each gets a `shade(prev)` or is shown
not to need one (it stores into a young object only).

**Roots** are not barriered (stacks, globals, the shadow stack's frames):
a cycle starts by marking from the roots in a short stop of the world
(greying what they reach, not scanning further), as OCaml 4 does at the
start of a cycle. With the deletion barrier this is the only root scan.
Stacks scanned once per cycle is the whole cost; helder's stacks are small.

## Pacing

Each minor collection ends with a major slice when a cycle is running.
OCaml 4's rule, which 5 keeps in spirit: a cycle must finish marking and
sweeping by the time the heap has grown by `space_overhead` percent of
what was live, so each slice does work in proportion to what the minor
collection promoted:

```
work = promoted × (100 + o) / o × (live + free) / live    (words to mark or sweep)
```

with `o` = `RT_SPACE_OVERHEAD` (120, as OCaml 5; `NativeGc.setSpaceOverhead`).
Marking counts words scanned, sweeping counts words of pages swept. A
cycle starts when the old space has grown by `o`% since the last one
ended (today's major limit plays the same role, `RT_OLD_GROWTH`). Work
that a slice owes and does not do (a minor collection too soon) is carried
to the next; a slice never exceeds a time cap (`RT_SLICE_US`, 2 ms by
default) unless the heap would otherwise reach the limit, where it finishes
the phase (the "full major" fallback: never worse than today's pause).

## The slice API

```haxe
// hxmc.NativeGc (both collectors; on the copying one, a no-op returning 0)
static function majorSlice(budgetUs:Int):Int   // work done in up to budgetUs µs; returns the work left in the cycle, 0 if none
static function setSpaceOverhead(percent:Int):Void
```

helder calls `majorSlice` between frames with what is left of the frame's
budget (`UiWindow`'s idle time before the next vsync), so that most of a
cycle's marking runs where the program would sleep, and the paced slices
after minor collections find little owed. OCaml's `Gc.major_slice n`
is this, with words for microseconds; a time budget is what a frame
loop knows. `GcStats` gains the cycle's phase, the slices' times and the
longest slice, and `RT_STATS` prints them.

## Ending a cycle

Marking ends when every mark stack and every thread's mark buffer is
empty: a short stop of the world drains the buffers and checks (as OCaml
5's last "mark" handshake). Then, still stopped, the work that needs a
consistent view, in proportion to its tables rather than the heap:

- **finalisers**: values unmarked are queued (as `majorCollect` does for
  values not copied), then marked with what they reach (an extra mark
  pass, usually tiny);
- **weak slots** (`sweepWeak`): an unmarked referent becomes null;
- **native handles and foreign peers** (`sweepNativesForeign`): an
  unmarked owner's handle is released;
- **ephemerons**: none today (weak maps are future work, [hxmc.md
  weak slots](../hxmc.md#the-collector)); OCaml 5's ephemeron phase is
  the model when they come.

Then sweeping starts (lazy, above). Nothing moves, so nothing needs
forwarding: weak slots and handles keep their addresses.

## Compressed references, mapped objects, the image

- **Compressed references** need nothing new: their values are absolute
  addresses below 32 GB, and the old space's pages are taken from the same
  window (`Gc.macWindow`'s segment on macOS, the low reservation on Linux)
  as today's regions. Non-moving makes it simpler: no forwarding through
  `GcCore.fwdLow` outside minor collections. The marker reads the compact
  map as every scan does (`cmapHalf`, `isCompactHalf`).
- **The image's static objects and mapped storage** (`MappedFile`, empty
  arrays, `""`) are outside the nursery and the old space: never marked,
  scanned or swept, as today never copied. The barrier's "prev in the old
  space" test excludes them (a page-table lookup, or the old space's
  bounds first). Static objects never hold heap references (`DataGen`
  writes only static addresses into them; Haxe statics are the globals
  table, a root).
- **Identity hashes** stay in the header; an object no longer moves after
  promotion, so nothing changes.

## Compaction

A non-moving heap fragments. OCaml 5 has no automatic compaction; 5.2
brought back `Gc.compact`, explicit. hxmc has a compacting collector
already: today's major collection. `NativeGc.compact()` in low-latency mode
runs it (stop the world, copy everything live into fresh pages, bump
allocated and then carved into size-class pages), so a program compacts
where a pause is acceptable (helder: on navigation, or when idle for a
while). The heap reports its fragmentation (free words in partly used
pages over live words) in `GcStats`, so a program can decide. No automatic
compaction in the first steps; one when fragmentation passes a threshold
and the program has been idle is a later option.

## Threads

hxmc's mutators stop the world for each minor collection (`Threads`), so
the first steps need no concurrent marking: slices run on the collecting
thread while the world is stopped, after the minor collection, exactly as
OCaml 4. The mark buffers are per thread (the barrier's slow path writes
its own), drained at each slice under the stop of the world.

Later, two steps toward OCaml 5:

- **Parallel slices**: a slice's marking shared with the helper threads
  that copy in parallel (#245's), on a shared work pool, bits set with an
  atomic OR (an already-set bit means another thread has it). Shortens a
  slice, not the barrier.
- **Concurrent marking**: a background marker thread between minor
  collections, the mutators running. The deletion barrier is what makes
  this possible: the marker's view is the snapshot; the barrier's buffers
  are handed to the marker at each minor collection. On arm64 the bitmap
  writes are atomic ORs, and the marker sees an object's initialisation
  through the mutator's release store of the reference it followed
  (`MIns.release`, as other threads do today), read with an acquire load.

## wasm32

Not done, by choice: the mode is native only and the define an error on
wasm32-wasi ([hxmc.md](../hxmc.md#the-collector), "Low latency"). What
follows was the plan, kept for if it is wanted.

wasm32 has its own collector (`rt/wasm/Gc.hx`: copying minors, a major
that compacts in place or copies when memory holds it) and no threads.
Pauses there are a browser's frame too, so the same mode applies, minus
threads: the size-class pages are taken from linear memory as its 1 MB
chunks are now, the bitmap beside them, the barrier the same Mir (lowered
by `WasmGen` as every store). It comes after the native steps, sharing the
allocator and the marker (the parts that are not `Os`-specific move to a
module both collectors use, as `GcCore` is today). `memory.grow` cannot
shrink, so a free page goes back to the free chunk, not the system.

## Steps

Each step tested with the GC cases (`Corpus` on the GC and thread cases,
`RT_VERIFY=1`, the `x10` lanes, `ParGcStress`, in both modes) and measured
on helder's HTML Standard (the perf lane: longest pause, total pause, RSS,
load time) and on hxmc's self-build (wall and CPU time, both modes).

Done (the mode as built: [hxmc.md](../hxmc.md#the-collector), "Low
latency"):

1. **The mode and the barrier.** 10% more code, 1 to 4% more time on
   the self-build with the barrier's test never taken.
2. **A non-moving old space, marked in one pause.** Built otherwise than
   above: not size classes but pages of 32 KB taken as spans, into which a
   minor collection still bump-allocates (its copies contiguous, as its
   scans need, so the minor collection and its parallel copy are
   unchanged), large objects on pages of their own; a page is freed
   when nothing marked is in it, and a live page keeps its dead objects
   (no free lists yet). Marking 720 MB took ~100 ms where copying it
   took ~300 ms: helder's longest pause 179 -> 82 ms already.
3. **Incremental marking and `majorSlice`.** Slices after minor
   collections (twice what each promoted, 5 ms at most, a debt carried),
   the barrier's buffer, allocation black, the end's stop (finalisers,
   weak slots, handles, the page sweep), `RT_VERIFY`'s check of the
   marks; `NativeGc.majorSlice`, which helder's idle hook calls instead
   of `collect(true)` with the mode (a change to helder's
   `App.collectIdle`, not in this repository). helder's longest pause
   181-199 -> 24 ms, the interactions' pauses 400-422 -> 43-49 ms.

Left:

4. **Free space in live pages reused** (free lists per size class built
   by the sweep, as above, or Immix's lines), and the sweep incremental:
   peak RSS is 10 to 17% over the copying collector's.
5. **`compact()`** and fragmentation in `GcStats`; the cycle's figures in
   `GcStats`.
6. **Parallel slices** (the helpers marking), then **concurrent marking**.
Windows runs it (x86-64 and arm64, CI's test jobs, the stress lanes
too), with serial copying. wasm32 keeps its copying collector (above).

## Open questions

- Pacing: a slice's budget against the cap. The self-build promotes
  ~9 MB a minor collection; its cycle falls behind a 5 ms cap and
  finishes in longer slices (21 ms the longest), where helder's stay
  within it.
- Whether the release store and the barrier's flag test fold into one
  sequence on arm64 (`stlr` has no addressing modes: the slot's address is
  computed first either way).
- The compilation server's heap: long-lived, few large pauses tolerated;
  its typical heap after a day of builds is the fragmentation test.
