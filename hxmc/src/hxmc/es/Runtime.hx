package hxmc.es;

import core.Meta;
import core.Texpr;
import core.TType;

using StringTools;

// Builds the `$hx` runtime object from js.Hx (hxmc/portable/js/Hx.hx). Only the fields the program uses are emitted, plus
// the fields those read. `@:needs` lists extra dependencies that untyped code hides. `@:key` renames a field.
class Runtime {
	static final NEEDS = Meta.Custom(":needs");
	static final KEY = Meta.Custom(":key");

	// Includes inline functions, since code calls them when they are not inlined (-D no-inline).
	final parts:Array<{name:String, key:String, field:TClassField, needs:Array<String>}> = [];

	public function new(hx:Null<TClass>) {
		if (hx != null) add(hx);
	}

	// Also called after Hx for a runtime's own extra class.
	public function add(hx:TClass) {
		for (f in hx.clStatics) {
			var needs = [];
			function walk(e:TExpr) {
				switch e.eexpr {
					case TField(_, FStatic(c, g)) if (c == hx && g != f && !needs.contains(g.cfName)): needs.push(g.cfName);
					case _:
				}
				Texpr.iter(walk, e);
			}
			if (f.cfExpr != null) walk(f.cfExpr);
			var m = Meta.getOpt(NEEDS, f.cfMeta);
			if (m != null) for (e in m.exprs) switch e.expr {
				case EConst(Ident(n)): needs.push(n);
				case _:
			}
			var k = Meta.getOpt(KEY, f.cfMeta);
			var key = k == null ? f.cfName : switch k.exprs[0].expr {
				case EConst(String(s, _)): s;
				case _: f.cfName;
			}
			parts.push({name: f.cfName, key: key, field: f, needs: needs});
		}
	}

	public function closure(uses:Map<String, Bool>):Map<String, Bool> {
		var out = new Map<String, Bool>();
		function add(n:String) {
			if (out.exists(n)) return;
			var p = Lambda.find(parts, x -> x.name == n);
			if (p == null) return;
			out.set(n, true);
			for (d in p.needs) add(d);
		}
		for (k in uses.keys()) add(k);
		return out;
	}

	// `type` resolves `{Name}` placeholders. `values` holds parts whose code already sits elsewhere (split files).
	// `tight` means minified.
	public function source(uses:Map<String, Bool>, type:String->String, ?values:Map<String, String>, print:TClassField->String,
			tight:Bool):String {
		var all = closure(uses);
		var sep = tight ? ":" : ": ";
		function code(p:{name:String, key:String, field:TClassField}):String
			return p.key + sep + (values != null && values.exists(p.name) ? values.get(p.name) : print(p.field));
		var parts = [for (p in parts) if (all.exists(p.name)) tight ? code(p) : "\t" + code(p).split("\n").join("\n\t")];
		if (parts.length == 0) return "";
		var code = tight ? "const $hx={" + parts.join(",") + "};\n" : "const $hx = {\n" + parts.join(",\n") + "\n};\n";
		return ~/\{([A-Za-z_][A-Za-z0-9_.]*)\}/g.map(code, r -> {
			var t = type(r.matched(1));
			t == null ? r.matched(0) : t;
		});
	}
}
