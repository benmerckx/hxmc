# Plans: numbers in Dynamic without boxes

Issue #248. A `Float` stored in a `Dynamic` is a heap box (`Boxes.boxFloat`),
and so is an `Int` outside the static small ones. The values of type
parameters already avoid that: they are tagged 64-bit words
([hxmc.md](../hxmc.md#values-of-type-parameters), `hxmc.rt.Tagged`). This
note records why `Dynamic` itself does not switch to that encoding now, what
it would gain, and the opt-in type proposed instead.

## What the boxes cost

`hxmc/test/micro/DynInterpBench` measures it. Each kind is paired with
the same loop over 64-bit words in `Tagged`'s encoding (`Words`), and
each pair gives the same checksum. macOS arm64, ns per step, the least of
7 interleaved runs (the boxed loops' allocation from `RT_STATS=1`):

| Kind | Boxed (Dynamic) | Words | Allocated by the boxed loop | Promoted |
| --- | --- | --- | --- | --- |
| `sum`: a Float accumulated in a local | 13.25 | 14.51 | 1155 MB | 0 |
| `interp`: the stack machine | 22.75 | 16.98 | 331 MB | 0 |
| `env`: results stored in an old array of 1024 slots | 6.47 | 1.86 | 576 MB | 2 MB |

- **A box that dies young costs almost nothing.** `sum` allocates a box per
  step, yet its 289 minor collections take no measurable time. Allocation
  is a bump of the nursery's pointer, and nothing survives. The words are
  slower there: their encoding (NaN made canonical) and decoding (the kind
  tested) sit on the loop's chain of dependent instructions.
- **A box stored into an object that lives long is what costs.** In `env`,
  each store into the old array goes through the barrier and remembers the
  slot. Each minor collection then copies the boxes those slots hold, and
  some are promoted. That loop is 3.5 times slower. It matches the issue's
  profile of an interpreter: 7% in `hx_box_float`, 12% in the barrier and
  in copying boxes.
- **An interpreter falls in between.** Its stack and environment are long
  lived, its temporaries are not: `interp` gains 25%.

## Why Dynamic does not switch

The encoding is sound for the collector: a scalar's word is at or above
2^49, outside every heap range. Two things make the switch broad and risky,
not the encoding itself.

**Every runtime function that takes a `Dynamic` would decode by tag first.**
Today the runtime reads a `Dynamic` as an address:

- 216 `Mem.addr` calls in 23 files of `hxmc/std` (66 in `Dyn.hx` alone);
- 87 type-index reads;
- the boxes' type tests in 9 files.

They cover `Std.string`, `==` and `Reflect.compare`, `Reflect` and `Type`
(`typeof`, `getClass`, fields of a number), string concatenation and
`StringBuf.add`, Json and the serializer, `Array`'s methods on
`Array<Dynamic>` (`indexOf`, `remove`, `sort`, `join`), structures' added
fields, `ObjectMap`'s identity hashes, and `EvalCompat`. Then come the bridges: the Mir macros' values crossing to the
compiler's Eval-compatible host, and the foreign-object kinds (Objective-C,
COM, JNI), whose boxes are references the runtime tests by type. Each is a
place where a word read as a reference crashes the program instead of
failing a test. `-D hxmc.verify-tags` finds such a read only when a test
reaches it.

**The compiler's rule "a word is never Dynamic" would invert.** Today a
word is converted at every boundary into `Dynamic` (`FnLower.coerce`, 149
`TRef(RAny)` sites in `FnLower`), and the build checks it (`TagCheck`). Three
things follow from that rule:

- `Dynamic` storage holds references only (`Lower.stored`: `Array<T>`'s
  elements, structures' fields, the runtime's arguments).
- An unchecked cast from `Dynamic` to a class, enum or function type
  passes the value as it is. A number cast so is a box of the wrong type
  today, an object the program can still read. Holding words, it would be
  a scalar's bits read as an address.
- Identity changes: two boxes of 1.5 are two keys of an `ObjectMap`
  today (a `Map<Dynamic, Int>` has one), one key as words.

These are semantic changes beyond the representation. The corpus and
upstream's suites would show some of them, not all.

A partial switch would leave `Dynamic` with two encodings of a number: a
box from code not yet converted, a word from code that is. Every reader
would then need both. That is the cost of the full switch without its
guarantee.

## Proposed: an opt-in type, `hxmc.Value`

An abstract the compiler lowers as it lowers a type parameter, to
`TRef(RTag)`:

- **Conversions come with it.** Locals, fields, arguments and closures'
  captures of type `Value` are words, with `FnLower.coerce`'s conversions
  and `TagCheck`'s guarantee. It converts to and from `Dynamic` as `T`
  does: an Int or Float inline, a scalar boxed on its way to `Dynamic`.
- **Its arrays hold words.** `Array<Value>` and `Vector<Value>` store words,
  unlike `Array<T>`. That is the one new rule `Lower.stored` needs, and what
  `env` and an interpreter's stack need. `Array`'s methods that read
  elements as `Dynamic` decode them (`hx_aget_t_slow` already encodes an
  element read as a word).
- **Its tests are tag checks.** `Std.isOfType(v, Int)` and `(v, Float)` on
  a `Value` become a tag check inline, completing #249's inline tests
  (today `hx_tag_is`).
- **Its operators** are `+ - * / %` and comparisons by kind: Int with Int
  stays an Int, any Float makes a Float, as `Dynamic`'s do.

Code that keeps numbers in `Dynamic` (an interpreter, a JSON-like tree)
moves its hot storage to `Value` and keeps `Dynamic` elsewhere. `Dynamic`'s
semantics and every runtime path stay as they are.

Steps:

1. `hxmc.Value` lowered to `RTag`, with conversions and `Std.isOfType`
   inline.
2. `Array<Value>` and `Vector<Value>` holding words, with `Array`'s methods.
3. Operators, then `DynInterpBench`'s `Words` written over `Value`, which
   must match its 64-bit integer loop.

Whether `Dynamic` itself switches later is decided on those measurements,
with every reader of `Dynamic` listed above converted and verified first.
