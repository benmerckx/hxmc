package js;

import js.Syntax;
import js.lib.Object;
import js.lib.Symbol;

// The runtime's functions (hxmc.es.Runtime: its parts, which the program's code calls as `$hx.<name>`): the generator
// lowers the ones the program uses into `$hx`, as it does the program's code (minified with it), and writes this class
// nowhere else. What they read of `$hx` they read as js.Hx; what untyped code does, as `Syntax.code`. `{js.Bundle}` in
// untyped code is that type's binding (Runtime.source).
@:keep @:noCompletion class HxRuntime {
	// a method as a value, the same function each time for the same object and method
	static function bind(o:Dynamic, name:String):Dynamic {
		var m:Dynamic = untyped o[name];
		if (m == null) return null;
		if (Syntax.typeof(o) != "object" && Syntax.typeof(o) != "function") return m.bind(o);
		var cache:js.lib.Map<Dynamic, Dynamic> = Syntax.code("Object.hasOwn({0}, {1})", o, Hx.closures) ? Hx.get(o, Hx.closures) : Syntax.code("({0}[{1}] = new Map())", o, Hx.closures);
		var f:Dynamic = cache.get(m);
		if (Syntax.strictEq(f, js.Lib.undefined)) cache.set(m, f = m.bind(o));
		return f;
	}

	static function arrayIterator(a:Array<Dynamic>):Dynamic {
		var i = 0;
		return {hasNext: () -> i < a.length, next: () -> a[i++]};
	}

	static function arrayKeyValueIterator(a:Array<Dynamic>):Dynamic {
		var i = 0;
		return {hasNext: () -> i < a.length, next: () -> {key: i, value: a[i++]}};
	}

	// `.iterator` and `.iterator()` of what may be an Array
	static function iterator(o:Dynamic):Dynamic {
		if (Syntax.code("Array.isArray({0})", o)) return () -> Hx.arrayIterator(o);
		return Syntax.typeof(Syntax.code("{0}.iterator", o)) == "function" ? Hx.bind(o, "iterator") : Syntax.code("{0}.iterator", o);
	}

	static function keyValueIterator(o:Dynamic):Dynamic {
		if (Syntax.code("Array.isArray({0})", o)) return () -> Hx.arrayKeyValueIterator(o);
		return Syntax.typeof(Syntax.code("{0}.keyValueIterator", o)) == "function" ? Hx.bind(o, "keyValueIterator") : Syntax.code("{0}.keyValueIterator", o);
	}

	static function getIterator(o:Dynamic):Dynamic
		return Syntax.code("Array.isArray({0})", o) ? Hx.arrayIterator(o) : Syntax.code("{0}.iterator()", o);

	static function getKeyValueIterator(o:Dynamic):Dynamic
		return Syntax.code("Array.isArray({0})", o) ? Hx.arrayKeyValueIterator(o) : Syntax.code("{0}.keyValueIterator()", o);

	// an enum: its constructors by name, in their order (`spec`: a function each, which `new` constructs, `null` for a
	// value of none of arguments; its path under $hx.name, where the program reads it): their indexes, their enum on
	// their prototypes; its path, its list of them, its @:meta
	static function declareEnum(spec:Dynamic, meta:Dynamic, names:Array<String>):Dynamic {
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
	static function interfaceValue(name:String, supers:Dynamic, fields:Dynamic):Dynamic {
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

	// a split's file, loaded once (js.Bundle.import, relative to js.Bundle.base or the main file): its initializers
	static function load(name:String):Dynamic {
		var url = Syntax.code("new URL($hx.files[{0}] + \".js\", {js.Bundle}.base ?? $hx.base).href", name);
		return Syntax.code("{js.Bundle}.import({0}).then((m) => $hx.loaded[{1}] ??= m.default($hx))", url, name);
	}

	// (modules) a split's file, loaded once (js.Bundle.import, relative to js.Bundle.base or this file): its initializers
	static function loadModule(name:String):Dynamic {
		var url = Syntax.code("new URL($hx.files[{0}] + \".js\", {js.Bundle}.base ?? import.meta.url).href", name);
		return Syntax.code("{js.Bundle}.import({0}).then((m) => $hx.loaded[{1}] ??= m.default)", url, name);
	}

	// @:expose: a path under the global object
	static function expose(path:String, value:Dynamic) {
		var parts = path.split(".");
		var last = parts.pop();
		var o:Dynamic = Syntax.code("globalThis");
		for (p in parts) o = Syntax.code("({0}[{1}] ??= {})", o, p);
		Hx.set(o, last, value);
	}
}
