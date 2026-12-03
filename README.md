# hxmc

hxmc is two things in one compiler:

- **A faithful port of the Haxe compiler**, from OCaml to Haxe. It gives the
  same output as upstream Haxe at its pinned commit: byte-identical HXB and
  target output, the same `--interp` runs, the same display and server
  answers.
- **A Haxe target for native code and WebAssembly**, with its own code
  generator and linkers. It needs no C compiler, assembler, system linker or
  SDK, and it cross-compiles to every target from any host.

The compiler is distributed through npm. Website, benchmarks and a
playground: <https://haxe-in-haxe.ben.mk>.

## Status

| | |
| --- | --- |
| **Supported** | |
| Compiler port | Haxe 5.0.0-preview.1, upstream commit `d3d74a9` |
| Native targets | Linux, macOS, Windows; x86-64 and ARM64 |
| WebAssembly | `wasm32-wasi` (node, wasmtime, browsers) |
| Macros | Eval, as upstream |
| Coroutines | upstream's `TestCoroutines` passes natively and on wasm32-wasi |

## Install

```sh
npm i -D @hxmc/cli      # node 22+; then `npx haxe` (or `npx hxmc`)
```

`haxe` is the full Haxe command line with hxmc built in. Every Haxe target
works as usual (`--js`, `--interp`, ...), and `--custom-target hxmc=<out>`
writes an executable.

npm installs the native compiler for your machine (Linux, macOS or Windows;
x86-64 or ARM64) with the runtime objects of its targets. To cross-compile
for another of those machines, install its package too, with `--force`:

```sh
npm i -D --force @hxmc/win32-x64   # windows-x86_64's runtime objects
```

## Quick start

```hxml
# build.hxml
-cp src
-main Main
--custom-target hxmc=bin/app
# -D hxmc.target=windows-x86_64   # cross-compile
```

```sh
npx haxe build.hxml && ./bin/app
npx haxe --dev build.hxml          # rebuild and rerun on every save
```

## Documentation

| | |
| --- | --- |
| [docs/using.md](docs/using.md) | user guide: targets, options, outputs, libraries, the module cache, debugging, limitations |
| [docs/interop.md](docs/interop.md) | calling C, struct values, Objective-C, COM, Java (JNI) and the low-level API |
| [docs/js.md](docs/js.md) | hxmc's JavaScript generator (`-D js.mode=bundled`): code splitting, reflection, enums, minified fields, source maps, ES modules, TypeScript |
| [docs/dev.md](docs/dev.md) | the dev loop's protocol, for libraries that keep state across reloads |
| [docs/development.md](docs/development.md) | contributing: layout, building, bootstrap |
| [docs/testing.md](docs/testing.md) | tests, CI and benchmarks |
| [docs/porting.md](docs/porting.md) | rules for changes to the port (`haxe/src`) |
| [docs/hxmc.md](docs/hxmc.md) | how the target works: pipeline, runtime, collector, linkers |
| [ROADMAP.md](ROADMAP.md) | direction and what comes next |
| [docs/plans/](docs/plans/README.md) | open designs, by area |

## Building from source

```sh
git submodule update --init
make hxmc        # the tool (node runs the committed stage0 on first use)
make port        # bin/port/haxe: the port with every generator
make quick       # after every change to hxmc
make help        # everything else
```

This needs GNU make, node 22 and git. zig is needed only to rebuild the
runtime objects, which are normally downloaded. See
[docs/development.md](docs/development.md).

## License

The compiler port (`haxe/src`) is GPL-2.0-or-later, like the Haxe compiler it
is translated from, and so is a built compiler as a whole. Everything else,
including the hxmc target, its runtime and std, is MIT. See [LICENSE](LICENSE).
