package hxmc.es;

using StringTools;

// The runtime: `$hx`, an object of the symbols reflection's data is under, and of the helpers the generated code
// calls, with only what the program uses. A part is source (`code`), or a function of js.HxRuntime (`fn`), lowered
// and printed as the program's code (minified with it); it names others it needs (`needs`). `{Boot}` in a part's
// code is a type's binding (Generator).
class Runtime {
	public static final PARTS:Array<{name:String, needs:Array<String>, ?code:String, ?fn:String, ?key:String}> = [
		// symbols (Symbol.for: two programs on one page share them)
		{name: "name", needs: [], code: 'name: Symbol.for("haxe.name")'},
		{name: "interfaces", needs: [], code: 'interfaces: Symbol.for("haxe.interfaces")'},
		{name: "properties", needs: [], code: 'properties: Symbol.for("haxe.properties")'},
		{name: "staticProperties", needs: [], code: 'staticProperties: Symbol.for("haxe.staticProperties")'},
		{name: "isInterface", needs: [], code: 'isInterface: Symbol.for("haxe.isInterface")'},
		{name: "fields", needs: [], code: 'fields: Symbol.for("haxe.fields")'},
		{name: "index", needs: [], code: 'index: Symbol.for("haxe.index")'},
		{name: "constructs", needs: [], code: 'constructs: Symbol.for("haxe.constructs")'},
		{name: "enumOf", needs: [], code: 'enumOf: Symbol.for("haxe.enum")'},
		{name: "closures", needs: [], code: 'closures: Symbol.for("haxe.closures")'},
		// registries (Type.resolveClass, Type.resolveEnum), @:expose's
		{name: "classes", needs: [], code: "classes: {}"},
		{name: "enums", needs: [], code: "enums: {}"},
		// the values of the core types Std.isOfType takes
		{name: "Int", needs: [], code: "Int: {}"},
		{name: "Dynamic", needs: [], code: "Dynamic: {}"},
		{name: "Float", needs: [], code: "Float: Number"},
		{name: "Bool", needs: [], code: "Bool: Boolean"},
		{name: "Class", needs: [], code: "Class: {}"},
		{name: "Enum", needs: [], code: "Enum: {}"},
		// a method as a value, the same function each time for the same object and method
		{
			name: "bind",
			needs: ["closures"],
			fn: "bind"
		},
		{
			name: "arrayIterator",
			needs: [],
			fn: "arrayIterator"
		},
		{
			name: "arrayKeyValueIterator",
			needs: [],
			fn: "arrayKeyValueIterator"
		},
		// `.iterator` and `.iterator()` of what may be an Array
		{
			name: "iterator",
			needs: ["arrayIterator", "bind"],
			fn: "iterator"
		},
		{
			name: "keyValueIterator",
			needs: ["arrayKeyValueIterator", "bind"],
			fn: "keyValueIterator"
		},
		{
			name: "getIterator",
			needs: ["arrayIterator"],
			fn: "getIterator"
		},
		{
			name: "getKeyValueIterator",
			needs: ["arrayKeyValueIterator"],
			fn: "getKeyValueIterator"
		},
		// the base of every enum's values
		{
			name: "EnumValue",
			needs: [],
			code: "EnumValue: class EnumValue {}"
		},
		// an enum: its constructors by name, in their order (js.HxRuntime.declareEnum)
		{
			name: "declareEnum",
			needs: ["index", "constructs", "enumOf", "EnumValue"],
			fn: "declareEnum"
		},
		// an interface's value, which `instanceof` checks (its implementations list it: $hx.interfaces)
		{
			name: "interface",
			needs: ["name", "interfaces", "isInterface", "fields"],
			fn: "interfaceValue"
		},
		// the splits' files: the bindings they take (`scope`), their files by name, where they are, those loaded
		{name: "scope", needs: [], code: "scope: {}"},
		{name: "files", needs: [], code: "files: {}"},
		{name: "base", needs: [], code: "base: null"},
		{name: "loaded", needs: [], code: "loaded: {}"},
		// a split's file, loaded once (js.Bundle.import, relative to js.Bundle.base or the main file): its initializers
		{
			name: "load",
			needs: ["scope", "files", "base", "loaded"],
			fn: "load"
		},
		// (modules) the types the runtime names, which their modules register
		{name: "types", needs: [], code: "types: {}"},
		// (modules) a split's file, loaded once (js.Bundle.import, relative to js.Bundle.base or this file): its initializers
		{
			name: "loadModule",
			needs: ["files", "loaded"],
			fn: "loadModule", key: "load"
		},
		// @:expose: a path under the global object
		{
			name: "expose",
			needs: [],
			fn: "expose"
		},
	];

	// (-D hxmc.js.hot) `bind`: js.Hot's, which a patch's methods reach (hxmc-es/js/Hot.hx)
	public static final HOT_BIND = "function (o, name) {\n\treturn {js.Hot}.bind(o, name);\n}";

	// (TypeScript) the runtime's type: its symbols unique (a class's computed keys), the base of enums' values (exported:
	// the files that name it import it), `declareEnum`'s; the rest `any`
	public static final TS = "declare namespace Hx {
" + [
		for (s in ["name", "interfaces", "properties", "staticProperties", "isInterface", "fields", "index", "constructs", "enumOf", "closures"])
			"\tconst " + s + ": unique symbol;\n"
	].join("") + "	interface EnumValue {
		readonly [index]: number;
		readonly [enumOf]: object;
	}
	const EnumValue: abstract new () => EnumValue;
	type EnumInit<S> = S extends abstract new (...a: infer A) => any ? (this: any, ...a: A) => void : null;
	type EnumOf<D> = { [K in keyof D]: D[K] extends abstract new (...a: any) => infer R ? R : D[K] }[keyof D];
	function declareEnum<D>(spec: { [K in keyof D]: EnumInit<D[K]> } & { [name]?: string }, meta?: any, names?: string[]): D & { [Symbol.hasInstance](v: unknown): v is EnumOf<D> };
}
export type EnumValue = Hx.EnumValue;
";

	// what `uses` needs, with what those need
	public static function closure(uses:Map<String, Bool>):Map<String, Bool> {
		var out = new Map<String, Bool>();
		function add(n:String) {
			if (out.exists(n)) return;
			var p = Lambda.find(PARTS, x -> x.name == n);
			if (p == null) return;
			out.set(n, true);
			for (d in p.needs) add(d);
		}
		for (k in uses.keys()) add(k);
		return out;
	}

	// `const $hx = { ... };` with the parts used; `type` resolves `{Name}`; `values`: a part's value, where the output has it
	// (the splits' files, where they are); `fns`: a function part's code (js.HxRuntime's, printed); `tight`: minified
	public static function source(uses:Map<String, Bool>, type:String->String, ?values:Map<String, String>, fns:String->String,
			tight:Bool):String {
		var all = closure(uses);
		var sep = tight ? ":" : ": ";
		function code(p:{name:String, ?code:String, ?fn:String, ?key:String}):String {
			var key = p.key != null ? p.key : p.name;
			if (values != null && values.exists(p.name)) return key + sep + values.get(p.name);
			if (p.fn != null) return key + sep + fns(p.fn);
			return tight ? p.code.replace(": ", ":") : p.code;
		}
		var parts = [for (p in PARTS) if (all.exists(p.name)) tight ? code(p) : "\t" + code(p).split("\n").join("\n\t")];
		if (parts.length == 0) return "";
		var code = tight ? "const $hx={" + parts.join(",") + "};\n" : "const $hx = {\n" + parts.join(",\n") + "\n};\n";
		return ~/\{([A-Za-z_][A-Za-z0-9_.]*)\}/g.map(code, r -> {
			var t = type(r.matched(1));
			t == null ? r.matched(0) : t;
		});
	}
}
