package js;

import js.Syntax;
import js.lib.Object;
import js.lib.Symbol;

// The `$hx` runtime object: reflection symbols, registries, and helpers the generated code calls.
// hxmc.es.Runtime emits only the fields the program uses, plus their dependencies. `@:needs` lists
// dependencies that untyped code hides. `{js.Bundle}` in untyped code becomes that type's binding.
@:native("$hx") @:keep @:noCompletion class Hx {
	// Symbol.for, so two programs on one page share them.
	public static final name:Symbol = Symbol.for_("haxe.name");
	public static final interfaces:Symbol = Symbol.for_("haxe.interfaces");
	// property name => accessor methods, for instances and for classes
	public static final properties:Symbol = Symbol.for_("haxe.properties");
	public static final staticProperties:Symbol = Symbol.for_("haxe.staticProperties");
	public static final isInterface:Symbol = Symbol.for_("haxe.isInterface");
	public static final fields:Symbol = Symbol.for_("haxe.fields");
	// `index` and `enumOf` live on each enum constructor's prototype.
	public static final index:Symbol = Symbol.for_("haxe.index");
	public static final constructs:Symbol = Symbol.for_("haxe.constructs");
	public static final enumOf:Symbol = Symbol.for_("haxe.enum");
	public static final closures:Symbol = Symbol.for_("haxe.closures");

	// For Type.resolveClass and Type.resolveEnum.
	public static final classes:haxe.DynamicAccess<Dynamic> = {};
	public static final enums:haxe.DynamicAccess<Dynamic> = {};

	// Values that stand for core types in Std.isOfType.
	public static final Int:Dynamic = {};
	public static final Dynamic:Dynamic = {};
	public static final Float:Dynamic = Syntax.code("Number");
	public static final Bool:Dynamic = Syntax.code("Boolean");
	public static final Class:Dynamic = {};
	public static final Enum:Dynamic = {};

	// The generator replaces this with a version that has toString when js.Boot.__string_rec exists.
	public static final EnumValue:Dynamic = Syntax.code("class EnumValue {}");

	// Code splitting state. The generator fills in `files` and `base`.
	public static final scope:haxe.DynamicAccess<Dynamic> = {};
	public static final files:haxe.DynamicAccess<String> = {};
	public static final base:String = null;
	public static final loaded:haxe.DynamicAccess<Dynamic> = {};
	// Module output: types the runtime refers to, registered by their modules.
	public static final types:haxe.DynamicAccess<Dynamic> = {};

	// Returns the same function each time for the same object and method, so closures compare equal.
	public static function bind(o:Dynamic, name:String):Dynamic {
		var m:Dynamic = untyped o[name];
		if (m == null) return null;
		if (Syntax.typeof(o) != "object" && Syntax.typeof(o) != "function") return m.bind(o);
		var cache:js.lib.Map<Dynamic, Dynamic> = Syntax.code("Object.hasOwn({0}, {1})", o, Hx.closures) ? Hx.get(o, Hx.closures) : Syntax.code("({0}[{1}] = new Map())", o, Hx.closures);
		var f:Dynamic = cache.get(m);
		if (Syntax.strictEq(f, Syntax.code("undefined"))) cache.set(m, f = m.bind(o));
		return f;
	}

	public static function arrayIterator(a:Array<Dynamic>):Dynamic {
		var i = 0;
		return {hasNext: () -> i < a.length, next: () -> a[i++]};
	}

	public static function arrayKeyValueIterator(a:Array<Dynamic>):Dynamic {
		var i = 0;
		return {hasNext: () -> i < a.length, next: () -> {key: i, value: a[i++]}};
	}

	public static function iterator(o:Dynamic):Dynamic {
		if (Syntax.code("Array.isArray({0})", o)) return () -> Hx.arrayIterator(o);
		return Syntax.typeof(Syntax.code("{0}.iterator", o)) == "function" ? Hx.bind(o, "iterator") : Syntax.code("{0}.iterator", o);
	}

	public static function keyValueIterator(o:Dynamic):Dynamic {
		if (Syntax.code("Array.isArray({0})", o)) return () -> Hx.arrayKeyValueIterator(o);
		return Syntax.typeof(Syntax.code("{0}.keyValueIterator", o)) == "function" ? Hx.bind(o, "keyValueIterator") : Syntax.code("{0}.keyValueIterator", o);
	}

	public static function getIterator(o:Dynamic):Dynamic
		return Syntax.code("Array.isArray({0})", o) ? Hx.arrayIterator(o) : Syntax.code("{0}.iterator()", o);

	public static function getKeyValueIterator(o:Dynamic):Dynamic
		return Syntax.code("Array.isArray({0})", o) ? Hx.arrayKeyValueIterator(o) : Syntax.code("{0}.keyValueIterator()", o);

	// `spec` maps constructor names, in index order, to a constructor function, or null for a constructor
	// without arguments.
	public static function declareEnum(spec:Dynamic, ?meta:Dynamic, ?names:Array<String>):Dynamic {
		var e:Dynamic = {};
		var keys = Object.keys(spec);
		for (i in 0...keys.length) {
			var n = keys[i];
			var f:Dynamic = untyped spec[n];
			var nullary = f == null;
			if (nullary) f = Syntax.code("{ [{0}]: function () {} }[{0}]", n);
			f.prototype = Object.create(Hx.EnumValue.prototype, cast {constructor: {value: f, writable: true, configurable: true}});
			Hx.set(f.prototype, Hx.index, i);
			Hx.set(f.prototype, Hx.enumOf, e);
			Hx.set(e, n, nullary ? Syntax.construct(f) : f);
		}
		Hx.set(e, Hx.constructs, names != null ? names : keys);
		Object.defineProperty(e, cast Symbol.hasInstance, {value: (o:Dynamic) -> o != null && Syntax.strictEq(Hx.get(o, Hx.enumOf), e)});
		if (Syntax.code("Object.hasOwn({0}, {1})", spec, Hx.name)) Hx.set(e, Hx.name, Hx.get(spec, Hx.name));
		if (meta != null) e.__meta__ = meta;
		return e;
	}

	// An interface value that works with `instanceof`. Classes list their interfaces under $hx.interfaces.
	@:native("interface") public static function interfaceValue(name:String, supers:Dynamic, fields:Dynamic):Dynamic {
		var i:Dynamic = {};
		Hx.set(i, Hx.name, name);
		Hx.set(i, Hx.isInterface, true);
		if (fields != null) Hx.set(i, Hx.fields, fields);
		if (supers != null) Object.defineProperty(i, cast Hx.interfaces, {get: supers});
		function has(c:Dynamic):Bool {
			while (c != null && !Syntax.strictEq(c, Syntax.code("Function.prototype"))) {
				if (Syntax.strictEq(c, i)) return true;
				if (Syntax.code("Object.hasOwn({0}, {1})", c, Hx.interfaces))
					for (s in (Hx.get(c, Hx.interfaces) : Array<Dynamic>)) if (Syntax.strictEq(s, i) || has(s)) return true;
				c = Object.getPrototypeOf(c);
			}
			return false;
		}
		Object.defineProperty(i, cast Symbol.hasInstance, {value: (o:Dynamic) -> o != null && has(o.constructor)});
		return i;
	}

	// Loads a split file once and returns its initializers. Bundled output resolves it against the main file.
	@:needs(files, base, loaded) public static function load(name:String):Dynamic {
		var url = Syntax.code("new URL($hx.files[{0}] + \".js\", {js.Bundle}.base ?? $hx.base).href", name);
		return Syntax.code("{js.Bundle}.import({0}).then((m) => $hx.loaded[{1}] ??= m.default($hx))", url, name);
	}

	// The module output's `load`, which resolves against this file.
	@:key("load") @:needs(files, loaded) public static function loadModule(name:String):Dynamic {
		var url = Syntax.code("new URL($hx.files[{0}] + \".js\", {js.Bundle}.base ?? import.meta.url).href", name);
		return Syntax.code("{js.Bundle}.import({0}).then((m) => $hx.loaded[{1}] ??= m.default)", url, name);
	}

	public static function expose(path:String, value:Dynamic) {
		var parts = path.split(".");
		var last = parts.pop();
		var o:Dynamic = Syntax.code("globalThis");
		for (p in parts) o = Syntax.code("({0}[{1}] ??= {})", o, p);
		Hx.set(o, last, value);
	}

	public static inline function get(o:Dynamic, s:Symbol):Dynamic return untyped o[s];

	public static inline function set(o:Dynamic, k:Dynamic, v:Dynamic):Void untyped o[k] = v;

	public static inline function own(o:Dynamic, s:Symbol):Dynamic return Object.prototype.hasOwnProperty.call(o, s) ? get(o, s) : null;
}
