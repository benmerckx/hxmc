package js;

import js.Syntax;
import js.lib.Object;
import js.lib.Symbol;

// The runtime of -D js.mode=bundled: `$hx`, an object of the symbols reflection's data is under, the registries and the
// functions the generated code calls. The generator writes the fields the program uses, with the fields those use
// (what they read of Hx, and what `@:needs` names: what untyped code reads), as `$hx`'s, lowered and printed as the
// program's code (minified with it); this class nowhere else (hxmc.es.Runtime). `{js.Bundle}` in untyped code is that
// type's binding.
@:native("$hx") @:keep @:noCompletion class Hx {
	// symbols (Symbol.for: two programs on one page share them)
	// a class's or enum's path
	public static final name:Symbol = Symbol.for_("haxe.name");
	// the interfaces a class implements (their values)
	public static final interfaces:Symbol = Symbol.for_("haxe.interfaces");
	// an instance's and a class's properties: their accessor methods by name
	public static final properties:Symbol = Symbol.for_("haxe.properties");
	public static final staticProperties:Symbol = Symbol.for_("haxe.staticProperties");
	// on an interface's value
	public static final isInterface:Symbol = Symbol.for_("haxe.isInterface");
	// a class's variables (Type.getInstanceFields), an interface's fields
	public static final fields:Symbol = Symbol.for_("haxe.fields");
	// an enum value's index (on its constructor's prototype), an enum's constructors' names
	public static final index:Symbol = Symbol.for_("haxe.index");
	public static final constructs:Symbol = Symbol.for_("haxe.constructs");
	// an enum value's enum (on its constructor's prototype)
	public static final enumOf:Symbol = Symbol.for_("haxe.enum");
	// a method as a value's cache, on its object
	public static final closures:Symbol = Symbol.for_("haxe.closures");

	// registries (Type.resolveClass, Type.resolveEnum), @:expose's
	public static final classes:haxe.DynamicAccess<Dynamic> = {};
	public static final enums:haxe.DynamicAccess<Dynamic> = {};

	// the values of the core types Std.isOfType takes
	public static final Int:Dynamic = {};
	public static final Dynamic:Dynamic = {};
	public static final Float:Dynamic = Syntax.code("Number");
	public static final Bool:Dynamic = Syntax.code("Boolean");
	public static final Class:Dynamic = {};
	public static final Enum:Dynamic = {};

	// the base of every enum's values (with a toString where the program has js.Boot's __string_rec: the generator's)
	public static final EnumValue:Dynamic = Syntax.code("class EnumValue {}");

	// the splits' files: the bindings they take (`scope`), their files by name, where they are (the generator's), those
	// loaded
	public static final scope:haxe.DynamicAccess<Dynamic> = {};
	public static final files:haxe.DynamicAccess<String> = {};
	public static final base:String = null;
	public static final loaded:haxe.DynamicAccess<Dynamic> = {};
	// (modules) the types the runtime names, which their modules register
	public static final types:haxe.DynamicAccess<Dynamic> = {};

	// a method as a value, the same function each time for the same object and method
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

	// `.iterator` and `.iterator()` of what may be an Array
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

	// an enum: its constructors by name, in their order (`spec`: a function each, which `new` constructs, `null` for a
	// value of none of arguments; its path under $hx.name, where the program reads it): their indexes, their enum on
	// their prototypes; its path, its list of them, its @:meta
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

	// an interface's value, which `instanceof` checks (its implementations list it: $hx.interfaces)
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

	// (`$hx`'s, untyped: @:needs)
	// a split's file, loaded once (js.Bundle.import, relative to js.Bundle.base or the main file): its initializers
	@:needs(files, base, loaded) public static function load(name:String):Dynamic {
		var url = Syntax.code("new URL($hx.files[{0}] + \".js\", {js.Bundle}.base ?? $hx.base).href", name);
		return Syntax.code("{js.Bundle}.import({0}).then((m) => $hx.loaded[{1}] ??= m.default($hx))", url, name);
	}

	// (modules: written as `load`) a split's file, loaded once (js.Bundle.import, relative to js.Bundle.base or this file): its initializers
	@:key("load") @:needs(files, loaded) public static function loadModule(name:String):Dynamic {
		var url = Syntax.code("new URL($hx.files[{0}] + \".js\", {js.Bundle}.base ?? import.meta.url).href", name);
		return Syntax.code("{js.Bundle}.import({0}).then((m) => $hx.loaded[{1}] ??= m.default)", url, name);
	}

	// @:expose: a path under the global object
	public static function expose(path:String, value:Dynamic) {
		var parts = path.split(".");
		var last = parts.pop();
		var o:Dynamic = Syntax.code("globalThis");
		for (p in parts) o = Syntax.code("({0}[{1}] ??= {})", o, p);
		Hx.set(o, last, value);
	}

	// o[s]
	public static inline function get(o:Dynamic, s:Symbol):Dynamic return untyped o[s];

	// o[k] = v
	public static inline function set(o:Dynamic, k:Dynamic, v:Dynamic):Void untyped o[k] = v;

	// o's own o[s], or null
	public static inline function own(o:Dynamic, s:Symbol):Dynamic return Object.prototype.hasOwnProperty.call(o, s) ? get(o, s) : null;
}
