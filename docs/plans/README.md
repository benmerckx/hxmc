# Plans

Open designs and decisions, by area. Each file lists open items only:
what, why, and the approach decided. What comes next and in which order:
[ROADMAP.md](../../ROADMAP.md). What is built: [docs/](../hxmc.md).

| | |
| --- | --- |
| [compiler.md](compiler.md) | the module cache, faster rebuilds, macro-heavy builds, Mir macros, code generation at run time |
| [runtime.md](runtime.md) | the collector, pauses, background work, system calls, TLS and the event loop |
| [low-latency-gc.md](low-latency-gc.md) | an opt-in low-latency collector (`-D hxmc.gc=low-latency`): a non-moving old space marked and swept in slices, as OCaml's |
| [io.md](io.md) | completion-based I/O (io_uring, IOCP): off-heap buffers, system calls, blocking calls |
| [heap-layout.md](heap-layout.md) | the object header, Bytes, strings and arrays |
| [dynamic-words.md](dynamic-words.md) | numbers in `Dynamic` without boxes: why `Dynamic` keeps its boxes, the opt-in `hxmc.Value` proposed instead, measurements |
| [codegen.md](codegen.md) | escape analysis, allocation folding, debugging information |
| [llvm.md](llvm.md) | experimental: Mir through LLVM (`-D hxmc.llvm`), the mapping, status and next steps |
| [native-perf.md](native-perf.md) | the native back end as fast as LLVM: the gap harness, measurements, missed transformations |
| [targets.md](targets.md) | WebAssembly, Android, iOS, Windows, Linux, macOS |
| [dev-loop.md](dev-loop.md) | the dev loop: faster reloads, snapshot hooks, Windows, iOS devices |
| [lowlevel.md](lowlevel.md) | C interop and low-level Haxe: native memory, manual memory, value enums |
| [simd.md](simd.md) | SIMD: the design record of `hxmc.simd` (prior art, semantics, ABIs, benchmarks), 256-bit vectors, auto-vectorization |
| [objc.md](objc.md) | Objective-C: the decisions behind it, declarations from the headers, blocks, memory |
| [com.md](com.md) | COM: the decisions behind it, declarations from Windows' metadata, WinRT |
| [jni.md](jni.md) | JNI: the decisions behind it, the glue a packager writes (the manifest, the proxies), the bridge |
| [foreign-objects.md](foreign-objects.md) | foreign objects: the kind table Objective-C, COM, GObject and JNI plug into, its hooks and threading rules |
| [packaging.md](packaging.md) | npm, haxelib, verified native builds |
| [math.md](math.md) | correctly rounded math |
| [haxe-versions.md](haxe-versions.md) | parked: any Haxe version per project |
