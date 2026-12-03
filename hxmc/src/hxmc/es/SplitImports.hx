package hxmc.es;

import core.TType;
import core.TFunctions.*;
import hxmc.es.Splits;
import hxmc.es.Es;
import hxmc.es.Generator;

using StringTools;

// Prints how a split is loaded. In modules mode, a split's call `import()`s the modules its code needs. Also prints the
// runtime's table of split files. Splits decides what each split holds.
@:access(hxmc.es.Generator)
class SplitImports {
	final gen:Generator;

	public function new(gen:Generator) {
		this.gen = gen;
	}

	// A split's code is lowered at its call site, but its needs are recorded on the split's own file, not the caller's.
	// Runtime names are the exception: the caller imports those as usual.
	public function fileOfSplit(s:SplitPoint):Int return Lambda.find(gen.files, x -> gen.isSplit(x) && x.chunk == s.chunk).id;

	function reach(roots:Array<Int>):Map<Int, Bool> {
		var seen = new Map<Int, Bool>();
		var stack = roots.copy();
		while (stack.length > 0) {
			var i = stack.pop();
			if (seen.exists(i)) continue;
			seen.set(i, true);
			for (d in gen.files[i].deps) stack.push(d);
		}
		return seen;
	}

	// Returns the load expression for a split called from file `current`, and the destructuring pattern for the
	// bindings it needs (`[{ A, B }, , { C }]`). Modules are loaded all at once, unless two of them form a cycle. Then
	// they load one after the other, because whichever runs first defines its classes first.
	public function splitImport(current:Int, id:Int):{load:String, pattern:String} {
		var f = gen.files[id], caller = gen.files[current];
		var names = new Map<Int, Array<Sym>>();
		for (s => from in f.needs) if (from > 0 && from != current && caller.needs.get(s) != from) {
			var l = names.get(from);
			if (l == null) names.set(from, l = []);
			l.push(s);
		}
		// When the split runs, the entry and the calling module have already run, with all they import.
		var before = reach([0, current]);
		var list = [for (k in names.keys()) k];
		list.sort((a, b) -> a - b);
		var loaded = [for (k => v in before) k => v];
		for (k in reach(list).keys()) loaded.set(k, true);
		for (t in f.chunk.types) {
			var item = gen.byPath.get(dot(tPath(t.t)));
			if (item != null && item.file > 0 && !loaded.exists(item.file) && gen.hasValue(gen.files[item.file])) {
				list.push(item.file);
				for (k in reach([item.file]).keys()) loaded.set(k, true);
			}
		}
		if (list.length == 0) return {load: "Promise.resolve()", pattern: ""};
		// Modules that already ran only provide bindings. The others are ordered so that no class runs before its super
		// class. Modules that would run too early move to the front until none are left.
		var ran = list.filter(i -> before.exists(i));
		var fresh = list.filter(i -> !before.exists(i));
		var fixes:Array<Int> = [];
		for (round in 0...20) {
			var late = lateIn(fixes.concat(fresh.filter(i -> !fixes.contains(i))), before);
			var added = false;
			for (i in late) if (!fixes.contains(i)) {
				fixes.push(i);
				added = true;
			}
			if (!added) break;
		}
		fresh = fixes.concat(fresh.filter(i -> !fixes.contains(i)));
		var chain = fixes.length > 0;
		var reaches = [for (i in fresh) i => reach([i])];
		for (a in fresh) for (b in fresh) if (a != b && reaches[a].exists(b) && reaches[b].exists(a)) chain = true;
		var comma = "," + sp(" ");
		var arrow = sp(" ") + "=>" + sp(" ");
		// A module with no bindings is a hole. An aliased binding is `{ A: A$1 }`.
		function partsOf(l:Array<Int>):Array<String> return [for (i in l) {
			var n = names.get(i);
			if (n == null) "" else {
				var b = [for (s in n) {
					var a = caller.alias.get(s);
					a == null ? s.name : s.name + ":" + sp(" ") + a;
				}];
				b.sort(Reflect.compare);
				"{" + sp(" ") + b.join(comma) + sp(" ") + "}";
			}
		}];
		function pattern(parts:Array<String>):String {
			parts = parts.copy();
			while (parts.length > 0 && (parts[parts.length - 1] == "" || parts[parts.length - 1] == "[]")) parts.pop();
			return "[" + parts.join(comma) + "]";
		}
		inline function imp(i:Int) return "import(" + Printer.quote(ModuleWriter.rel(caller.path, gen.files[i].path)) + ")";
		if (!chain) {
			var all = ran.concat(fresh);
			return {load: "Promise.all([" + [for (i in all) imp(i)].join(comma) + "])", pattern: pattern(partsOf(all))};
		}
		// `import(a).then((m0) => import(b).then((m1) => [m0, m1]))`
		var ms = [for (k in 0...fresh.length) "m" + k];
		var seq = "[" + ms.join(comma) + "]" + (gen.typed ? " as const" : "");
		var k = fresh.length;
		while (k-- > 0) seq = imp(fresh[k]) + ".then((" + ms[k] + ")" + arrow + seq + ")";
		if (ran.length == 0) return {load: seq, pattern: pattern(partsOf(fresh))};
		return {
			load: "Promise.all([" + [for (i in ran) imp(i)].concat([seq]).join(comma) + "])",
			pattern: pattern(partsOf(ran).concat([pattern(partsOf(fresh))]))
		};
	}

	// Files that would define a class before its super class's file has run, if `order` were imported in sequence.
	function lateIn(order:Array<Int>, before:Map<Int, Bool>):Array<Int> {
		var done = [for (k => v in before) k => v];
		var fin = new Map<Int, Int>(), n = 0;
		var started = new Map<Int, Bool>();
		function visit(i:Int) {
			if (started.exists(i) || done.exists(i)) return;
			started.set(i, true);
			for (d in gen.files[i].deps) visit(d);
			done.set(i, true);
			fin.set(i, n++);
		}
		for (i in order) visit(i);
		var out = [];
		for (item in gen.items) if (fin.exists(item.file)) switch item.t {
			case TClassDecl(c = {clSuper: {cls: s}}) if (!hasClassFlag(c, CInterface)):
				var other = gen.byPath.get(dot(s.clPath));
				if (other == null || other.file == item.file || before.exists(other.file)) continue;
				var a = fin.get(other.file);
				if ((a == null || a > fin.get(item.file)) && !out.contains(item.file)) out.push(item.file);
			case _:
		}
		return out;
	}

	inline function sp(s:String):String return gen.tight ? "" : s;

	// Splits are keyed by name in the runtime's table, or by index when minified.
	function splitList():Array<OutFile> return [for (f in gen.files) if (gen.isSplit(f)) f];

	public function nameSplitKeys() {
		var l = splitList();
		for (i in 0...l.length) {
			var s = gen.splitKeys.get(l[i].chunk.name);
			if (s != null) s.name = gen.tight ? Std.string(i) : Printer.quote(l[i].chunk.name);
		}
	}

	// File names are stored without `.js`, which `load` adds.
	public function splitTable(file:OutFile->String):String {
		var l = splitList();
		inline function f(o:OutFile) return ex(EStr(StringTools.endsWith(file(o), ".js") ? file(o).substr(0, file(o).length - 3) : file(o)));
		return gen.printer(gen.files[0]).expr(gen.tight ? ex(EArray([for (o in l) f(o)])) : ex(EObject([for (o in l) ({key: key(o.chunk.name), value: f(o)} : Prop)])), 1);
	}
}
