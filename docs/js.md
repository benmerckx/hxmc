# JavaScript output

hxmc has its own JavaScript generator (`hxmc/src/hxmc/es`), beside the port
of Haxe's generator (Genjs, upstream's `genjs.ml`). A `--js` build uses it when
`-D js.mode` is set or the output is named `.ts`. Otherwise Genjs runs, and the
output is byte-identical to the reference compiler. A custom generator set by
a macro (`haxe.macro.Compiler.setCustomJSGenerator`) replaces both.

The output is ES2022 and nothing older: classes with static fields and
`static {}` blocks, `#private`, `??`, `?.`, arrows, `const` and `let`. The
generator brings its own `js.Boot`, `Type`, `Reflect` and `Std`
(`hxmc/portable/js/_std`), which replace the std's because they read the data
the generator writes ([Reflection](#reflection)).

## Flags

Flags are read once, before typing (`hxmc/src/hxmc/es/Options.hx`). A
combination that makes no sense is an error. `-` and `_` in a flag name are
the same.

`-D js.mode=<mode>` picks the layout:

| Mode | Output |
| --- | --- |
| `bundled` | One file, plus a file per split point ([Splitting](#splitting)). |
| `modules` | An ES module per Haxe module, the runtime `_hx.js`, and an entry file ([Modules](#modules)). TypeScript if the output is named `.ts` ([TypeScript](#typescript)). |
| `hot` | `modules`, and each build can patch the running program ([Hot reload](#hot-reload)). |

An output named `.ts` without `js.mode` means `modules` (and sets
`js.mode=modules`, for `#if js.mode`). `bundled` or `hot` with a `.ts` output
is an error.

| Flag | Modes | Effect |
| --- | --- | --- |
| `js.minify` | bundled | Minified output ([Minifying](#minifying)). |
| `js.minify=aside` | bundled | The normal output, plus a minified copy beside it: `<output>.min.js`, and `<name>_<hash>.min.js` per split file. |
| `js.minify.fields` | bundled | With `js.minify`: fields get short names too ([Field names](#field-names)). |
| `js.minify.fields=debug` | bundled | Fields get readable new names (`x_`, or `x_<n>` in a class family), with or without `js.minify`. For finding a name that should have been kept. |
| `js.minify.fields_report` | bundled | Prints which names were kept and why; `=names` lists each name. Needs `js.minify.fields`. |
| `js.chunk.base=<expr>` | bundled | Where split files load from, as a JavaScript expression. Default: the main file's address. |
| `js.chunk.hash_length=<n>` | bundled | Hash characters in a split file's name. Default 8. |
| `js.dts` | bundled | Writes `<output>.d.ts` for what `@:expose` exposes ([Declarations for a bundle](#declarations-for-a-bundle)). |
| `js.properties=off` | all | Properties stay accessor methods. Unset: they become JavaScript accessors, no report ([Properties](#properties)). |
| `js.properties=reported` | all | Properties become accessors, and the build prints what happened to each. |
| `js.order_report` | all | Prints how initialization was ordered: statics and `__init__`s that run late, modules the entry runs first, lazy statics, classes moved to their own file. |
| `js.serial` / `js.parallel` | all | Lower modules one after another, or in parallel even with `-D disable-parallelism`. Not both. |

A bundled-only flag in another mode is an error.

Standard Haxe flags it reads:

| Flag | Effect |
| --- | --- |
| `--debug`, `-D js-source-map`, `-D source-map` | A source map beside each file ([Source maps](#source-maps)). |
| `-D source-map=inline` | The map inside the file, as a `data:` URL. |
| `-D source-map-content` | The source text inside the maps. |
| `-D js-es` | Raised to 6 before typing, so the std's `#if (js_es >= 6)` code is used. |
| `-D js-enums-as-arrays` | Removed before typing: enum values are objects ([Enums](#enums)). |


## Splitting

```haxe
final a = 1, b = 2;
js.Bundle.split("something", () -> {
	ClassB.someMethod(a);
	return new ClassA(b);
}).then(x -> trace(x));
```

`js.Bundle.split(name, init)` returns a `js.lib.Promise` of what `init`
returns.

- **bundled:** `init` and the types only it needs (here `ClassA` and `ClassB`,
  unless other code uses them) go into `something_<hash>.js`, loaded with
  `import()`.
- **modules:** the call `import()`s the modules its code needs.
- **other generators:** `js.Bundle` (`hxmc/portable/js/Bundle.hx`) runs `init`
  a microtask later, so the program behaves the same.

`init` must be a function literal without arguments, and `name` a constant
string. `init` may capture `this` and locals that are never reassigned; the
split file gets copies of their values. Splits of the same name share a file,
and splits may nest.

A type goes into the main file if the main expression reaches it, if it is
exposed, required (`@:jsRequire`), always used by generated code, reached by no
code (kept, or used only by reflection), or has an `__init__` with raw
JavaScript. Otherwise it goes into the nearest file that is always loaded
before every file that uses it. A type with an `__init__` goes no lower than
the types that `__init__` modifies, so it runs before their code
(`hxmc/src/hxmc/es/Splits.hx`). A type's statics and `__init__` run when its
file loads.

The main file is `"use strict";` and one block, so nothing in it is global. It
loads as a classic script or a module (only a module with `@:js.import`).
Split files are ES modules, so the main file needs `import()`. They load
relative to `js.Bundle.base` if set, else relative to the main file's own
address (`-D js.chunk.base` overrides it). Loading goes through
`js.Bundle.import` (`importModule` in Haxe), a dynamic function that defaults
to `import()`. A program can replace it, for example to retry a failed load,
which browsers cache. A build deletes split files of the same names left by
earlier builds.

## Classes

A class becomes a JavaScript `class`, its statics static fields and its
`__init__` a `static {}` block. Statics and `__init__`s that cannot run there
because of a cycle run after all types, in order (`js.order_report` lists
them).

```js
class Circle {
	static count = 0;
	static UNIT = new Circle(1);
	constructor(r) {
		this.r = r;
		Circle.count++;
	}
	area() {
		return Math.PI * this.r * this.r;
	}
}
```

ES6 requires `super()` before `this`, but Haxe puts field initializers first.
The generator moves `super(...)` up when that cannot change behavior
(`SuperFirst.hx`). Otherwise the class constructs in two steps, as Genjs does
(`_hx_constructor`).

A method used as a value (`c.area`) is `$hx.bind(c, "area")`, which returns
the same function each time for the same object and method. Local functions
are arrows unless they use their own `this`, `super` or `arguments`.

## Properties

A property whose read and write access are each `get`, `set`, `null` or
`never` (at least one a call, neither `default`) becomes a JavaScript accessor of the
same name, so `o.get_x()` is `o.x` and JavaScript code uses the property as
Haxe code does. Its storage (`@:isVar`, `(get, null)`) is a `#private` field.
`js.properties` turns this off or reports it ([Flags](#flags)).

Limitations:

- A property, its overrides and the interface fields it implements change
  together or not at all. Not at all if one belongs to an extern, is
  redeclared or shadowed, or if the class extends an extern.
- Storage stays a normal field when code outside the class uses it, when
  reflection reads the class's fields, when a static is set after its class,
  or when untyped code names it.
- The `get_x`/`set_x` methods are kept as well when something needs them as
  methods: a setter call whose value is used (`a = o.x = v`), an accessor used
  as a value or named by a string, `Dynamic`, a structure or untyped code, or
  an accessor that is `dynamic`, `@:keep` or `@:expose`.
- `Reflect.getProperty` and reads through `Dynamic` call the getter, like
  hxcpp's `@:nativeProperty`.

In TypeScript output, accessors are typed and interfaces declare converted
properties as fields. A variable only the constructor writes is `readonly`.

## Reflection

Reflection data is stored under runtime symbols (`Symbol.for("haxe.<name>")`),
never under names a program field could have, and only when the program reads
it:

| Symbol | On | Written when |
| --- | --- | --- |
| `$hx.name` | class, enum: its path | the program reads class or enum names |
| `$hx.interfaces` | class | the program checks for an interface |
| `$hx.isInterface`, `$hx.fields` | an interface's value | the program checks for it |
| `$hx.fields` | class: its variables | `Type.getInstanceFields` |
| `$hx.properties`, `$hx.staticProperties` | class: kept accessor methods | `Reflect.getProperty`, `setProperty` |
| `$hx.index`, `$hx.enumOf` | enum constructor prototype | always |
| `$hx.constructs` | enum: constructor names | always |
| `$hx.closures` | object: bound methods | a method is used as a value |

The runtime `$hx` is the Haxe class `js.Hx`
(`hxmc/portable/js/Hx.hx`). Only the parts the program uses are
emitted, as program code.

The rest reads plain JavaScript. An object's class is its `constructor`; a
value is a class if it is a function with a read-only `prototype`.
`Type.resolveClass` looks in `$hx.classes`, filled only if the program calls
it. `Reflect.fields` is `Object.keys`.

`Std.isOfType` (and casts, `catch` by type) uses `typeof` for `Int`
(`(v | 0) === v`), `Float`, `Bool` and `String`, and `instanceof` for classes,
native classes and interfaces. An interface has a value
(`$hx.interface("pack.I")`) only if the program checks for it or resolves
classes by name.

## Enums

An enum is an object of its constructors:

```js
const Color = $hx.declareEnum({
	Red: null,
	Rgb: function(r, g, b) {
		this.r = r;
		this.g = g;
		this.b = b;
	},
	[$hx.name]: "Color"
});
```

- `new Color.Rgb(1, 2, 3)` makes a value; `Color.Red` is a single value.
- A value's arguments are its own fields (`v.r`), so `Object.keys` and
  `JSON.stringify` see only them. Its index and enum are on the prototype.
- `v instanceof Color.Rgb` and `v instanceof Color` work.
- `Type` functions use indices and `$hx.constructs`, so they still work when
  keys are minified.

Plain functions with `new` are as fast as classes, and read like the Haxe
enum. In TypeScript the enum's type is the union of its constructors'
interfaces, and a `switch` narrows on `v[index]` and is exhaustive. GADT
values whose result fixes the type arguments are cast where TypeScript cannot
follow.

## Minifying

`-D js.minify` gives types, module fields and locals short names (the most
used get the shortest) and drops whitespace. Untyped code (`js.Syntax.code`,
included files) is copied as is, and any name appearing in it is kept.
Reflection still sees Haxe paths.

### Field names

`-D js.minify.fields` also renames fields of classes and structures
(`hxmc/src/hxmc/es/FieldNames.hx`). It is bundled only, because modules are
imported by code that reads fields by name. A structure field is renamed the
same way everywhere, so values that unify still agree.

A name is kept where something outside the program may read it: extern
fields, fields read through `Dynamic`, string constants, words in untyped
code, `@:native` names, the public API of `@:expose`d classes, and names
JavaScript reads (`toString`, `then`).

A type is *shared*, and keeps all its field names, when its values cross into
or out of `Dynamic`, are passed to or received from an extern (except where
the extern's signature is a type parameter), or are read by name by
reflection or serializers (`Reflect.fields`, `JSON.stringify`,
`haxe.Serializer`, `haxe.Template`, ...). Mark a type `@:shared` for cases the
code cannot show, such as a value that goes into `Dynamic` and is read by name
elsewhere. `js.minify.fields=debug` and `js.minify.fields_report` help find
a name that should have been kept.

## Source maps

With a source map flag ([Flags](#flags)), each output file (main, splits,
`aside` copies, modules) gets `<file>.map`. Minified names map back to their
Haxe names, so stack traces and debuggers show Haxe names. Maps never change
the code or the split file hashes.

## Modules

With `js.mode=modules`, each Haxe module becomes an ES module at its path
(`pack/Module.js`) that exports its types under their own names:

```js
import { $hx } from "../_hx.js";
import { Model } from "../coconut/data/Model.js";

export class SiteInfo {
	static [$hx.name] = "memberapplet.SiteInfo";
	static DEFAULT = new SiteInfo({ product: "LJ", imagePath: "" });
	constructor(init) { ... }
}
```

Enums are `export const E = $hx.declareEnum(...)`; module-level fields are
`export function` and `export let`; the runtime is `_hx.js`. An abstract's
implementation is a plain object of its functions
(`export const A = { ... }`), unless it needs a class (`#private` storage,
lazy statics). Bundled output does the same.

The entry (the output file) imports the runtime, modules nothing else imports,
and the main class's module, then runs `main`. It may be a module's own file
(`--js out/Main.js`). A name differing from a module's file only in case
(`out/main.js` for `Main`) is an error.

### Run order

Modules run in import order, so statics run as their modules load, not all at
the end as in one file. The generator simulates the run order and fixes what
would break (`ModuleOrder.hx`):

- the entry imports some modules first, so super classes and the types
  statics use are ready;
- a class in an inheritance cycle between modules moves to its own file,
  `<module>.<Class>.js`;
- a static that would use something not yet defined is assigned after its
  file's classes;
- a static no order can make ready becomes lazy, initialized on first access:

```js
static #reporter;
static #reporter_ready = false;
static get reporter() {
	if (!CompactLogger.#reporter_ready) {
		CompactLogger.#reporter_ready = true;
		CompactLogger.#reporter = new Reporter();
	}
	return CompactLogger.#reporter;
}
```

`js.order_report` lists what was moved, reordered and made lazy.

Importing one module directly, without the entry, can still fail in a cycle.

### Externs, included files and `@:expose`

| Metadata | modules | bundled |
| --- | --- | --- |
| `@:jsRequire("m")` | `import * as X from "m"` if the extern is all statics or an enum abstract, else `import X from "m"` | `require("m")` |
| `@:jsRequire("m", "default")` | `import X from "m"` | `require("m").default` |
| `@:jsRequire("m", "Name")` | `import { Name as X } from "m"` (`"Name.Sub"` reads `Sub` from `Name`) | `require("m").Name` |
| `@:js.import(@star "m")` | `import * as X from "m"` | same, at the top of the main file |
| `@:js.import(@default "m")` | `import X from "m"` | same |
| `@:js.import("m")` | `import { X } from "m"` (the extern's name) | same |
| `@:js.import("m", "name")` | `import { name as X } from "m"` | same |

`m` in `@:js.import` may also be the name of a define holding the path. A
relative path (`./`, `../`) is relative to the output root. With `@:js.import`
the bundle is an ES module. For a CommonJS module, node gives named imports
only for exports it can find statically; use the default import otherwise.

Included files (`--macro includeFile`) run first, unchanged, from
`_hx_include.js`, and their top-level declarations become global.

In modules mode, `@:expose` makes the package's API: the entry file exports
what it names under the last part of its path, and nothing goes on the global
object. A class or module-level field is re-exported from its module
(`@:expose("lib.Circle")` on a class of `shapes/Circle.hx` gives `export {
Circle } from "./shapes/Circle.js"`). A static is exported with its value once
the program has loaded (`export const version = Circle.version;`), so a later
assignment does not show, as with Genjs. Two exports of the same name are an
error. In a bundle, `@:expose` puts classes, statics and module-level fields
on the global object, as Genjs does.

Assigning a module's variable from another module fails, because imports are
read-only.

### TypeScript

An output named `.ts` makes the modules TypeScript
(`hxmc/src/hxmc/es/TsWriter.hx`). Node runs it directly (type stripping), and
it checks with `tsc` under `strict` with `strictNullChecks` off, because Haxe
lets `Null<T>` be used as `T`.

- Classes, functions and locals carry their Haxe types, type parameters and
  inferred type arguments.
- Externs used by global path are declared in `_externs.d.ts`.
- Where Haxe accepts what TypeScript would not (`untyped`, `cast`, dynamic
  access), the value is `(e as any)`. Raw `js.Syntax.code` gets a
  `// @ts-ignore` per line.

An abstract is its own branded type (`export type A`), exported beside its
implementation object, so `import { A }` brings both. Branding follows Haxe's
conversions:

| Haxe | TypeScript |
| --- | --- |
| `A(V) from V to V` | `V` |
| `A(V) to V` | `V & B` |
| `A(V) from V` | `B \| V` |
| `A(V)` | `B` |

`B` is a brand of the abstract's path and underlying type. Core types, `Map`,
extern abstracts, `Any`, `haxe.Function`, `haxe.Constructible` and `haxe.Rest`
are not branded. The constructor is `A.new(...)`.

An enum abstract is a union of unit types, so a `switch` over it is
exhaustive: members of an ambient `declare enum` when it is `to V`, unique
symbols when it is not, `| V` when it is `from V`.

Strict TypeScript code should not import the modules directly:
`strictNullChecks` applies to the whole program, and the output would fail it.
Check the output separately, as a referenced project with
`strictNullChecks: false`, or compile it once to `.js` and `.d.ts` like a
library.

### Declarations for a bundle

`-D js.dts` (bundled only) writes `<output>.d.ts` for what `@:expose` puts on
the global object: each exposed class's public API under its path (members
only the class writes are `readonly`), abstracts as branded types under
`HxTypes`, and other types as `any`. For `modules`, the TypeScript output
serves as declarations.

## Hot reload

With `js.mode=hot`, a build can patch the program already running from the
previous build instead of restarting it. It is for development only. Classes
stay real ES classes with one identity, so a patch changes classes, enums and
functions in place; instances and statics stay, and the next call runs new
code.

Each build writes `_hx_hot.json` next to the entry, with a hash per part of
each declaration. The next build compares against it:

- if every change can be patched, it writes `_hx_hot/<n>.js` and names it as
  `patch`; importing that file applies it;
- otherwise it names the reason as `reload`, and the program must restart;
- if nothing changed, neither.

| Change | Effect |
| --- | --- |
| A method (static, instance, getter, setter) edited, added or removed | the new one runs |
| A constructor or variable initializers | new instances use the new constructor |
| A variable added | new instances have it; old ones get its initial value on first read, or `undefined` if that depends on constructor arguments |
| A static added | defined |
| A static's value changed | nothing: the running value stays, `__init__` does not rerun |
| The super class | the class and instances inherit from the new one |
| An enum constructor added or changed | applied; existing values keep their identity |
| An abstract's or module-level function | the new one runs |

A restart is needed when an enum constructor is removed or moved, a file's
exports change (a class added to an existing module, a module function added
or removed), another kind of declaration changes (an interface), or the patch
needs runtime parts the running program lacks.

A patch is an ordinary module that imports what it changes and calls
`js.Hot` (`hxmc/portable/js/Hot.hx`):

```js
import { Counter } from "../Counter.js";
import { Hot } from "../js/Hot.js";

Hot.apply([
	Hot.cls(Counter, class Counter$hot {
		describe() {
			return "n=" + this.n;
		}
	}, {})
]);
```

Everything is built before anything changes, so a failing patch changes
nothing. To make patching possible, hot output differs from `modules`: each
constructor first checks whether a patch replaced it, the generator's
`#private` fields become symbol-keyed fields, and a bound method looks up the
method at call time (so listeners run new code).

Limitations: functions the old code already created (a lambda passed as a
callback) keep their old code. After a restart, delete `_hx_hot.json` or build
once more, so the next build compares against what is running.

## Differences from Genjs at run time

- No `__name__`, `__interfaces__`, `__properties__`, `__ename__`,
  `__constructs__`, `_hx_index`, `__enum__` or `__params__`. Reflection data is
  under symbols, invisible to `Reflect.fields` and `JSON.stringify`, and only
  present where the program reads it.
- `Std.string` of a class is `<function>`; of an enum, its constructors'
  object. An enum value prints as `Rgb(1,2,3)`.
- An enum value is an object of its arguments, never an array.
- Bound methods are cached in a `Map` under a symbol: no `hx__closures__`,
  `__id__` or `$haxeUID`.
- `Type.getInstanceFields` lists methods before variables.
- Properties are JavaScript accessors where possible, so `get_x`/`set_x` may
  not exist. `Reflect.getProperty` finds the ones that do only through
  `$hx.properties`.
- A property whose storage is `#private` is not a field to reflection on an
  untyped value: `Reflect.field` calls the getter, `Reflect.setField` the
  setter (throwing without one), and `Reflect.fields` and `JSON.stringify`
  skip it.
- No `$hxClasses`, `$hxEnums`, `$global`, `$estr` or `HxOverrides.iter`.

## Development

`make jsgen` builds `bin/jsgen/haxe`, the port's command line with this
generator, in seconds. `make jsgen-check` (`CASES=...` for some) builds the
cases in `hxmc/test/jsgen/cases` with Genjs and with this generator in several
modes (`hxmc/test/JsGenCheck.hx`), runs them under node and compares the
output. `make jsgen-suites` runs upstream's `tests/unit` as bundled, modules
and TypeScript ([testing.md](testing.md)). The npm package's `haxe` includes
the generator.
