package js;

import js.Syntax;
import js.lib.Object;

// The runtime side of hot reload (see "Hot reload" in docs/js.md). Patch files written by hxmc.es.HotWriter
// call these functions.
@:keep class Hot {
	// class => patched class whose constructor now builds its instances
	static final ctors = new js.lib.Map<Dynamic, Dynamic>();
	// module path => setter for its functions
	static final modules = new js.lib.Map<String, (String, Dynamic) -> Void>();

	// All changes are built before any is applied, so a patch that throws while building changes nothing.
	public static function apply(changes:Array<() -> Void>) {
		for (c in changes) c();
	}

	public static function patched(c:Dynamic):Bool return ctors.size > 0 && ctors.has(c);

	public static function construct(c:Dynamic, args:Dynamic, target:Dynamic):Dynamic return Syntax.code("globalThis.Reflect.construct({0}, {1}, {2})", ctors.get(c), args, target);

	public static function module(path:String, set:(String, Dynamic) -> Void) modules.set(path, set);

	// Copies the members of `fresh` onto c. `fresh` extends c's super class so `super` inside it still works.
	// o.removed names deleted members ("s:" prefix for statics). o.ctor makes `fresh` construct new instances.
	// o.fields gives initializers for new fields. Existing instances get the value lazily on first access.
	public static function cls(c:Dynamic, fresh:Dynamic, o:Dynamic):() -> Void return () -> {
		if (own(o, "superClass")) {
			var s:Dynamic = o.superClass;
			Object.setPrototypeOf(c, s == null ? Syntax.code("Function.prototype") : s);
			Object.setPrototypeOf(c.prototype, s == null ? Object.prototype : s.prototype);
		}
		copy(c, fresh);
		copy(c.prototype, fresh.prototype);
		if (o.removed != null) for (r in (o.removed : Array<String>)) Syntax.delete(StringTools.startsWith(r, "s:") ? c : c.prototype, r.substr(2));
		if (o.ctor) ctors.set(c, fresh);
		if (o.fields != null) for (k in keys(o.fields)) {
			var init:Dynamic = Syntax.field(o.fields, k);
			Object.defineProperty(c.prototype, k, {
				configurable: true,
				get: function() {
					var self = js.Lib.nativeThis;
					var v = init.call(self);
					set(self, k, v);
					return v;
				},
				set: function(v:Dynamic) set(js.Lib.nativeThis, k, v)
			});
		}
	}

	// Existing values of argument-less constructors are kept, since the program may hold them.
	public static function enumeration(e:Dynamic, spec:Dynamic, ?meta:Dynamic, ?names:Array<String>):() -> Void {
		var fresh:Dynamic = Hx.declareEnum(spec, meta, names);
		return () -> {
			for (n in Object.keys(spec)) {
				var c:Dynamic = Syntax.field(fresh, n), ctor = Syntax.typeof(c) == "function";
				Hx.set(ctor ? c.prototype : Object.getPrototypeOf(c), Hx.enumOf, e);
				if (ctor || !own(e, n)) Hx.set(e, n, c);
			}
			Hx.set(e, Hx.constructs, Hx.get(fresh, Hx.constructs));
		}
	}

	public static function object(a:Dynamic, fresh:Dynamic, removed:Array<String>):() -> Void return () -> {
		copy(a, fresh);
		for (r in removed) Syntax.delete(a, r);
	}

	// Does nothing for a module that is not loaded yet. It will load the new code anyway.
	public static function functions(path:String, fns:Dynamic):() -> Void return () -> {
		var set = modules.get(path);
		if (set != null) for (n in Object.keys(fns)) set(n, Syntax.field(fns, n));
	}

	// Used as `$hx.bind`. The bound function looks the method up on the prototype at each call, so it sees later
	// patches and stays the same function across them. Own properties, like dynamic methods, are bound directly.
	public static function bind(o:Dynamic, name:String):Dynamic {
		var m:Dynamic = Syntax.field(o, name);
		if (m == null) return null;
		if (Syntax.typeof(o) != "object" && Syntax.typeof(o) != "function") return m.bind(o);
		var mine = own(o, name);
		var key:Dynamic = mine ? m : name;
		var cache:js.lib.Map<Dynamic, Dynamic> = own(o, Hx.closures) ? Hx.get(o, Hx.closures) : {
			var c = new js.lib.Map();
			Hx.set(o, Hx.closures, c);
			c;
		}
		var f = cache.get(key);
		if (f == null) cache.set(key, f = mine ? m.bind(o) : Reflect.makeVarArgs(a -> Syntax.field(Object.getPrototypeOf(o), name).apply(o, a)));
		return f;
	}

	// Skips a function's own `name`, `length` and `prototype` (not writable) and a prototype's `constructor`.
	static function copy(to:Dynamic, from:Dynamic) {
		for (k in keys(from)) {
			var d:Dynamic = Object.getOwnPropertyDescriptor(from, k);
			if (k != "constructor" && (d.writable || d.get != null || d.set != null)) Object.defineProperty(to, k, d);
		}
	}

	// Includes symbols. Uses globalThis.Reflect because the program may define its own `Reflect`.
	static inline function keys(o:Dynamic):Array<Dynamic> return Syntax.code("globalThis.Reflect.ownKeys({0})", o);

	static inline function own(o:Dynamic, k:Dynamic):Bool return Object.prototype.hasOwnProperty.call(o, k);

	static function set(o:Dynamic, k:Dynamic, v:Dynamic) {
		Object.defineProperty(o, k, {value: v, writable: true, enumerable: true, configurable: true});
	}
}
