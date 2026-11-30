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

// (modules) the files' order: the cycles of modules whose classes extend each other's broken up (a file of its own, a
// cycle's file), the order the files run in, and the files whose statics or classes would run before what they need
@:access(hxmc.es.Chunk)
class ModuleOrder {
	final chunk:Chunk;
	// (a file) 1 + the highest rank of the files of its classes' super classes
	final rank = new Map<Int, Int>();

	public function new(chunk:Chunk) {
		this.chunk = chunk;
	}

	// (modules) A class's module runs before the modules of the classes extending it, or they fail to define
	// theirs (`class B extends A` reads A). Modules extending each other's classes (`Left`'s LeftChild extends
	// `Right`'s Right, which extends Left) have no such order: such a class moves to a file of its own,
	// `<module>.<Class>.js`, which the code that uses it imports, until no such cycle is left. Of a cycle's classes,
	// a module's secondary class moves, else the one of the module with the most.
	public function breakCycles() {
		// the files a file's classes' super classes are in (but its own)
		function supers(i:Int):Array<{item:Item, to:Int}> {
			var r = [];
			for (item in chunk.files[i].items) switch item.t {
				case TClassDecl({clSuper: {cls: s}}):
					var other = chunk.byPath.get(Chunk.dot(s.clPath));
					if (other != null && other.file != i) r.push({item: item, to: other.file});
				case _:
			}
			return r;
		}
		// a cycle of files, by their super classes: its edges (the class, the file it extends one of), or null
		function cycle():Null<Array<{item:Item, to:Int}>> {
			// (stack: the files being visited; via[j]: the edge from stack[j] to stack[j + 1])
			var state = new Map<Int, Int>(), stack:Array<Int> = [], via:Array<{item:Item, to:Int}> = [];
			function dfs(i:Int):Null<Array<{item:Item, to:Int}>> {
				state.set(i, 1);
				stack.push(i);
				for (e in supers(i)) {
					var s = state.get(e.to);
					if (s == 1) {
						var r = via.slice(stack.indexOf(e.to));
						r.push(e);
						return r;
					}
					if (s == null) {
						via.push(e);
						var r = dfs(e.to);
						if (r != null) return r;
						via.pop();
					}
				}
				stack.pop();
				state.set(i, 2);
				return null;
			}
			for (f in chunk.files) if (!state.exists(f.id)) {
				var r = dfs(f.id);
				if (r != null) return r;
			}
			return null;
		}
		for (round in 0...chunk.items.length) {
			var c = cycle();
			if (c == null) return;
			// (a class that is not its module's own, in a file with others; else the file's with the most)
			var movable = c.filter(e -> chunk.files[e.item.file].items.length > 1);
			if (movable.length == 0) return;
			var pick = Lambda.find(movable, e -> !isModuleType(e.item));
			if (pick == null) {
				movable.sort((a, b) -> chunk.files[b.item.file].items.length - chunk.files[a.item.file].items.length);
				pick = movable[0];
			}
			var item = pick.item, from = chunk.files[item.file];
			from.items.remove(item);
			var f = new OutFile(chunk.files.length, null);
			f.path = Path.withoutExtension(from.path) + "." + tPath(item.t).name + chunk.ext;
			chunk.files.push(f);
			item.file = f.id;
			f.items.push(item);
			if (Gctx.rawDefined(chunk.com, "hxmc.js.order_report")) Sys.println("es-modules: " + item.path + " in a file of its own (" + f.path + "): its module and its super class's extend each other's classes");
		}
	}

	// (a module's own type: of its name)
	function isModuleType(item:Item):Bool return tPath(item.t).name == tInfos(item.t).mtModule.mPath.name;

	// (modules) a module's file of the entry's name but for case (`main.js`, `Main`'s `Main.js`): one file where file
	// names are case-insensitive, two where they are not; an error either way, at the module's type of its name, else
	// at `main`
	public function entryClash() {
		var entry = chunk.files[0].path.toLowerCase();
		for (f in chunk.files) if (f.id != 0 && f.path != null && f.path.toLowerCase() == entry) {
			var pos = core.Globals.nullPos;
			var own = Lambda.find(f.items, isModuleType);
			if (own != null) pos = tInfos(own.t).mtNamePos else {
				var m = chunk.com.main.mainPath == null ? null : chunk.byPath.get(Chunk.dot(chunk.com.main.mainPath));
				var main = m == null || m.cls == null ? null : m.cls.clStatics.get("main");
				if (main != null) pos = main.cfNamePos else if (chunk.com.main.mainExpr != null) pos = chunk.com.main.mainExpr.epos;
			}
			Error.abort("hxmc.js=es-modules: the output's name, " + chunk.files[0].path + ", is this module's file's (" + f.path
				+ ") but for case: name the output otherwise", pos);
		}
	}

	// 1 + the highest of the files of its classes' super classes (0: none): imported first, the more derived
	function rankOf(i:Int):Int {
		var r = rank.get(i);
		if (r != null) return r;
		rank.set(i, 0);
		var best = 0;
		for (item in chunk.files[i].items) switch item.t {
			case TClassDecl({clSuper: {cls: s}}):
				var other = chunk.byPath.get(Chunk.dot(s.clPath));
				if (other != null && other.file != i) best = Std.int(Math.max(best, rankOf(other.file) + 1));
			case _:
		}
		rank.set(i, best);
		return best;
	}

	function sortDeps(l:Array<Int>):Array<Int> {
		l.sort((a, b) -> rankOf(b) != rankOf(a) ? rankOf(b) - rankOf(a) : Reflect.compare(chunk.files[a].path ?? "", chunk.files[b].path ?? ""));
		return l;
	}

	function barrels(late:Array<Int>) {
		// (Tarjan: the strongly connected components of the imports)
		var index = new Map<Int, Int>(), low = new Map<Int, Int>(), onStack = new Map<Int, Bool>(), stack = [], n = 0;
		var sccs:Array<Array<Int>> = [];
		function strong(v:Int) {
			index.set(v, n);
			low.set(v, n);
			n++;
			stack.push(v);
			onStack.set(v, true);
			for (w in chunk.files[v].deps) {
				if (!index.exists(w)) {
					strong(w);
					low.set(v, Std.int(Math.min(low.get(v), low.get(w))));
				} else if (onStack.exists(w)) low.set(v, Std.int(Math.min(low.get(v), index.get(w))));
			}
			if (low.get(v) == index.get(v)) {
				var c = [];
				while (true) {
					var w = stack.pop();
					onStack.remove(w);
					c.push(w);
					if (w == v) break;
				}
				if (c.length > 1) sccs.push(c);
			}
		}
		for (f in chunk.files) if (f.id != 0 && !chunk.isSplit(f) && !index.exists(f.id)) strong(f.id);
		for (c in sccs) {
			var inCycle = [for (i in c) i => true];
			// (the depth of its classes' super classes in the cycle's files)
			var depth = new Map<Int, Int>();
			function depthOf(i:Int):Int {
				if (depth.exists(i)) return depth.get(i);
				depth.set(i, 0);
				var best = 0;
				for (item in chunk.files[i].items) switch item.t {
					case TClassDecl({clSuper: {cls: s}}):
						var other = chunk.byPath.get(Chunk.dot(s.clPath));
						if (other != null && other.file != i && inCycle.exists(other.file)) best = Std.int(Math.max(best, depthOf(other.file) + 1));
					case _:
				}
				depth.set(i, best);
				return best;
			}
			if (!Lambda.exists(c, i -> late.contains(i)) || !Lambda.exists(c, i -> depthOf(i) > 0)) continue;
			c.sort((a, b) -> depthOf(a) != depthOf(b) ? depthOf(a) - depthOf(b) : Reflect.compare(chunk.files[a].path, chunk.files[b].path));
			var b = new OutFile(chunk.files.length, null);
			b.path = "_cycle" + Lambda.count(chunk.barrelMembers) + chunk.ext;
			chunk.files.push(b);
			chunk.barrelMembers.set(b.id, c);
			for (i in c) chunk.barrelOf.set(i, b.id);
			b.deps = c.copy();
			if (Gctx.rawDefined(chunk.com, "hxmc.js.order_report"))
				Sys.println("es-modules: " + b.path + " orders a cycle of " + c.length + " files whose classes extend each other's (" + [for (i in c) chunk.files[i].path].join(", ") + ")");
		}
		for (f in chunk.files) if (!chunk.barrelMembers.exists(f.id)) f.deps = chunk.barrelDeps(f, f.deps);
	}

	// The order the files run in: each after what it imports, in the order of its imports, a split's once its
	// parents' have (ES modules). The entry imports first the modules of the classes whose super classes would
	// run after them, of what the generated code always uses, and the modules nothing imports (their `__init__`,
	// reflection), then what its own code uses.
	public function order() {
		chunk.flags();
		for (f in chunk.files) {
			var l = [];
			for (s => from in f.needs) if (from >= 0 && from != f.id && !l.contains(from) && chunk.hasValue(chunk.files[from])) l.push(from);
			f.deps = sortDeps(l);
		}
		function closure(roots:Array<Int>, seen:Map<Int, Bool>) {
			var stack = roots.copy();
			while (stack.length > 0) {
				var i = stack.pop();
				if (seen.exists(i)) continue;
				seen.set(i, true);
				for (d in chunk.files[i].deps) stack.push(d);
			}
		}
		var always = [];
		for (k in @:privateAccess Splits.ALWAYS_MAIN) {
			var item = chunk.byPath.get(k);
			if (item != null && chunk.hasValue(chunk.files[item.file]) && !always.contains(item.file)) always.push(item.file);
		}
		var reached = new Map<Int, Bool>();
		closure([0].concat(always), reached);
		var unreached = [];
		for (f in chunk.files) if (f.path != null && !reached.exists(f.id) && chunk.hasValue(f)) {
			var inMain = Lambda.exists(f.items, item -> !chunk.splits.hasSplits() || chunk.splits.info(item.t) == null || chunk.splits.info(item.t).chunk == chunk.splits.main);
			if (inMain) {
				unreached.push(f.id);
				closure([f.id], reached);
			}
		}
		// (a split's: the modules of its types nothing it imports loads)
		for (f in chunk.files) if (chunk.isSplit(f)) {
			var seen = new Map<Int, Bool>();
			closure([f.id], seen);
			for (t in f.chunk.types) {
				var item = chunk.byPath.get(Chunk.dot(tPath(t.t)));
				if (item != null && !seen.exists(item.file) && chunk.hasValue(chunk.files[item.file]) && !f.deps.contains(item.file)) f.deps.push(item.file);
			}
		}
		var own = chunk.files[0].deps;
		var fixes:Array<Int> = [];
		chunk.placement.reachAll();
		function fix() {
			fixes = [];
			for (round in 0...20) {
				var l = [];
				for (i in fixes.concat(always).concat(unreached).concat(own)) if (!l.contains(i) && i != 0) l.push(i);
				chunk.files[0].deps = chunk.barrelDeps(chunk.files[0], l);
				simulate();
				var late = lateFiles();
				for (i in lateStatics()) if (!late.contains(i)) late.push(i);
				var added = false;
				for (i in late) if (!fixes.contains(i)) {
					fixes.push(i);
					added = true;
				}
				if (!added) break;
			}
		}
		fix();
		// (where no order of the imports does: the cycles of those files import through a file of their own)
		var late = lateFiles();
		if (chunk.modules && late.length > 0) {
			barrels(late);
			fix();
		}
		for (i in lateFiles()) Sys.println("es-modules: " + chunk.files[i].path + " defines a class before its super class's module runs (a cycle)");
		if (Gctx.rawDefined(chunk.com, "hxmc.js.order_report"))
			Sys.println("es-modules: " + fixes.length + " modules run first (" + [for (i in fixes) chunk.files[i].path].join(", ") + ")");
	}

	// ES modules: a file runs after the files it imports, in their order (but for those already running)
	function simulate() {
		chunk.finished.clear();
		var n = 0;
		function run(root:Int, done:Map<Int, Bool>) {
			var started = new Map<Int, Bool>();
			function visit(i:Int) {
				if (started.exists(i) || done.exists(i)) return;
				started.set(i, true);
				for (d in chunk.files[i].deps) visit(d);
				done.set(i, true);
				chunk.finished.set(i, n++);
			}
			visit(root);
		}
		var doneMain = new Map<Int, Bool>();
		run(0, doneMain);
		var doneOf = new Map<Int, Map<Int, Bool>>();
		doneOf.set(chunk.splits.main.id, doneMain);
		var l = [for (f in chunk.files) if (chunk.isSplit(f)) f];
		l.sort((a, b) -> a.chunk.depth - b.chunk.depth);
		for (f in l) {
			var parent = f.chunk.parent;
			var above = parent == null || !doneOf.exists(parent.id) ? doneMain : doneOf.get(parent.id);
			var done = [for (k => v in above) k => v];
			run(f.id, done);
			doneOf.set(f.chunk.id, done);
		}
	}

	// the files of the classes whose super class's file has not run when theirs does
	function lateFiles():Array<Int> {
		var out = [];
		for (item in chunk.items) switch item.t {
			case TClassDecl(c = {clSuper: {cls: s}}) if (!hasClassFlag(c, CInterface)):
				var other = chunk.byPath.get(Chunk.dot(s.clPath));
				if (other == null || other.file == item.file) continue;
				var a = chunk.finished.get(other.file), b = chunk.finished.get(item.file);
				if (b != null && (a == null || a > b) && !out.contains(item.file)) out.push(item.file);
			case _:
		}
		return out;
	}

	// the files of the statics and `__init__`s that reach a class of a file that has not run when theirs does: imported
	// first by the entry, theirs run before (a cycle of what they reach, which no order has, makes them lazy: place)
	function lateStatics():Array<Int> {
		var out = [];
		for (item in chunk.items) {
			var b = chunk.finished.get(item.file);
			if (b == null || out.contains(item.file)) continue;
			var c = item.cls;
			var l = [for (f in item.statics) if (f.cfExpr != null && !f.cfExpr.eexpr.match(TFunction(_))) f.cfExpr];
			if (c != null && c.clInit != null && c.clInit.cfExpr != null) l.push(c.clInit.cfExpr);
			var late = false;
			for (e in l) if (!late) for (i in chunk.placement.reached.get(e).keys()) {
				var a = chunk.finished.get(chunk.items[i].file);
				if (chunk.items[i].file != item.file && a != null && a > b) {
					late = true;
					break;
				}
			}
			if (late) out.push(item.file);
		}
		return out;
	}
}
