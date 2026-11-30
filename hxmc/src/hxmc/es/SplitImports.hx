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
import hxmc.es.Es;
import hxmc.es.Es.EsTools.*;
import hxmc.es.Chunk;

using StringTools;

// the splits in the output (Splits decides what they hold): a split's call, as the file it is printed in loads it (modules:
// the modules its code needs, `import()`, and the bindings it takes of them), and the runtime's table of the splits' files
@:access(hxmc.es.Chunk)
class SplitImports {
	final chunk:Chunk;

	public function new(chunk:Chunk) {
		this.chunk = chunk;
	}

	// (modules) the file of a split's code, which is lowered where it is called: what it uses that file's needs, not the
	// caller's; what it uses of the runtime, the caller's, which imports it as it always does (replay)
	public function fileOfSplit(s:SplitPoint):Int return Lambda.find(chunk.files, x -> chunk.isSplit(x) && x.chunk == s.chunk).id;

	// the files files reach through what they import
	function reach(roots:Array<Int>):Map<Int, Bool> {
		var seen = new Map<Int, Bool>();
		var stack = roots.copy();
		while (stack.length > 0) {
			var i = stack.pop();
			if (seen.exists(i)) continue;
			seen.set(i, true);
			for (d in chunk.files[i].deps) stack.push(d);
		}
		return seen;
	}

	// (modules) a split's call, printed in file `from`: the modules its code needs (`import()`, of their paths as
	// the file has them) and the bindings of them its code uses, that file does not have (`[{ A, B }, , { C }]`); the
	// modules of the split's types nothing of those imports, for what they run. In order, one after the other, where two
	// are of a cycle (which one runs first decides which defines its classes first); at once otherwise
	public function splitImport(current:Int, id:Int):{load:String, pattern:String} {
		var f = chunk.files[id], caller = chunk.files[current];
		var names = new Map<Int, Array<Sym>>();
		for (s => from in f.needs) if (from > 0 && from != current && caller.needs.get(s) != from) {
			var l = names.get(from);
			if (l == null) names.set(from, l = []);
			l.push(s);
		}
		// (what has run when a split runs: what the entry imports, what the calling module does)
		var before = reach([0, current]);
		var list = [for (k in names.keys()) k];
		list.sort((a, b) -> a - b);
		var loaded = [for (k => v in before) k => v];
		for (k in reach(list).keys()) loaded.set(k, true);
		for (t in f.chunk.types) {
			var item = chunk.byPath.get(Chunk.dot(tPath(t.t)));
			if (item != null && item.file > 0 && !loaded.exists(item.file) && chunk.hasValue(chunk.files[item.file])) {
				list.push(item.file);
				for (k in reach([item.file]).keys()) loaded.set(k, true);
			}
		}
		if (list.length == 0) return {load: "Promise.resolve()", pattern: ""};
		// (those that have run: only their bindings, at once; the others in the order the entry's are in, first the modules
		// of the classes that would run before their super classes', until none does)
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
		// (one after the other where two are of a cycle, which one runs first deciding which defines its classes first)
		var chain = fixes.length > 0;
		var reaches = [for (i in fresh) i => reach([i])];
		for (a in fresh) for (b in fresh) if (a != b && reaches[a].exists(b) && reaches[b].exists(a)) chain = true;
		var comma = "," + sp(" ");
		var arrow = sp(" ") + "=>" + sp(" ");
		// (`[{ A, B }, , { C }]`: a module of none of them a hole; one the file names otherwise `{ A: A$1 }`)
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
		inline function imp(i:Int) return "import(" + Printer.quote(Chunk.rel(caller.path, chunk.files[i].path)) + ")";
		if (!chain) {
			var all = ran.concat(fresh);
			return {load: "Promise.all([" + [for (i in all) imp(i)].join(comma) + "])", pattern: pattern(partsOf(all))};
		}
		// (`import(a).then((m0) => import(b).then((m1) => [m0, m1]))`, beside those that have run)
		var ms = [for (k in 0...fresh.length) "m" + k];
		var seq = "[" + ms.join(comma) + "]" + (chunk.tsOut ? " as const" : "");
		var k = fresh.length;
		while (k-- > 0) seq = imp(fresh[k]) + ".then((" + ms[k] + ")" + arrow + seq + ")";
		if (ran.length == 0) return {load: seq, pattern: pattern(partsOf(fresh))};
		return {
			load: "Promise.all([" + [for (i in ran) imp(i)].concat([seq]).join(comma) + "])",
			pattern: pattern(partsOf(ran).concat([pattern(partsOf(fresh))]))
		};
	}

	// (modules) the files of the classes whose super class's file has not run when theirs does, importing order's one
	// after the other, where before's have run
	function lateIn(order:Array<Int>, before:Map<Int, Bool>):Array<Int> {
		var done = [for (k => v in before) k => v];
		var fin = new Map<Int, Int>(), n = 0;
		var started = new Map<Int, Bool>();
		function visit(i:Int) {
			if (started.exists(i) || done.exists(i)) return;
			started.set(i, true);
			for (d in chunk.files[i].deps) visit(d);
			done.set(i, true);
			fin.set(i, n++);
		}
		for (i in order) visit(i);
		var out = [];
		for (item in chunk.items) if (fin.exists(item.file)) switch item.t {
			case TClassDecl(c = {clSuper: {cls: s}}) if (!hasClassFlag(c, CInterface)):
				var other = chunk.byPath.get(Chunk.dot(s.clPath));
				if (other == null || other.file == item.file || before.exists(other.file)) continue;
				var a = fin.get(other.file);
				if ((a == null || a > fin.get(item.file)) && !out.contains(item.file)) out.push(item.file);
			case _:
		}
		return out;
	}

	inline function sp(s:String):String return chunk.tight ? "" : s;

	// the splits, in the order of the runtime's table; their keys in it: their names, their numbers (minified)
	function splitList():Array<OutFile> return [for (f in chunk.files) if (chunk.isSplit(f)) f];

	public function nameSplitKeys() {
		var l = splitList();
		for (i in 0...l.length) {
			var s = chunk.splitKeys.get(l[i].chunk.name);
			if (s != null) s.name = chunk.tight ? Std.string(i) : Printer.quote(l[i].chunk.name);
		}
	}

	// the runtime's table of the splits' files (without `.js`, which `load` adds): an object by name, an array (minified)
	public function splitTable(file:OutFile->String):String {
		var l = splitList();
		inline function f(o:OutFile) return ex(EStr(StringTools.endsWith(file(o), ".js") ? file(o).substr(0, file(o).length - 3) : file(o)));
		return chunk.printer(chunk.files[0]).expr(chunk.tight ? ex(EArray([for (o in l) f(o)])) : ex(EObject([for (o in l) ({key: Chunk.key(o.chunk.name), value: f(o)} : Prop)])), 1);
	}
}
