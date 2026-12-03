package hxmc.es;

import haxe.io.Path;
import core.Globals;
import core.Globals.*;
import core.Ast;
import core.TType;
import core.TFunctions.*;
import core.Meta;
import core.Error;
import core.Texpr;
import generators.Gctx;
import generators.Genjs;
import hxmc.es.Splits;
import hxmc.es.Options;
import hxmc.es.Es;
import hxmc.es.StaticsPlacement;

using StringTools;

// a type the output has a value of, in the order of initialization (Haxe's: com.types)
class Item {
	public final t:ModuleType;
	public final index:Int;
	public final sym:Sym;
	public final path:String;
	// the file it is in (0: main, else a split's: Splits)
	public var file = 0;
	// a class's statics with a value (not methods), in source order
	public final statics:Array<TClassField> = [];
	// where each static goes: its class's body (true) or after every class of its file (false)
	public final inBody = new Map<TClassField, Bool>();
	// (modules) those not in the body assigned after its file's classes (the others lazy)
	public final atEnd = new Map<TClassField, Bool>();
	// (modules) the others, lazy
	public final lazy = new Map<TClassField, Bool>();
	public var initInBody = true;
	// (modules) its `__init__` runs in the entry
	public var initLate = false;
	// its code, lowered (Lowering): a class's declaration, its statics' values, its `__init__`'s, its module's functions
	public var decl:Null<ClassDecl> = null;
	public final values = new Map<TClassField, Ex>();
	public var init:Null<Array<St>> = null;
	public final fns = new Map<TClassField, Fn>();
	// (a class) the field of each of its declaration's members that is a method's (Properties)
	public final memberFields:Array<Null<TClassField>> = [];

	public function new(t, index, sym, path) {
		this.t = t;
		this.index = index;
		this.sym = sym;
		this.path = path;
	}

	public var cls(get, never):Null<TClass>;

	function get_cls() return switch t {
		case TClassDecl(c): c;
		case _: null;
	}
}

// (TypeScript) what code names as types: other files' bindings (by their files), the runtime's `EnumValue`
class TypeNames {
	public final needs = new Map<Sym, Int>();
	public var enumValue = false;

	public function new() {}

	public function addTo(n:TypeNames) {
		for (s => from in needs) n.needs.set(s, from);
		if (enumValue) n.enumValue = true;
	}
}

// an output file: main, or a split's (its Splits.Chunk)
class OutFile {
	public final id:Int;
	public final chunk:Splits.Chunk;
	public final items:Array<Item> = [];
	// the bindings of other files it uses (by the files they are in)
	public final needs = new Map<Sym, Int>();
	// (TypeScript) what its code names as types (those of other files it does not use as values: imported as types)
	public final names = new TypeNames();
	// its split initializers, in the order of their indexes
	public final inits:Array<Fn> = [];
	public var file:Null<String>;
	// (modules: its path in the output, the files it imports in their order)
	public var path:Null<String>;
	public var deps:Array<Int> = [];
	// the source map of its text (Generator.newMaps)
	public var smap:Null<SourceMap> = null;
	// (modules) the names it has for the bindings it imports where its own are theirs; the names it has (ModuleWriter.aliases)
	public final alias = new Map<Sym, String>();
	public var taken:Null<Map<String, Bool>> = null;

	public function new(id, chunk) {
		this.id = id;
		this.chunk = chunk;
	}
}

// hxmc's JavaScript generator (docs/js.md), beside the port's (Genjs), for a program compiled with --js and
// -D hxmc.js=<mode> (Options):
//   es          a main file, and a file per split point (js.Bundle.split, hxmc/portable/js/Bundle.hx), loaded when the
//               split is called (Bundler)
//   es-modules  an ES module per Haxe module (ModuleWriter; -D js.mode=hot: HotWriter)
// in JavaScript, or TypeScript with an output named `.ts` (TsWriter). A generator a macro sets
// (haxe.macro.Compiler.setCustomJSGenerator) comes after, and replaces it.
//
// What every output has is here: the types collected, their code lowered (Lower, in parallel), what it uses replayed,
// each file's declarations assembled (body) and printed. The layout decides which file a type is in, the names, and
// what is written; TypeScript adds its types and casts.
//
// Classes are classes with their statics in their bodies, where the code that initializes them can run there (the
// types it reaches are declared and initialized before); the others, and the `__init__`s that cannot run in a
// `static {}` block, run after every type of the file is declared, in Haxe's order (docs/js.md,
// Classes).
abstract class Generator {
	final com:Gctx;
	final splits:Splits;
	final files:Array<OutFile> = [];
	final items:Array<Item> = [];
	final byPath = new Map<String, Item>();
	final byFlat = new Map<String, Item>();
	// the externs with an `__init__`, and its code
	final externInits:Array<TClass> = [];
	final externInitCode = new Map<TClass, Array<St>>();
	final moduleFields = new Map<String, Sym>();
	final moduleFieldOwner = new Map<String, Item>();
	final globals = new Map<String, Sym>();
	final rtUsed = new Map<String, Bool>();
	// the files that use the runtime
	final rtFiles = new Map<Int, Bool>();
	final refs = new Map<String, Bool>();
	final rawWords = new Map<String, Bool>();
	final localNames = new Map<String, Bool>();
	// the interfaces the code takes as values (instanceof)
	var interfaceValues = false;
	// externs with @:jsRequire, and with @:js.import (esm: an `import`, in a bundle too)
	final requires = new Map<String, {sym:Sym, module:String, path:Null<String>, whole:Bool, esm:Bool}>();
	var mainCode:Array<St> = [];
	final kids = new Map<TClass, Array<TClass>>();
	final splitCalls = new haxe.ds.ObjectMap<TExpr, SplitPoint>();
	// the file being lowered
	var current = 0;
	// what the generator is asked to do (Options)
	final options:Options;
	// the layout: bundled (-D js.mode=bundled), or modules (-D js.mode=modules); one of them
	// TypeScript's output (an output named `.ts`, es-modules: TsWriter)
	final typed:Bool;
	final ext:String;
	// where the statics go (StaticsPlacement)
	final placement:StaticsPlacement;
	// the properties as accessors (Accessors)
	final accessors:Accessors;
	// the splits' loading (SplitImports)
	final splitImports:SplitImports;

	public function new(com:Gctx, options:Options) {
		this.com = com;
		this.options = options;
		splits = new Splits(com);
		for (c in splits.chunks) files.push(new OutFile(files.length, c));
		typed = options.layout.match(Modules(Ts));
		placement = newPlacement();
		ext = typed ? ".ts" : ".js";
		accessors = new Accessors(this);
		splitImports = new SplitImports(this);
		for (s in splits.splits) {
			splitCalls.set(s.call, s);
			if (!splitKeys.exists(s.name)) splitKeys.set(s.name, new Sym(SRuntime, Printer.quote(s.name)));
		}
		stdPaths = [for (p in com.classPaths.filter(p -> p.isStdPath() || p.scope == StdTarget)) core.Path.getFullPath(p.path)];
	}

	// the std's modules the generator has its own of (hxmc-es: js.Boot, Type, Reflect, Std), before the std's: beside
	// js.Bundle (hxmc/portable, MkStd's hxmc-portable), as the std has js/ and js/_std/
	static function overrideStd(com:context.Common.CommonContext) {
		var base = null;
		com.classPaths.iter(cp -> if (base == null && cp.path != "" && sys.FileSystem.exists(haxe.io.Path.addTrailingSlash(cp.path) + "js/Bundle.hx"))
			base = haxe.io.Path.addTrailingSlash(cp.path) + "hxmc-es/");
		if (base == null || !sys.FileSystem.exists(base))
			core.Error.abort("js.mode: hxmc's std for JavaScript (hxmc-es beside js/Bundle.hx) is not on the class path", core.Globals.nullPos);
		com.classPaths.add(new core.ClassPath.DirectoryClassPath(base + "_std/", StdTarget));
		com.classPaths.add(new core.ClassPath.DirectoryClassPath(base, StdTarget));
	}

	public static function install() {
		var prev = compiler.Compiler.beforeTypingHook;
		compiler.Compiler.beforeTypingHook = function(com, actx) {
			if (prev != null) prev(com, actx);
			if (!com.platform.match(Js)) return;
			var options = Options.parse(com.defines, com.file, com.debug);
			if (options == null) return;
			// (implied by an output named .ts: set, for `#if js.mode`)
			if (!core.Define.rawDefined(com.defines, "js.mode")) core.Define.rawDefineValue(com.defines, "js.mode", "modules");
			// (the std's `#if (js_es >= 6)` code, before typing)
			if (generators.Gctx.getEsVersion(com.defines) < 6)
				context.Common.defineValue(com, core.Define.JsEs, "6");
			overrideStd(com);
			// (the runtime, which the generator writes as `$hx`: Runtime)
			actx.classes.push({pack: ["js"], name: "Hx"});
			// (-D js.mode=hot: the running program's side of a patch, which its classes' constructors and its patches call)
			if (options.layout.match(Modules(Hot))) actx.classes.push({pack: ["js"], name: "Hot"});
			// (an enum is a class)
			core.Define.rawUndefine(com.defines, "js_enums_as_arrays");
			// (TypeScript: the enum abstracts' values, as typing left them, before DCE removes the fields it inlined)
			com.callbacks.addAfterTyping(types -> Casts.recordEnums(types));
			com.jsGen = () -> Generator.generate(context.Common.toGctx(com), options);
		}
	}

	// (writer: the generator a compiler of its own writes with; else the layout's)
	public static function generate(com:Gctx, options:Options, ?writer:(Gctx, Options) -> Generator) {
		// (the runtime, js.Hx, and the classes a compiler adds parts of `$hx` with: no types of the output's, which no pass
		// sees; the generator writes them as `$hx`, Runtime)
		var runtime:Array<TClass> = [];
		var i = 0;
		while (i < com.types.length) switch com.types[i] {
			case TClassDecl(c) if (c.clPath.pack.length == 0 && c.clPath.name == "$hx"):
				runtime.push(c);
				com.types.splice(i, 1);
			case _:
				i++;
		}
		SuperFirst.run(com);
		filters.ES6Ctors.rewriteCtors(com);
		var c:Generator = if (writer != null) writer(com, options) else switch options.layout {
			case Bundled(b): new Bundler(com, options, b);
			case Modules(Hot): new HotWriter(com, options);
			case Modules(Ts): new TsWriter(com, options);
			case Modules(Esm): new ModuleWriter(com, options);
		}
		c.runtimeClass = runtime.length > 0 ? runtime[0] : null;
		c.runtime = new Runtime(c.runtimeClass);
		for (r in runtime.slice(1)) c.runtime.add(r);
		inline function phase(name:String, f:Void->Void) {
			var stop = core.Timer.startTimer(com.timerCtx, ["generate", "js", name]);
			f();
			stop();
		}
		phase("collect", () -> c.collect());
		phase("lower", () -> c.lowerAll());
		phase("place", () -> {
			c.place();
			c.name();
		});
		phase("write", () -> c.write());
	}

	// ------------------------------------------------------------------ the layout's: what Bundler, ModuleWriter (and
	// HotWriter, TsWriter) do differently

	abstract function newPlacement():StaticsPlacement;

	// the file of a type (m: its module)
	abstract function itemFile(t:ModuleType, m:ModuleDef):Int;

	// the names of the types, the requires' and the layout's own bindings (`named`: those untyped code names)
	abstract function layoutNames(taken:Map<String, Bool>, named:Map<Int, Bool>, pick:(Sym, String, Map<String, Bool>) -> Void):Void;

	abstract function writeFiles():Void;

	// (the bundle: a split's initializers, functions of their captures, in its file; modules: none, its code is where it
	// is called, splitsInline)
	function splitInits(unit:(Int, Lowering->Void)->Void) {}

	function splitsInline():Bool return true;

	// the names no binding takes (the bundle: its code's locals', the runtime's globals)
	function reserveNames(taken:Map<String, Bool>) {}

	// (the bundle's names: a binding used, a scope entered, a binding declared in it)
	function used(s:Sym) {}

	function enterScope() {}

	function declare(s:Sym) {}

	// whether loading file f matters (modules: a file of no value is imported for its types only)
	function hasValue(f:OutFile):Bool return true;

	// a printer of file f's code (`names`: what a part of it names, TsWriter)
	function preparePrinter(p:Printer, f:OutFile, names:TypeNames) {}

	// what untyped code declares at its top level, made global
	function globalized(init:Array<St>):Array<St> return [];

	// (an item's declaration, as written in its file: `pieces`, its class, object or enum)
	function declared(file:OutFile, item:Item, pieces:Array<St>, decl:Null<ClassDecl>, object:Null<Array<Prop>>, enumArgs:Null<Array<Ex>>) {}

	// a class's declaration as its file has it
	function writtenClass(item:Item, cls:ClassDecl):ClassDecl return cls;

	// (a module's fields, before their declarations: what else the file has of them, `deferredStatics`)
	function beforeModuleFields(item:Item, c:TClass, deferredStatics:Array<St>) {}

	// (modules) a static its module cannot initialize as it runs
	function lazy(item:Item, f:TClassField, v:Ex):Array<Member> return [];

	// ------------------------------------------------------------------ what TypeScript's output adds (TsWriter)

	// the binding of an enum value's index's key (null: the runtime's)
	function enumIndex():Null<Sym> return null;

	// (a split's code done: what it uses, imported by the caller too)
	function splitDone(split:Int, caller:Int) {}

	// the names of the layout's own bindings, apart from the program's
	function ownNames(pick:(Sym, String) -> Void) {}

	// a method's, a constructor's, an abstract's method's function
	function method(f:TClassField, l:Fn) {}

	function constructor(c:TClass, l:Fn) {}

	function staticMethod(c:TClass, f:TClassField, l:Fn) {}

	// a class's members declared beside its code
	function declarations(c:TClass, member:(Member, ?TClassField) -> Void) {}

	// a static variable of no value in the class (null: none)
	function staticDeclaration(c:TClass, f:TClassField):Null<Member> return null;

	// a class's static assigned from outside it: what is assigned, and its value
	function staticAssigned(item:Item, c:TClass, f:TClassField, target:Ex, value:Ex):{target:Ex, value:Ex}
		return {target: target, value: value};

	// an enum abstract's values, by name, its object has as they are
	function enumConsts(a:TAbstract, c:TClass, name:String):Map<String, Ex> return new Map();

	// what a file has first
	function fileTypes(file:OutFile, body:Array<St>) {}

	// ------------------------------------------------------------------ the types

	function isRequire(c:TClass):Bool return hasClassFlag(c, CExtern) && (Meta.has(Meta.JsRequire, c.clMeta) || Meta.has(Meta.JsImport, c.clMeta));

	// (modules) a @:jsRequire extern of no path that stands for the module's exports, not its default export: an enum
	// abstract's values, or a class of statics only (`import * as`, as genes has it)
	static function wholeModule(c:TClass):Bool return switch c.clKind {
		case KAbstractImpl(a): Meta.has(Meta.Enum, a.aMeta);
		case KNormal: !hasClassFlag(c, CInterface) && c.clSuper == null && c.clConstructor == null && c.clFields.length == 0
			&& !Lambda.exists(c.clStatics, f -> Meta.has(Meta.SelfCall, f.cfMeta));
		case _: false;
	}

	// an extern's @:js.import, as Genjs has it: `(@star m)` all of m's exports, `(@default m)` its default export, `(m)` the
	// export of the extern's name, `(m, name)` that one; m a string, or a define's name, its value
	function jsImport(c:TClass, s:Sym) {
		var m = Meta.get(Meta.JsImport, c.clMeta);
		function err():Dynamic return Error.abort("Unsupported @:js.import format", m.pos);
		function module(e:Expr):String return switch e.expr {
			case EConst(String(mod, _)): mod;
			case EConst(Ident(d)):
				core.Define.rawDefined(com.defines, d) ? compiler.Helper.unquote(core.Define.rawDefinedValue(com.defines, d))
					: Error.abort("Define " + d + " with js library path is not specified", m.pos);
			case _: err();
		}
		function flag(sm:MetadataEntry, name:String) return sm.exprs.length == 0 && (sm.meta : core.MetaList.StrictMeta).match(Custom(_ == name => true));
		return switch m.exprs {
			case [{expr: EMeta(sm, e)}] if (flag(sm, "star")): {sym: s, module: module(e), path: null, whole: true, esm: true};
			case [{expr: EMeta(sm, e)}] if (flag(sm, "default")): {sym: s, module: module(e), path: "default", whole: false, esm: true};
			case [e]: {sym: s, module: module(e), path: c.clPath.name, whole: false, esm: true};
			case [e, {expr: EConst(String(name, _))}]: {sym: s, module: module(e), path: name, whole: false, esm: true};
			case _: err();
		}
	}

	function collect() {
		// (what an instance's call may run: the classes extending a class, and those implementing an interface, or an
		// interface extending it; reaches)
		function kid(parent:TClass, c:TClass) {
			var l = kids.get(parent);
			if (l == null) kids.set(parent, l = []);
			l.push(c);
		}
		for (t in com.types) switch t {
			case TClassDecl(c):
				if (c.clSuper != null) kid(c.clSuper.cls, c);
				for (i in c.clImplements) kid(i.cls, c);
			case _:
		}
		for (t in com.types) switch t {
			case TClassDecl(c) if (isRequire(c) && Meta.has(Meta.JsImport, c.clMeta)):
				requires.set(dot(c.clPath), jsImport(c, new Sym(SType(t), c.clPath.name)));
			case TClassDecl(c) if (isRequire(c)):
				var m = Meta.get(Meta.JsRequire, c.clMeta);
				var p = c.clPath;
				var s = new Sym(SType(t), p.name);
				switch m.exprs {
					case [{expr: EConst(String(mod, _))}]: requires.set(dot(p), {sym: s, module: mod, path: null, whole: wholeModule(c), esm: false});
					case [{expr: EConst(String(mod, _))}, {expr: EConst(String(sub, _))}]: requires.set(dot(p), {sym: s, module: mod, path: sub, whole: false, esm: false});
					case _: Error.abort("Unsupported @:jsRequire format", m.pos);
				}
			// (an extern's `__init__`: run, as Genjs does)
			case TClassDecl(c) if (hasClassFlag(c, CExtern)):
				if (c.clInit != null && c.clInit.cfExpr != null) externInits.push(c);
			case TClassDecl(c) if (c.clPath.pack.length == 0 && c.clPath.name == "Std" && c.clStatics.length == 0):
			case TClassDecl(c):
				var m = fieldsModule(c);
				var item = add(t, m == null ? c.clPath : m.mPath);
				// (their names: now, that the minifier has them all, those nothing reads too: @:expose's)
				if (m != null) for (f in c.clStatics) {
					moduleFieldOwner.set(dot(m.mPath) + "." + f.cfName, item);
					moduleField(m, f);
				}
			case TEnumDecl(e) if (!hasEnumFlag(e, EnExtern)):
				add(t, e.ePath);
			case _:
		}
		collectAbstracts();
	}

	// where the statics and `__init__`s go (StaticsPlacement)
	function place() placement.place();

	function add(t:ModuleType, p:GlobalTypePath):Item {
		// (an abstract's implementation: the abstract's name, which has no value of its own)
		var hint = switch t {
			case TClassDecl({clKind: KAbstractImpl(a)}): a.aPath.name;
			case _: p.name;
		}
		var item = new Item(t, items.length, new Sym(SType(t), hint), dot(p));
		// (modules: a @:generic class's instance in its class's module, whose classes it extends and they it)
		var m = switch t {
			case TClassDecl({clKind: KGenericInstance(c, _)}): c.clModule;
			case _: tInfos(t).mtModule;
		}
		item.file = itemFile(t, m);
		items.push(item);
		files[item.file].items.push(item);
		byPath.set(dot(tPath(t)), item);
		byFlat.set(core.Path.flatPath(tPath(t)), item);
		return item;
	}

	// ------------------------------------------------------------------ the program's bindings
	//
	// What the lowerings used (Lowering), replayed in the program's order (replay), and what the assembly of the files
	// uses as it goes: what each file imports, the runtime's parts, the names in use. Their references (Ref) as the
	// output has them (refEx), which the printers ask for and which changes nothing.

	// a binding of file `file` the file being lowered uses
	function use(s:Sym, file:Int):Ex {
		used(s);
		if (file != current) files[current].needs.set(s, file);
		return ex(EId(s));
	}

	public function type(t:ModuleType, p:Pos):Ex {
		switch t {
			case TClassDecl(c) if (isRequire(c)):
				return use(requires.get(dot(c.clPath)).sym, -1);
			// (an extern of a class the program has, by its @:native path: that class)
			case TClassDecl(c) if (hasClassFlag(c, CExtern)):
				var item = byPath.get(dot(c.clPath));
				return item != null ? use(item.sym, item.file) : globalPath(dot(c.clPath), p);
			case TClassDecl(c) if (hasClassFlag(c, CInterface)):
				interfaceValues = true;
			case TAbstractDecl(a):
				var n = dot(a.aPath);
				return switch n {
					case "Int" | "Float" | "Bool" | "Dynamic" | "Class" | "Enum": rt(n);
					case _: globalPath(n, p);
				}
			case TEnumDecl(e) if (hasEnumFlag(e, EnExtern)):
				return globalPath(dot(e.ePath), p);
			case _:
		}
		var item = byPath.get(dot(tPath(t)));
		if (item == null) return globalPath(dot(tPath(t)), p);
		return use(item.sym, item.file);
	}

	// (what `type` gives, changing nothing)
	function typeValue(t:ModuleType, p:Null<Pos>):Ex {
		switch t {
			case TClassDecl(c) if (isRequire(c)):
				return ex(EId(requires.get(dot(c.clPath)).sym));
			case TClassDecl(c) if (hasClassFlag(c, CExtern)):
				var item = byPath.get(dot(c.clPath));
				return item != null ? ex(EId(item.sym)) : pathEx(dot(c.clPath), p);
			case TAbstractDecl(a):
				var n = dot(a.aPath);
				return switch n {
					case "Int" | "Float" | "Bool" | "Dynamic" | "Class" | "Enum": rtEx(n);
					case _: pathEx(n, p);
				}
			case TEnumDecl(e) if (hasEnumFlag(e, EnExtern)):
				return pathEx(dot(e.ePath), p);
			case _:
		}
		var item = byPath.get(dot(tPath(t)));
		return item == null ? pathEx(dot(tPath(t)), p) : ex(EId(item.sym));
	}

	public function typeByPath(pack:Array<String>, name:String, p:Pos):Ex {
		var item = byPath.get(dot({pack: pack, name: name}));
		if (item == null) Error.abort("es: " + dot({pack: pack, name: name}) + " is not in the program", p);
		return use(item.sym, item.file);
	}

	static function moduleFieldKey(m:ModuleDef, f:TClassField):String return dot(m.mPath) + "." + f.cfName;

	public function moduleField(m:ModuleDef, f:TClassField):Sym {
		var k = moduleFieldKey(m, f);
		var s = moduleFields.get(k);
		if (s == null) moduleFields.set(k, s = new Sym(SLocal, f.cfName));
		var owner = moduleFieldOwner.get(k);
		if (owner != null) use(s, owner.file);
		return s;
	}

	public function rt(name:String):Ex {
		rtUsed.set(name, true);
		rtFiles.set(current, true);
		return ex(EMember(ex(EId(global("$hx"))), name));
	}

	// an enum value's index's key (TypeScript: a binding of its own)
	public function index():Ex return rt("index");

	function global(name:String):Sym {
		var s = globals.get(name);
		if (s == null) globals.set(name, s = new Sym(SGlobal, name));
		return s;
	}

	function globalPath(path:String, p:Pos):Ex {
		global(path.split(".")[0]);
		return pathEx(path, p);
	}

	// (a global's binding: of its name, which no binding of the program takes)
	static function pathEx(path:String, p:Null<Pos>):Ex {
		var parts = path.split(".");
		var e = ex(EId(new Sym(SGlobal, parts[0])), p);
		for (i in 1...parts.length) e = Lower.member(e, parts[i], p);
		return e;
	}

	public function ident(name:String):Ex {
		var l = LEGACY.get(name);
		if (l != null) return ex(ERaw([RText(rawText(l))]));
		// (a type by Genjs's name for it, flat)
		var item = byFlat.get(name);
		if (item != null) {
			rawWords.set(name, true);
			return use(item.sym, item.file);
		}
		return globalPath(name, null);
	}

	public function rawText(code:String):String {
		var out = legacyText(code);
		rawUses(out);
		return out;
	}

	// what untyped code uses: the runtime's parts it names, the types it names by Genjs's names; its words, which no
	// binding takes
	function rawUses(out:String) {
		~/\$hx\.([A-Za-z_]+)/g.map(out, r -> {
			rtUsed.set(r.matched(1), true);
			rtFiles.set(current, true);
			r.matched(0);
		});
		~/[A-Za-z_$][A-Za-z0-9_$]*/g.map(out, r -> {
			var w = r.matched(0);
			rawWords.set(w, true);
			// (a type untyped code names, by Genjs's name: needed where the code is)
			var item = byFlat.get(w);
			if (item != null) use(item.sym, item.file);
			w;
		});
	}

	// (the lowerings ask in parallel, and Gctx.hasFeature notes what it found in a table of the program's: one at a time,
	// as Genjs's protectFeatures)
	static final featuresMutex = new sys.thread.Mutex();

	public function feature(f:String):Bool {
		featuresMutex.acquire();
		var r = try Gctx.hasFeature(com, f) catch (e:haxe.Exception) {
			featuresMutex.release();
			throw e;
		}
		featuresMutex.release();
		return r;
	}

	// a reference as the output has it (the printers': changes nothing)
	function refEx(r:Ref, p:Null<Pos>):Ex return switch r {
		case RType(t): typeValue(t, p);
		case RPath(path): ex(EId(byPath.get(path).sym));
		case RIdent(name):
			var item = byFlat.get(name);
			item != null ? ex(EId(item.sym)) : pathEx(name, null);
		case RModuleField(m, f): ex(EId(moduleFields.get(moduleFieldKey(m, f))), p);
		case RSplitKey(name): ex(EId(splitKeys.get(name)));
		case RIndex: ex(EId(enumIndex()));
		case RAbstract(a): ex(EId(abstractTypes.get(a).sym), p);
	}

	// what a lowering used, as if it happened now (the file being lowered: its file's)
	function replay(u:Lowering) {
		var was = current;
		for (x in u.uses) switch x {
			case UScope(log):
				enterScope();
				if (log != null) log.replay(fieldNames);
			case UDeclare(s):
				declare(s);
			case UType(t, p, file):
				current = file;
				type(t, p);
			case UPath(path, file):
				current = file;
				var item = byPath.get(path);
				use(item.sym, item.file);
			case UIdent(name, file):
				current = file;
				ident(name);
			case UModuleField(m, f, file):
				current = file;
				moduleField(m, f);
			case UFnName(fn, m, f, file):
				current = file;
				fn.name = moduleField(m, f);
			case URt(name, file):
				current = file;
				rt(name);
			case UIndex(file):
				current = file;
				index();
			case UAbstract(a, file):
				current = file;
				var x = abstractTypes.get(a);
				use(x.sym, x.file);
			case URaw(text, file):
				current = file;
				rawUses(text);
				if (props != null) props.raw(text);
			case UAccessorCall(a, args, discarded):
				props.called(a, args, discarded);
			case UAccessorTaken(a):
				props.taken(a);
			case UDynamicName(n):
				props.named(n);
			case UString(s):
				props.string(s);
			case UStorage(p, by):
				props.stored(p, by);
			case UReflected(t):
				props.reflected(t);
			case URefer(path):
				refs.set(path, true);
			case USplitDone(split, caller):
				// (what the split's code uses of the runtime, of npm modules (@:jsRequire): imported by the caller too)
				if (rtFiles.exists(split)) rtFiles.set(caller, true);
				splitDone(split, caller);
				for (s => from in files[split].needs) if (from < 0) files[caller].needs.set(s, from);
			case ULocals(names, file):
				for (n in names) {
					localNames.set(n, true);
					localsOf(file).set(n, true);
				}
		}
		current = was;
	}

	// a lowering of code (r: what it resolves its bindings by)
	function newLower(r:hxmc.es.Lower.Resolve):Lower return new Lower(com, r);

	// lowered now, in the file being assembled (`current`); its locals' names taken (`locals`)
	function lowerNow<R>(f:Lower->R, locals = false):R {
		var u = new Lowering(this, current, null);
		var l = u.lower();
		var r = f(l);
		if (locals) u.done(l);
		replay(u);
		return r;
	}

	// each file's source map, for the text printed next (Options.sourceMaps: beside them, or in them), its printers' (they
	// print in parallel)
	function newMaps() for (f in files) f.smap = options.sourceMaps != null ? new SourceMap() : null;

	// a file's text without the source map's markers, and its map's JSON (of the file's name; null: none)
	function finish(text:String, smap:Null<SourceMap>):{code:String, json:Null<String->String>} {
		if (smap == null) return {code: text, json: null};
		var r = smap.finish(text, options.sourceMaps.content);
		return {code: r.code, json: r.json};
	}

	// a file's text, written: without the source map's markers, its map beside it (or in it), named in `written`
	function save(path:String, text:String, smap:Null<SourceMap>, ?written:Array<String>) saveFinished(path, finish(text, smap), written);

	function saveFinished(path:String, r:{code:String, json:Null<String->String>}, ?written:Array<String>) {
		var file = Path.withoutDirectory(path);
		if (r.json == null) {
			sys.io.File.saveContent(path, r.code);
			try sys.FileSystem.deleteFile(path + ".map") catch (_:Dynamic) {}
			return;
		}
		var json = r.json(file);
		var url = if (options.sourceMaps.embedded)
			"data:application/json;charset=utf-8;base64," + haxe.crypto.Base64.encode(haxe.io.Bytes.ofString(json))
		else {
			sys.io.File.saveContent(path + ".map", json);
			if (written != null) written.push(file + ".map");
			core.StringHelper.urlEncodeString(file) + ".map";
		}
		sys.io.File.saveContent(path, r.code + (StringTools.endsWith(r.code, "\n") ? "" : "\n") + "//# sourceMappingURL=" + url + "\n");
	}

	// a printer of a file's code (its source map, TypeScript's types as it names them, a split's imports from it): of a
	// part of it, printed apart, its part of the source map and what it names (`names`, which the file then takes). What
	// it asks of the program changes nothing (printers run in parallel).
	function printer(f:OutFile, ?smap:SourceMap, ?names:TypeNames):Printer {
		var p = new Printer(tight);
		if (names == null) names = f.names;
		preparePrinter(p, f, names);
		if (fieldNames != null && (tight || fieldsDebug)) p.fieldName = fieldName;
		p.ref = refEx;
		if (f.alias.iterator().hasNext()) p.bind = s -> nameIn(f, s);
		p.accessor = accessors.accessorEx;
		p.backed = accessors.backedEx;
		p.smap = smap != null ? smap : f.smap;
		return p;
	}

	// The files' statements, printed: each statement apart (and the blank lines after it), all in parallel (a file of most
	// of the program's code as soon as one of a little)
	function printAll(docs:Array<Array<St>>):Array<String> {
		var parts:Array<{f:OutFile, from:Int, to:Int, smap:Null<SourceMap>, names:Null<TypeNames>}> = [];
		for (f in files) {
			var pieces = docs[f.id], i = 0;
			while (i < pieces.length) {
				var j = i + 1;
				while (j < pieces.length && pieces[j].def.match(SBlank)) j++;
				parts.push({
					f: f,
					from: i,
					to: j,
					smap: f.smap == null ? null : f.smap.child(),
					names: typed ? new TypeNames() : null
				});
				i = j;
			}
		}
		var texts = [for (_ in parts) ""];
		parallel([for (k in 0...parts.length) k], k -> {
			var x = parts[k];
			var p = printer(x.f, x.smap, x.names);
			for (i in x.from...x.to) p.statement(docs[x.f.id][i]);
			texts[k] = p.toString();
		});
		var out = [for (_ in files) new StringBuf()];
		for (k in 0...parts.length) {
			out[parts[k].f.id].add(texts[k]);
			if (parts[k].names != null) parts[k].names.addTo(parts[k].f.names);
		}
		return [for (b in out) b.toString()];
	}

	public function refer(path:String):Void refs.set(path, true);

	// (the std's class paths, TypeScript's externs)
	var stdPaths:Array<String> = [];

	public function stdExtern(c:TClass):Bool {
		var file = core.Path.UniqueKey.lazyPath(c.clModule.mExtra.mFile);
		return hasClassFlag(c, CExtern) && Lambda.exists(stdPaths, d -> StringTools.startsWith(file, d));
	}

	public function split(e:TExpr):Null<SplitPoint> return splitCalls.get(e);

	// the splits' keys in the runtime's table, by their names
	final splitKeys = new Map<String, Sym>();

	// ------------------------------------------------------------------ lowering

	// (--times: generate/js/write/<name>)
	function timed(name:String, f:Void->Void) {
		var stop = core.Timer.startTimer(com.timerCtx, ["generate", "js", "write", name]);
		f();
		stop();
	}

	// f of each, on the compiler's pool: but with -D disable-parallelism (-D js.parallel: even then) or
	// -D js.serial, one after the other
	function parallel<A>(l:Array<A>, f:A->Void) {
		if (l.length < 2 || options.scheduling == Serial) {
			for (x in l) f(x);
			return;
		}
		var was = context.Parallel.enable;
		if (options.scheduling == Parallel) context.Parallel.enable = true;
		try {
			context.Parallel.runWithPool(com.pool, pool -> {
				context.Parallel.ParallelArray.iter(pool, f, l);
				null;
			});
		} catch (e:Dynamic) {
			context.Parallel.enable = was;
			throw e;
		}
		context.Parallel.enable = was;
	}

	// Each type's code, the externs' `__init__`s, the main code, the splits' initializers: lowered in parallel, then what

	// each used, in that order (replay).
	function lowerAll() {
		// (properties as JavaScript's, but with -D js.properties=off; not TypeScript's)
		propsOn = options.properties != null;
		// (-D js.minify.fields: what the lowering tells of the fields, FieldNames)
		switch options.layout {
			case Bundled(b) if (fieldNames == null && b.fieldNames != null): fieldNames = new FieldNames(com, runtimeSource(), b.fieldNames.debug);
			case _:
		}
		var units:Array<Lowering> = [];
		inline function unit(file:Int, run:Lowering->Void) units.push(new Lowering(this, file, run));
		// (the properties' families: from the types, beside the lowerings)
		if (propsOn) unit(0, _ -> props = new Properties(com));
		for (item in items) unit(item.file, u -> lowerItem(u, item));
		var externCode:Array<Array<St>> = [for (_ in externInits) null];
		for (i in 0...externInits.length) unit(0, u -> {
			var init = externInits[i].clInit.cfExpr;
			var lower = u.lower();
			lower.prepare(init);
			externCode[i] = lower.statements(init);
			u.done(lower);
		});
		if (com.main.mainExpr != null) unit(0, u -> {
			var lower = u.lower();
			lower.prepare(com.main.mainExpr);
			mainCode = lower.statements(com.main.mainExpr);
			u.done(lower);
		});
		splitInits((file, run) -> unit(file, run));
		var stop = core.Timer.startTimer(com.timerCtx, ["generate", "js", "lower", "units"]);
		parallel(units, u -> u.run(u));
		stop();
		for (i in 0...externInits.length) externInitCode.set(externInits[i], externCode[i]);
		stop = core.Timer.startTimer(com.timerCtx, ["generate", "js", "lower", "replay"]);
		for (u in units) replay(u);
		stop();
	}

	// a type's code (Lowering: its own, which nothing else lowers)
	function lowerItem(u:Lowering, item:Item) {
		var lower = u.lower();
		switch item.t {
			case TClassDecl(c) if (fieldsModule(c) != null):
				var m = fieldsModule(c);
				for (f in c.clStatics) switch f.cfExpr {
					case null:
					case e = {eexpr: TFunction(fn)}:
						lower.prepare(e);
						var l = lower.func(fn, false, e.epos, f.cfType, f.cfParams);
						u.fnName(l, m, f);
						item.fns.set(f, l);
					case e:
						lower.prepare(e);
						item.statics.push(f);
						item.values.set(f, lower.expr(e));
				}
			case TClassDecl(c):
				item.decl = lowerClass(u, item, c, lower);
			case _:
		}
		u.done(lower);
	}

	// a method's function; TypeScript: one of several signatures (@:overload) takes and returns anything
	function methodFn(lower:Lower, f:TClassField, fn:TFunc, e:TExpr):Fn {
		var l = lower.func(fn, false, e.epos, f.cfType, f.cfParams);
		method(f, l);
		return l;
	}

	function lowerClass(u:Lowering, item:Item, c:TClass, lower:Lower):ClassDecl {
		var members:Array<Member> = [];
		function member(m:Member, ?f:TClassField) {
			members.push(m);
			item.memberFields.push(f);
		}
		if (hasClassFlag(c, CInterface)) return {name: item.sym, superClass: null, members: members};
		lower.cls = c;
		// (TypeScript: its variables declared, its abstract methods)
		declarations(c, member);
		switch c.clConstructor == null ? null : c.clConstructor.cfExpr {
			case e = {eexpr: TFunction(f)}:
				lower.prepare(e);
				lower.ctorOf = c;
				var l = lower.func(f, false, e.epos, c.clConstructor.cfType);
				lower.ctorOf = null;
				constructor(c, l);
				member(MMethod(KName("constructor"), l, false, MkConstructor));
			case _:
		}
		for (f in c.clFields) switch [f.cfKind, f.cfExpr] {
			case [Method(_), e = {eexpr: TFunction(fn)}]:
				lower.prepare(e);
				member(prot(f, MMethod(fieldKey(f.cfName, ins(c)), methodFn(lower, f, fn, e), false, MkMethod)), f);
			case _:
		}
		for (f in c.clStatics) switch [f.cfKind, f.cfExpr] {
			case [Method(_), e = {eexpr: TFunction(fn)}]:
				lower.prepare(e);
				var l = methodFn(lower, f, fn, e);
				staticMethod(c, f, l);
				member(prot(f, MMethod(fieldKey(Lower.staticName(c, f), sns(c)), l, true, MkMethod)), f);
			// (Type.getClassFields: a variable without a value is a field too)
			case [Var(_), null] if (u.feature("Type.getClassFields") && isPhysicalField(f)):
				item.statics.push(f);
				item.values.set(f, ex(ENull));
			// (TypeScript: declared, as Haxe has it)
			case [Var(_), null] if (typed && isPhysicalField(f)):
				member(staticDeclaration(c, f), f);
			case [_, null]:
			case [_, {eexpr: TConst(TNull)}] if (!u.feature("Type.getClassFields")):
				if (typed && isPhysicalField(f)) member(staticDeclaration(c, f), f);
			case [_, e]:
				lower.prepare(e);
				item.statics.push(f);
				item.values.set(f, lower.expr(e));
		}
		switch (c.clInit == null ? null : c.clInit.cfExpr) {
			case null:
			case e:
				// (TypeScript: as code outside the class, where it may run)
				lower.cls = null;
				lower.prepare(e);
				item.init = lower.statements(e);
		}
		return {
			name: item.sym,
			superClass: c.clSuper == null ? null : u.type(TClassDecl(c.clSuper.cls), c.clPos),
			members: members,
			tparams: c.clParams,
			superArgs: c.clSuper == null ? null : c.clSuper.params.toArray(),
			isAbstract: hasClassFlag(c, CAbstract),
			interfaces: typed ? [for (i in c.clImplements) TInst(i.cls, i.params)] : null
		};
	}

	// ------------------------------------------------------------------ properties as JavaScript's (Properties)

	// (null: none, -D js.properties=off; propsOn: as the lowerings run, which make it)
	var props:Null<Properties> = null;
	var propsOn = false;


	function isSplit(f:OutFile):Bool return f.id != 0 && f.chunk != null;
	// the runtime (js.Hx, Runtime): its fields' values lowered as a class's statics are, printed as the output is (minified
	// with it); each once. Their lowerings are not replayed: what they name of the program is `$hx`'s, or untyped
	var runtimeClass:Null<TClass> = null;
	var runtime = new Runtime(null);
	final runtimeCode = new Map<TClassField, String>();

	function runtimeField(f:TClassField):String {
		var code = runtimeCode.get(f);
		if (code != null) return code;
		var l = new Lowering(this, 0, null).lower();
		l.prepare(f.cfExpr);
		// (the names of their fields as they are: FieldNames keeps those the runtime mentions)
		var p = new Printer(tight);
		p.ref = refEx;
		// (an object's value: an assignment's precedence)
		code = p.expr(switch f.cfExpr.eexpr {
			case TFunction(fn): ex(EFn(l.func(fn, false, f.cfExpr.epos, f.cfType)));
			case _: l.expr(f.cfExpr);
		}, 2);
		runtimeCode.set(f, code);
		return code;
	}

	// (FieldNames) the runtime's source, whose names the minified fields keep
	function runtimeSource():String
		return runtimeClass == null ? "" : sys.io.File.getContent(runtimeClass.clPos.pfile);

	// (js.Boot's __string_rec, where the program has it) EnumValue's class, with a toString of it: `boot`, js.Boot's binding
	function enumValueClass(boot:String):Null<String> {
		if (!byPath.exists("js.Boot") || !byPath.get("js.Boot").cls.clStatics.exists("__string_rec")) return null;
		var call = boot + "." + fieldName("__string_rec", NStaticPath("js.Boot")) + "(this, \"\")";
		return tight ? "class EnumValue{toString(){return " + call.replace(", ", ",") + "}}" : "class EnumValue {\n\ttoString() {\n\t\treturn " + call + ";\n\t}\n}";
	}

	// the output's flags, from what the code refers to
	function flags() {
		names = refs.exists("js.Boot.__className");
		resolveClass = refs.exists("Type.resolveClass") || feature("Type.resolveClass");
		resolveEnum = refs.exists("Type.resolveEnum");
		properties = refs.exists("Reflect.accessor");
		runtimeInterfaces = interfaceValues || resolveClass;
		instanceFields = feature("Type.getInstanceFields");
	}

	// ------------------------------------------------------------------ abstracts
	//
	// An abstract's implementation is an object of its functions (`const A = { f(this1, ...) {...}, ... }`), not a
	// class: beside it (modules: in its module), the abstract as a type of its own of the same name (TypeScript: `export type A`,
	// abstractTypesOf), one import bringing both. A type of no implementation (its functions inline) is its module's still.
	// An implementation an object cannot have (#private statics, a static block: lazy statics, @:isVar's) stays a class,
	// its type `A.Self` (a namespace TypeScript merges with the class).

	function collectAbstracts() {
		for (t in com.types) switch t {
			case TAbstractDecl(a) if (Casts.branded(a)):
				var item = a.aImpl == null ? null : byPath.get(dot(a.aImpl.clPath));
				if (item != null) abstractTypes.set(a, {sym: item.sym, file: item.file}) else noImpl(t, a);
			case _:
		}
	}

	// (an abstract of no implementation, its functions inline)
	function noImpl(t:ModuleType, a:TAbstract) {}

	// the branded abstracts' types: their names' bindings, their files
	final abstractTypes = new haxe.ds.ObjectMap<TAbstract, {sym:Sym, file:Int}>();
	final typeOnly:Array<Sym> = [];
	// (modules) the enum abstracts of no implementation, whose files have their values' objects
	final enumObjects:Array<TAbstract> = [];

	// the abstracts whose implementations stay classes (their types `A.Self`)
	final abstractClasses = new haxe.ds.ObjectMap<TAbstract, Bool>();

	// an implementation's members as an object's properties, or null: one an object cannot have; its statics' values but
	// constants assigned after it (`after`: a value may call its functions, as a class's static initializer may), in order
	static function objectOf(members:Array<Member>, after:Array<Prop>, ?consts:Map<String, Ex>):Null<Array<Prop>> {
		var out:Array<Prop> = [];
		for (m in members.map(bare)) {
			switch m {
				case MComment(_):
				case MMethod(KPrivate(_), _, _, _) | MField(KPrivate(_), _, _, _): return null;
				case MMethod(k, f, true, MkMethod): out.push({key: k, value: ex(EFn(f))});
				case MMethod(k, f, true, kind = MkGet | MkSet): out.push({key: k, value: ex(EFn(f)), kind: kind});
				case MField(k = KField(n, _) | KName(n), _, true, _) if (consts != null && consts.exists(n)): out.push({key: k, value: consts.get(n)});
				case MField(k, v, true, _) if (v != null && v.def.match(ENum(_) | EStr(_) | EBool(_))): out.push({key: k, value: v});
				case MField(k, v, true, _):
					out.push({key: k, value: ex(EAs(ex(EUndefined)))});
					if (v != null) after.push({key: k, value: v});
				case MDeclare(k, _, true): out.push({key: k, value: ex(EAs(ex(EUndefined)))});
				case _: return null;
			}
		}
		return out;
	}

	// ------------------------------------------------------------------ names

	function name() {
		var taken = new Map<String, Bool>();
		for (k in RESERVED.keys()) taken.set(k, true);
		reserveNames(taken);
		for (k in globals.keys()) taken.set(k, true);
		for (k in rawWords.keys()) taken.set(k, true);
		taken.set("$hx", true);
		function pick(s:Sym, fallback:String, into:Map<String, Bool>) {
			var n = s.hint;
			if (into.exists(n)) n = fallback;
			var base = n, i = 1;
			while (into.exists(n)) n = base + "$" + (i++);
			s.name = n;
			into.set(n, true);
		}
		// (a type untyped code names, by Genjs's name for it (flat): that name)
		var named = new Map<Int, Bool>();
		for (item in items) {
			var flat = core.Path.flatPath(tPath(item.t));
			if (rawWords.exists(flat) && !localNames.exists(flat) && !globals.exists(flat)) {
				item.sym.name = flat;
				named.set(item.index, true);
				taken.set(flat, true);
			}
		}
		ownNames((s, fallback) -> pick(s, fallback, taken));
		for (r in requires) pick(r.sym, r.sym.hint + "$", taken);
		layoutNames(taken, named, pick);
	}

	final fileLocals = new Map<Int, Map<String, Bool>>();

	function localsOf(file:Int):Map<String, Bool> {
		var m = fileLocals.get(file);
		if (m == null) fileLocals.set(file, m = new Map());
		return m;
	}

	// a binding's name in a file
	function nameIn(f:OutFile, s:Sym):String {
		var a = f.alias.get(s);
		return a == null ? s.name : a;
	}

	// ------------------------------------------------------------------ the output

	var names = false;
	var resolveClass = false;
	var resolveEnum = false;
	var properties = false;
	var runtimeInterfaces = false;
	var instanceFields = false;

	function write() {
		flags();
		if (props != null) accessors.decideProperties();
		writeFiles();
	}

	var tight = false;

	// (-D js.minify.fields: the fields' names too, FieldNames)
	var fieldNames:Null<FieldNames> = null;

	var fieldsDebug = false;

	public function fieldName(name:String, ns:Ns):String {
		if (fieldNames == null || !tight && !fieldsDebug) return name;
		return fieldNames.lookup(name, fieldNames.nsIndex(ns));
	}

	// the files of an earlier build's splits of these names, removed (a split's file changes its name with its code)
	function prune(dir:String, current:Map<String, Bool>) {
		var names = new Map<String, Bool>();
		for (f in files) if (isSplit(f)) names.set(Bundler.fileName(f.chunk.name), true);
		var re = ~/^(.+)_[0-9a-f]+(\.min)?\.js(\.map)?$/;
		for (f in try sys.FileSystem.readDirectory(dir == "" ? "." : dir) catch (_:Dynamic) [])
			if (!current.exists(f) && re.match(f) && names.exists(re.matched(1))) try sys.FileSystem.deleteFile(Path.join([dir, f])) catch (_:Dynamic) {}
	}

	function header():String {
		var b = new StringBuf();
		Gctx.mapSourceHeader(com.defines, s -> b.add("// " + s + "\n"));
		return b.toString();
	}

	// a file's types and the code that runs after them (assembled: printAll prints them)
	function body(file:OutFile):Array<St> {
		var body:Array<St> = [];
		var after:Array<St> = [];
		var deferredStatics:Array<St> = [];
		var exposed:Array<St> = [];
		// (the externs' `__init__`s: first, where they reach none of the types, as untyped code declaring globals does)
		if (file.id == 0) for (c in externInits) {
			var code = initStatements(externInitCode.get(c));
			code = code.concat(globalized(externInitCode.get(c)));
			if (placement.reaches(c.clInit.cfExpr).keys().hasNext()) {
				after.push(st(SComment(dot(c.clPath) + ".__init__")));
				for (s in code) after.push(s);
			} else body.push(st(SGroup(code)));
		}
		// (modules: the values of the file's enum abstracts of no implementation, `export const A = { X: ..., Y: ... } as const`): first, literals only, which
		// the file's code may name as it loads (TypeScript: Lower names an inlined value by its object)
		for (a in enumObjects) {
			var x = abstractTypes.get(a);
			if (x.file != file.id) continue;
			var o = ex(EObject([for (v in Casts.enumFields(a)) ({key: KName(v.name), value: Casts.enumConstEx(a, v.c, x.sym.name, v.name)} : Prop)]));
			body.push(exp(st(SVar(VConst, [{name: x.sym, init: ex(EAsType(o, "const"))}]))));
			body.push(st(SBlank));
		}
		// (the interfaces first: their values are what classes list)
		var anyInterface = false;
		if (runtimeInterfaces) for (item in file.items) switch item.t {
			case TClassDecl(c) if (hasClassFlag(c, CInterface)):
				anyInterface = true;
				var supers = [for (i in c.clImplements) type(TClassDecl(i.cls), c.clPos)];
				var args = [ex(EStr(item.path))];
				if (supers.length > 0 || instanceFields) args.push(supers.length == 0 ? ex(ENull) : ex(EFn({params: [], rest: false, arrow: true, body: [st(SReturn(ex(EArray(supers))))]})));
				if (instanceFields) args.push(ex(EArray([for (f in c.clFields) if (isPhysicalField(f)) ex(EFieldName(f.cfName, ins(c)))])));
				body.push(exp(st(SVar(VConst, [{name: item.sym, init: ex(ECall(rt("interface"), args))}]))));
				if (resolveClass) body.push(st(SExpr(ex(EAssign("=", ex(EIndex(rt("classes"), ex(EStr(item.path)))), ex(EId(item.sym)))))));
				switch Texpr.buildMetadata(com.basic, item.t) {
					case null:
					case m: body.push(st(SExpr(ex(EAssign("=", Lower.member(ex(EId(item.sym)), "__meta__"), lowerNow(l -> l.expr(m)))))));
				}
			case _:
		}
		if (anyInterface) body.push(st(SBlank));
		for (item in file.items) if (itemDecl(body, file, item, after, deferredStatics, exposed)) body.push(st(SBlank));
		if (after.length > 0 || deferredStatics.length > 0 || exposed.length > 0) {
			body.push(st(SGroup(after)));
			body.push(st(SGroup(deferredStatics)));
			body.push(st(SGroup(exposed)));
			body.push(st(SBlank));
		}
		// (TypeScript: the file's abstracts' types, first)
		fileTypes(file, body);
		return body;
	}

	// an item's declaration in its file's body: its class, object or enum (what it wrote of them: the layout's, hot reload's);
	// false for an interface, which has no value
	function itemDecl(body:Array<St>, file:OutFile, item:Item, after:Array<St>, deferredStatics:Array<St>, exposed:Array<St>):Bool {
		var from = body.length;
		var decl:Null<ClassDecl> = null;
		var object:Null<Array<Prop>> = null;
		var enumArgs:Null<Array<Ex>> = null;
		switch item.t {
			case TClassDecl(c) if (fieldsModule(c) != null):
				moduleFieldsDecl(body, item, c, deferredStatics, exposed);
			case TClassDecl(c) if (hasClassFlag(c, CInterface)):
				if (typed) body.push(exp(st(SInterface(item.sym, c))));
				return false;
			case TClassDecl(c):
				var r = classDecl(body, item, c, after, deferredStatics, exposed);
				decl = r.decl;
				object = r.object;
			case TEnumDecl(e):
				enumArgs = enumDecl(body, item, e, names || refs.exists("Type.getEnumName"));
				if (resolveEnum) body.push(st(SExpr(ex(EAssign("=", ex(EIndex(rt("enums"), ex(EStr(item.path)))), ex(EId(item.sym)))))));
			case _:
		}
		declared(file, item, body.slice(from), decl, object, enumArgs);
		return true;
	}

	// a class's members: its head (the runtime's name, interfaces, properties, `__meta__`), its statics where they can be in its
	// body (the others assigned after the file's classes: `after`, modules, else `deferredStatics`), its `__init__` (in its
	// body, else after the file's classes), its accessors
	function classMembers(item:Item, c:TClass, after:Array<St>, deferredStatics:Array<St>):Array<Member> {
		var head:Array<Member> = [];
		if (names && !c.clKind.match(KAbstractImpl(_))) head.push(MField(KComputed(rt("name")), ex(EStr(item.path)), true, null));
		if (runtimeInterfaces && c.clImplements.length > 0)
			// (a getter: the interfaces may be defined later, a module of a cycle)
			head.push(MMethod(KComputed(rt("interfaces")), {params: [], rest: false, arrow: false, body: [st(SReturn(ex(EArray([for (i in c.clImplements) type(TClassDecl(i.cls), c.clPos)]))))]}, true, MkGet));
		if (properties) {
			var a = codegen.Codegen.getProperties(c.clFields.toArray().filter(accessors.reflected));
			if (a.length > 0) head.push(MField(KComputed(rt("properties")), ex(EObject([for (x in a) ({key: key(x.name), value: ex(EStr(x.field))} : Prop)])), true, TDynamic(null)));
			var s = codegen.Codegen.getProperties(c.clStatics.toArray().filter(accessors.reflected));
			if (s.length > 0) head.push(MField(KComputed(rt("staticProperties")), ex(EObject([for (x in s) ({key: key(x.name), value: ex(EStr(x.field))} : Prop)])), true, TDynamic(null)));
		}
		switch Texpr.buildMetadata(com.basic, item.t) {
			case null:
			// (not where the class has it already, Haxe's filters')
			case m if (!c.clStatics.exists("__meta__")): head.push(MField(KName("__meta__"), lowerNow(l -> l.expr(m)), true, TDynamic(null)));
			case _:
		}
		// (the statics assigned later, and those without a value: declared before `__init__`, which may
		// assign them, as Haxe has it)
		var later:Array<Member> = [];
		for (f in item.statics) {
			var v = item.values.get(f);
			if (item.lazy.exists(f)) {
				for (m in lazy(item, f, v)) later.push(m);
			} else if (!item.inBody.get(f)) {
				head.push(prot(f, readonly(f, MField(fieldKey(f.cfName, sns(c)), null, true, f.cfType))));
				// (after the file's classes, else after its types)
				var target = Lower.field(ex(EId(item.sym)), f.cfName, sns(c));
				var a = staticAssigned(item, c, f, target, v);
				target = a.target;
				v = a.value;
				(item.atEnd.exists(f) ? after : deferredStatics).push(st(SExpr(ex(EAssign("=", target, v)))));
			} else if (f.cfExpr == null || f.cfExpr.eexpr.match(TFunction(_))) head.push(accessors.staticMember(c, f, v));
			else later.push(accessors.staticMember(c, f, v));
		}
		var init = item.init;
		if (init != null && item.initInBody) head.push(MStaticBlock(init));
		else if (init != null && !item.initLate) {
			after.push(st(SComment(item.path + ".__init__")));
			for (s in initStatements(init)) after.push(s);
		}
		// (TypeScript: a static of an ancestor's name, which Haxe lets differ and TypeScript's class checks as its own)
		return head.concat(later).concat(accessors.accessorMembers(item, c, item.decl.members));
	}

	// an abstract's implementation as an object of its functions, where it can be one (null: a class, abstractClasses);
	// `assigned`: its statics assigned after it; `asConst`: TypeScript's `as const`, an enum abstract's values as their own types
	function implObject(c:TClass, d:ClassDecl, members:Array<Member>, assigned:Array<Prop>):{object:Null<Array<Prop>>, asConst:Bool} {
		var asConst = false;
		var object = switch c.clKind {
			case KAbstractImpl(a) if (abstractTypes.exists(a)):
				// (TypeScript: an enum abstract's values, constants of their own types)
				var consts = enumConsts(a, c, d.name.name);
				var o = objectOf(members, assigned, consts);
				if (o == null) abstractClasses.set(a, true);
				// (an enum abstract's values the program has inline only: its object's still, first)
				if (o != null) {
					var missing = [
						for (v in Casts.enumFields(a))
							if (!Lambda.exists(o, p -> p.key.match(KName(_ == v.name => true) | KField(_ == v.name => true, _))))
								({key: KName(v.name), value: Casts.enumConstEx(a, v.c, d.name.name, v.name)} : Prop)
					];
					o = missing.concat(o);
				}
				// (`as const`: where nothing assigns its statics, an enum abstract's: its values' types as they are)
				if (o != null && typed && consts.iterator().hasNext() && assigned.length == 0 && !Lambda.exists(members, m -> switch m {
					case MProtected(MField(KField(n, _) | KName(n), _, true, _)) | MField(KField(n, _) | KName(n), _, true, _): !consts.exists(n);
					case _: false;
				}))
					asConst = true;
				o;
			case _: null;
		}
		return {object: object, asConst: asConst};
	}

	// a class's declaration in its file: a class, or (modules) an abstract's implementation as an object; then what the
	// runtime has of it (instance fields, the class by name) and what it exposes; the class or object written
	function classDecl(body:Array<St>, item:Item, c:TClass, after:Array<St>, deferredStatics:Array<St>, exposed:Array<St>):{decl:Null<ClassDecl>, object:Null<Array<Prop>>} {
		var d = item.decl;
		var members = classMembers(item, c, after, deferredStatics);
		var assigned:Array<Prop> = [];
		var o = implObject(c, d, members, assigned);
		var object = o.object, asConst = o.asConst;
		var cls:Null<ClassDecl> = null;
		if (object != null) {
			var init = ex(EObject(object));
			if (asConst) init = ex(EAsType(init, "const"));
			body.push(exp(st(SVar(VConst, [{name: d.name, init: init}]))));
			for (p in assigned) body.push(st(SExpr(ex(EAssign("=", switch p.key {
				case KField(n, ns): Lower.field(ex(EId(d.name)), n, ns);
				case KName(n): Lower.member(ex(EId(d.name)), n);
				case KString(n): ex(EIndex(ex(EId(d.name)), ex(EStr(n))));
				case KComputed(k): ex(EIndex(ex(EId(d.name)), k));
				case KPrivate(_): throw "assert";
			}, p.value)))));
		} else {
			if (typed && TsWriter.staticClash(c)) body.push(st(SRaw("// @ts-ignore")));
			cls = {
				name: d.name,
				superClass: d.superClass,
				members: members,
				tparams: d.tparams,
				superArgs: d.superArgs,
				isAbstract: d.isAbstract,
				interfaces: d.interfaces
			};
			body.push(classStatement(item, cls));
		}
		// (Type.getInstanceFields: the variables on the prototype, `null` until an instance has its own, as Genjs has them)
		if (instanceFields) {
			var vars:Array<Prop> = [
				for (f in c.clFields)
					if (isPhysicalVarField(f) && !hasClassFieldFlag(f, CfExtern) && !accessors.isBacked(f)) ({key: fieldKey(f.cfName, ins(c)), value: ex(ENull)} : Prop)
			];
			if (vars.length > 0)
				body.push(st(SExpr(ex(ECall(ex(EMember(ex(EId(global("Object"))), "assign")), [ex(EMember(ex(EId(item.sym)), "prototype")), ex(EObject(vars))])))));
		}
		if (resolveClass && !c.clKind.match(KAbstractImpl(_)))
			body.push(st(SExpr(ex(EAssign("=", ex(EIndex(rt("classes"), ex(EStr(item.path)))), ex(EId(item.sym)))))));
		expose(body, exposed, c, item);
		return {decl: cls, object: object};
	}

	// a class's declaration, as a statement of its file (as the layout has it: hot reload's constructors)
	function classStatement(item:Item, cls:ClassDecl):St return exp(st(SClass(writtenClass(item, cls))));

	// a top-level declaration, exported (modules)
	// a declaration as its file has it (modules: exported)
	function exp(s:St):St return s;

	// a module's fields (Haxe 5's module-level functions and variables) as declarations at the file's top level, a variable
	// assigned after the file's classes where its value cannot be in place (deferredStatics); their @:expose
	function moduleFieldsDecl(body:Array<St>, item:Item, c:TClass, deferredStatics:Array<St>, exposed:Array<St>) {
		beforeModuleFields(item, c, deferredStatics);
		var m = fieldsModule(c);
		// (@:expose: at the module's path, as Genjs has it; a function where it is declared, a variable once it has its value)
		function expose(f:TClassField, later:Bool)
			Genjs.processExpose(f.cfMeta, () -> dot(m.mPath) + "." + f.cfName, s -> {
				var e = st(SExpr(ex(ECall(rt("expose"), [ex(EStr(s)), ex(EId(moduleField(m, f)))]))));
				if (later) exposed.push(e) else body.push(e);
			});
		for (f in c.clStatics) {
			var fn = item.fns.get(f);
			if (fn != null) {
				body.push(exp(st(SFunction(fn))));
				expose(f, false);
				continue;
			}
			var v = item.values.get(f);
			if (v == null) continue;
			var s = moduleField(m, f);
			s.type = f.cfType;
			var isFinal = hasClassFieldFlag(f, CfFinal);
			if (item.inBody.get(f)) body.push(exp(st(SVar(isFinal ? VConst : VLet, [{name: s, init: v}])))) else {
				body.push(exp(st(SVar(VLet, [{name: s, init: null}]))));
				deferredStatics.push(st(SExpr(ex(EAssign("=", ex(EId(s)), v)))));
			}
			expose(f, true);
		}
	}

	// @:expose: a class, its static methods where it is declared, its static variables once they have their values (`later`)
	function expose(body:Array<St>, later:Array<St>, c:TClass, item:Item) {
		Genjs.processExpose(c.clMeta, () -> item.path,
			s -> body.push(st(SExpr(ex(ECall(rt("expose"), [ex(EStr(s)), ex(EId(item.sym))]))))));
		for (f in c.clStatics)
			Genjs.processExpose(f.cfMeta, () -> item.path + "." + f.cfName,
				s -> {
					var e = st(SExpr(ex(ECall(rt("expose"), [ex(EStr(s)), Lower.member(typed ? ex(EAs(ex(EId(item.sym)))) : ex(EId(item.sym)), f.cfName)]))));
					if (f.cfKind.match(Method(_))) body.push(e) else later.push(e);
				});
	}

	// `const E = $hx.declareEnum({ C: function (a, b) { this.a = a; this.b = b; }, D: null, ..., [$hx.name]: path }, meta)`:
	// a constructor of arguments a function `new` constructs, the others `null` (the runtime makes their values); in
	// TypeScript with the enum's declaration and its types (Ts.enumTypes, docs/js.md, Enums); its arguments of `declareEnum`
	// (hot reload compares them)
	function enumDecl(body:Array<St>, item:Item, e:TEnum, named:Bool):Array<Ex> {
		var names = [for (n in e.eConstrs.names()) n];
		names.sort((a, b) -> e.eConstrs.find(a).efIndex - e.eConstrs.find(b).efIndex);
		// (minified fields: the constructors' keys, the parameters' fields, renamed in the enum's namespaces, FieldNames)
		var cns = fieldNames == null ? -1 : fieldNames.enumCtorNs(e);
		var spec:Array<Prop> = [];
		for (n in names) {
			var f = e.eConstrs.find(n);
			var value = switch follow(f.efType) {
				case TFun(s) if (s.args.length > 0):
					var ps = [for (a in s.args) new Sym(SLocal, RESERVED.exists(a.name) ? "$" + a.name : a.name)];
					var fnBody = [for (i in 0...ps.length) st(SExpr(ex(EAssign("=", Lower.field(ex(EThis), s.args[i].name, NEnumParam(e)), ex(EId(ps[i]))))))];
					ex(EFn({params: ps, rest: false, arrow: false, body: fnBody, thisAny: typed ? true : null, ctor: true, contextual: true}));
				case _:
					ex(ENull);
			}
			spec.push({key: cns < 0 ? key(n) : fieldKey(n, NEnumCtor(e)), value: value});
		}
		if (named) spec.push({key: KComputed(rt("name")), value: ex(EStr(item.path))});
		var args = [ex(EObject(spec))];
		switch Texpr.buildMetadata(com.basic, item.t) {
			case null:
			case m: args.push(lowerNow(l -> l.expr(m)));
		}
		// (the constructors' names apart, their keys renamed, where the program reads them: Std.string, Type.enumConstructor)
		if (cns >= 0 && (tight || fieldsDebug) && fieldNames.constructsRead) {
			if (args.length < 2) args.push(ex(ENull));
			args.push(ex(EArray([for (n in names) ex(EStr(n))])));
		}
		if (typed) index();
		body.push(exp(st(SEnum(item.sym, ex(ECall(rt("declareEnum"), args)), e, typed ? enumIndex() : null))));
		return args;
	}
}
