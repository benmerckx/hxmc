package hxmc.es;

import core.TType;
import haxe.io.Path;
import core.Globals;
import core.Globals.*;
import core.TFunctions.*;
import core.Error;
import generators.Gctx;
import hxmc.es.Splits;
import hxmc.es.Es;
import hxmc.es.Generator;

using StringTools;

// Orders the files of the modules output so that each class is defined after its super class, and statics run after
// what they need. ES runs a module after the modules it imports, so import order decides run order.
@:access(hxmc.es.Generator)
class ModuleOrder {
	final gen:ModuleWriter;
	final rank = new Map<Int, Int>();

	public function new(gen:ModuleWriter) {
		this.gen = gen;
	}

	// `class B extends A` reads A, so A's module must run first. If two modules extend each other's classes (`Left`'s
	// LeftChild extends `Right`'s Right, which extends Left), no order works. Then one class moves to a file of its own,
	// `<module>.<Class>.js`. We prefer a secondary class, otherwise one from the module with the most types. Repeat
	// until no cycle is left.
	public function breakCycles() {
		function supers(i:Int):Array<{item:Item, to:Int}> {
			var r = [];
			for (item in gen.files[i].items) switch item.t {
				case TClassDecl({clSuper: {cls: s}}):
					var other = gen.byPath.get(dot(s.clPath));
					if (other != null && other.file != i) r.push({item: item, to: other.file});
				case _:
			}
			return r;
		}
		// Returns the edges of a cycle of super classes, or null.
		function cycle():Null<Array<{item:Item, to:Int}>> {
			// via[j] is the edge from stack[j] to stack[j + 1].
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
			for (f in gen.files) if (!state.exists(f.id)) {
				var r = dfs(f.id);
				if (r != null) return r;
			}
			return null;
		}
		for (round in 0...gen.items.length) {
			var c = cycle();
			if (c == null) return;
			var movable = c.filter(e -> gen.files[e.item.file].items.length > 1);
			if (movable.length == 0) return;
			var pick = Lambda.find(movable, e -> !isModuleType(e.item));
			if (pick == null) {
				movable.sort((a, b) -> gen.files[b.item.file].items.length - gen.files[a.item.file].items.length);
				pick = movable[0];
			}
			var item = pick.item, from = gen.files[item.file];
			from.items.remove(item);
			var f = new OutFile(gen.files.length, null);
			f.path = Path.withoutExtension(from.path) + "." + tPath(item.t).name + gen.ext;
			gen.files.push(f);
			item.file = f.id;
			f.items.push(item);
			if (gen.options.orderReport) Sys.println("es-modules: " + item.path + " in a file of its own (" + f.path + "): its module and its super class's extend each other's classes");
		}
	}

	// The type named after its module.
	function isModuleType(item:Item):Bool return tPath(item.t).name == tInfos(item.t).mtModule.mPath.name;

	// A module file whose name differs from the entry's only by case (`main.js` and `Main.js`) would overwrite it on a
	// case-insensitive file system. It is an error on every file system, not only where they would collide.
	public function entryClash() {
		var entry = gen.files[0].path.toLowerCase();
		for (f in gen.files) if (f.id != 0 && f.path != null && f.path.toLowerCase() == entry) {
			var pos = core.Globals.nullPos;
			var own = Lambda.find(f.items, isModuleType);
			if (own != null) pos = tInfos(own.t).mtNamePos else {
				var m = gen.com.main.mainPath == null ? null : gen.byPath.get(dot(gen.com.main.mainPath));
				var main = m == null || m.cls == null ? null : m.cls.clStatics.get("main");
				if (main != null) pos = main.cfNamePos else if (gen.com.main.mainExpr != null) pos = gen.com.main.mainExpr.epos;
			}
			Error.abort("js.mode=modules: the output's name, " + gen.files[0].path + ", is this module's file's (" + f.path
				+ ") but for case: name the output otherwise", pos);
		}
	}

	// One more than the highest rank of its super classes' files. Higher ranks are imported first.
	function rankOf(i:Int):Int {
		var r = rank.get(i);
		if (r != null) return r;
		rank.set(i, 0);
		var best = 0;
		for (item in gen.files[i].items) switch item.t {
			case TClassDecl({clSuper: {cls: s}}):
				var other = gen.byPath.get(dot(s.clPath));
				if (other != null && other.file != i) best = Std.int(Math.max(best, rankOf(other.file) + 1));
			case _:
		}
		rank.set(i, best);
		return best;
	}

	function sortDeps(l:Array<Int>):Array<Int> {
		l.sort((a, b) -> rankOf(b) != rankOf(a) ? rankOf(b) - rankOf(a) : Reflect.compare(gen.files[a].path ?? "", gen.files[b].path ?? ""));
		return l;
	}

	function barrels(late:Array<Int>) {
		// Tarjan's strongly connected components of the imports.
		var index = new Map<Int, Int>(), low = new Map<Int, Int>(), onStack = new Map<Int, Bool>(), stack = [], n = 0;
		var sccs:Array<Array<Int>> = [];
		function strong(v:Int) {
			index.set(v, n);
			low.set(v, n);
			n++;
			stack.push(v);
			onStack.set(v, true);
			for (w in gen.files[v].deps) {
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
		for (f in gen.files) if (f.id != 0 && !gen.isSplit(f) && !index.exists(f.id)) strong(f.id);
		for (c in sccs) {
			var inCycle = [for (i in c) i => true];
			var depth = new Map<Int, Int>();
			function depthOf(i:Int):Int {
				if (depth.exists(i)) return depth.get(i);
				depth.set(i, 0);
				var best = 0;
				for (item in gen.files[i].items) switch item.t {
					case TClassDecl({clSuper: {cls: s}}):
						var other = gen.byPath.get(dot(s.clPath));
						if (other != null && other.file != i && inCycle.exists(other.file)) best = Std.int(Math.max(best, depthOf(other.file) + 1));
					case _:
				}
				depth.set(i, best);
				return best;
			}
			if (!Lambda.exists(c, i -> late.contains(i)) || !Lambda.exists(c, i -> depthOf(i) > 0)) continue;
			c.sort((a, b) -> depthOf(a) != depthOf(b) ? depthOf(a) - depthOf(b) : Reflect.compare(gen.files[a].path, gen.files[b].path));
			var b = new OutFile(gen.files.length, null);
			b.path = "_cycle" + Lambda.count(gen.barrelMembers) + gen.ext;
			gen.files.push(b);
			gen.barrelMembers.set(b.id, c);
			for (i in c) gen.barrelOf.set(i, b.id);
			b.deps = c.copy();
			if (gen.options.orderReport)
				Sys.println("es-modules: " + b.path + " orders a cycle of " + c.length + " files whose classes extend each other's (" + [for (i in c) gen.files[i].path].join(", ") + ")");
		}
		for (f in gen.files) if (!gen.barrelMembers.exists(f.id)) f.deps = gen.barrelDeps(f, f.deps);
	}

	// The entry imports, in this order: modules that would otherwise run too early, modules the generated code always
	// uses, modules nothing imports (for their `__init__` or for reflection), and then what its own code uses.
	public function order() {
		gen.flags();
		for (f in gen.files) {
			var l = [];
			for (s => from in f.needs) if (from >= 0 && from != f.id && !l.contains(from) && gen.hasValue(gen.files[from])) l.push(from);
			f.deps = sortDeps(l);
		}
		function closure(roots:Array<Int>, seen:Map<Int, Bool>) {
			var stack = roots.copy();
			while (stack.length > 0) {
				var i = stack.pop();
				if (seen.exists(i)) continue;
				seen.set(i, true);
				for (d in gen.files[i].deps) stack.push(d);
			}
		}
		var always = [];
		for (k in @:privateAccess Splits.ALWAYS_MAIN) {
			var item = gen.byPath.get(k);
			if (item != null && gen.hasValue(gen.files[item.file]) && !always.contains(item.file)) always.push(item.file);
		}
		var reached = new Map<Int, Bool>();
		closure([0].concat(always), reached);
		var unreached = [];
		for (f in gen.files) if (f.path != null && !reached.exists(f.id) && gen.hasValue(f)) {
			var inMain = Lambda.exists(f.items, item -> !gen.splits.hasSplits() || gen.splits.info(item.t) == null || gen.splits.info(item.t).chunk == gen.splits.main);
			if (inMain) {
				unreached.push(f.id);
				closure([f.id], reached);
			}
		}
		// A split must also load the modules of its own types, even if none of its imports does.
		for (f in gen.files) if (gen.isSplit(f)) {
			var seen = new Map<Int, Bool>();
			closure([f.id], seen);
			for (t in f.chunk.types) {
				var item = gen.byPath.get(dot(tPath(t.t)));
				if (item != null && !seen.exists(item.file) && gen.hasValue(gen.files[item.file]) && !f.deps.contains(item.file)) f.deps.push(item.file);
			}
		}
		var own = gen.files[0].deps;
		var fixes:Array<Int> = [];
		function fix() {
			fixes = [];
			for (round in 0...20) {
				var l = [];
				for (i in fixes.concat(always).concat(unreached).concat(own)) if (!l.contains(i) && i != 0) l.push(i);
				gen.files[0].deps = gen.barrelDeps(gen.files[0], l);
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
		// If no import order works, route those cycles through a barrel file.
		var late = lateFiles();
		if (late.length > 0) {
			barrels(late);
			fix();
		}
		for (i in lateFiles()) Sys.println("es-modules: " + gen.files[i].path + " defines a class before its super class's module runs (a cycle)");
		if (gen.options.orderReport)
			Sys.println("es-modules: " + fixes.length + " modules run first (" + [for (i in fixes) gen.files[i].path].join(", ") + ")");
	}

	// Simulates ES module evaluation: a file runs after its imports, in order, skipping files already started.
	function simulate() {
		gen.finished.clear();
		var n = 0;
		function run(root:Int, done:Map<Int, Bool>) {
			var started = new Map<Int, Bool>();
			function visit(i:Int) {
				if (started.exists(i) || done.exists(i)) return;
				started.set(i, true);
				for (d in gen.files[i].deps) visit(d);
				done.set(i, true);
				gen.finished.set(i, n++);
			}
			visit(root);
		}
		var doneMain = new Map<Int, Bool>();
		run(0, doneMain);
		var doneOf = new Map<Int, Map<Int, Bool>>();
		doneOf.set(gen.splits.main.id, doneMain);
		var l = [for (f in gen.files) if (gen.isSplit(f)) f];
		l.sort((a, b) -> a.chunk.depth - b.chunk.depth);
		for (f in l) {
			var parent = f.chunk.parent;
			var above = parent == null || !doneOf.exists(parent.id) ? doneMain : doneOf.get(parent.id);
			var done = [for (k => v in above) k => v];
			run(f.id, done);
			doneOf.set(f.chunk.id, done);
		}
	}

	// Files that define a class before its super class's file has run.
	function lateFiles():Array<Int> {
		var out = [];
		for (item in gen.items) switch item.t {
			case TClassDecl(c = {clSuper: {cls: s}}) if (!hasClassFlag(c, CInterface)):
				var other = gen.byPath.get(dot(s.clPath));
				if (other == null || other.file == item.file) continue;
				var a = gen.finished.get(other.file), b = gen.finished.get(item.file);
				if (b != null && (a == null || a > b) && !out.contains(item.file)) out.push(item.file);
			case _:
		}
		return out;
	}

	// Files whose statics or `__init__` use a class from a file that has not run yet. The entry imports these first.
	// When a cycle makes that impossible, StaticsPlacement makes the statics lazy.
	function lateStatics():Array<Int> {
		var out = [];
		for (item in gen.items) {
			var b = gen.finished.get(item.file);
			if (b == null || out.contains(item.file)) continue;
			var c = item.cls;
			var l = [for (f in item.statics) if (f.cfExpr != null && !f.cfExpr.eexpr.match(TFunction(_))) f.cfExpr];
			if (c != null && c.clInit != null && c.clInit.cfExpr != null) l.push(c.clInit.cfExpr);
			var late = false;
			for (e in l) if (!late) for (i in gen.placement.reached.get(e).keys()) {
				var a = gen.finished.get(gen.items[i].file);
				if (gen.items[i].file != item.file && a != null && a > b) {
					late = true;
					break;
				}
			}
			if (late) out.push(item.file);
		}
		return out;
	}
}
