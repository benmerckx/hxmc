package hxmc.es;

import core.TType;
import core.TFunctions.*;
import core.Texpr;
import generators.Gctx;
import hxmc.es.Es;
import hxmc.es.Generator;

// where the statics and `__init__`s go: in their class's body where what they reach is initialized before them, else
// after the file's classes, else lazy (a cycle of what they reach). Bundled and modules place them differently
// (BundledPlacement, ModulePlacement)
@:access(hxmc.es.Generator)
abstract class StaticsPlacement {
	final gen:Generator;

	public function new(gen:Generator) {
		this.gen = gen;
	}

	// the types (indexes of items) e reaches as it runs: those it names, and through the code of the statics,
	// constructors and methods it calls (all the implementations of an instance's method); a function literal
	// only where it is called or passed on (it may run then); each true where another class's code reaches it
	public function reaches(e:TExpr):Map<Int, Bool> {
		var out = new Map<Int, Bool>(), seen = new Map<TClassField, Bool>();
		// (the classes whose code it walks: the code of a class's own fields names it as its body has it, another's
		// as the binding that is the class once its body has run)
		var owners:Array<String> = [];
		function need(t:ModuleType) {
			var path = dot(tPath(t));
			var i = gen.byPath.get(path);
			if (i != null) out.set(i.index, (owners.length > 0 && owners[owners.length - 1] != path) || out.get(i.index) == true);
		}
		var walk:(TExpr, Bool) -> Void = null;
		// (TypeScript: how deep in functions the walk is: Lower names an enum abstract's value by its object there only)
		var inFn = 0;
		function body(e:TExpr) {
			inFn++;
			walk(e, true);
			inFn--;
		}
		function field(cf:TClassField, c:TClass, instance = false) {
			if (seen.exists(cf)) return;
			seen.set(cf, true);
			owners.push(dot(c.clPath));
			switch cf.cfExpr {
				case null:
				case {eexpr: TFunction(f)}: body(f.tfExpr);
				// (an instance field's value: the constructor's code)
				case e if (instance): body(e);
				case e: walk(e, true);
			}
			owners.pop();
		}
		function ctor(c:TClass) {
			while (c != null) {
				need(TClassDecl(c));
				if (c.clConstructor != null) field(c.clConstructor, c);
				// (filters.ES6Ctors: the constructor's code in a method, which it calls untyped)
				var moved = Lambda.find(c.clFields, x -> x.cfName == "_hx_constructor");
				if (moved != null) field(moved, c);
				for (f in c.clFields) if (f.cfExpr != null && !f.cfKind.match(Method(_))) field(f, c, true);
				c = c.clSuper == null ? null : c.clSuper.cls;
			}
		}
		function method(c:TClass, name:String) {
			var up = c;
			while (up != null) {
				var f = Lambda.find(up.clFields, x -> x.cfName == name);
				if (f != null) {
					field(f, up);
					break;
				}
				up = up.clSuper == null ? null : up.clSuper.cls;
			}
			var stack = [c], visited = new Map<TClass, Bool>();
			while (stack.length > 0) {
				var k = stack.pop();
				if (visited.exists(k)) continue;
				visited.set(k, true);
				var f = Lambda.find(k.clFields, x -> x.cfName == name);
				if (f != null) field(f, k);
				var l = gen.kids.get(k);
				if (l != null) for (x in l) stack.push(x);
			}
		}
		walk = (e, runs) -> {
			// (a split's call: its code runs once its file is loaded, later)
			if (gen.splitCalls.exists(e)) return;
			// (TypeScript: an enum abstract's value, which Lower names by its abstract's object in a function's code: that
			// object's class)
			if (gen.typed && inFn > 0) switch e.eexpr {
				case TConst(TInt(_) | TFloat(_) | TString(_) | TBool(_)) | TCast({eexpr: TConst(TInt(_) | TFloat(_) | TString(_) | TBool(_))}, null):
					var a = Casts.enumOfValue(e.etype);
					if (a != null && a.aImpl != null) need(TClassDecl(a.aImpl));
				case _:
			}
			switch e.eexpr {
				case TFunction(f):
					if (runs) body(f.tfExpr);
					return;
				// (what runs, in parentheses: runs)
				case TParenthesis(x) | TMeta(_, x) | TCast(x, _):
					walk(x, runs);
					return;
				// (a local function: called where it is, most likely)
				case TVar(_, {eexpr: TFunction(f)}):
					body(f.tfExpr);
					return;
				case TCall(f, args):
					walk(f, true);
					for (a in args) walk(a, true);
					return;
				case TNew(c, _, args):
					ctor(c);
					for (a in args) walk(a, true);
					return;
				case TTypeExpr(t): need(t);
				case TField(_, FStatic(c, cf)):
					need(TClassDecl(c));
					field(cf, c);
				case TField(_, FInstance(c, _, cf)) | TField(_, FClosure({cls: c}, cf)):
					method(c, cf.cfName);
				case TField(_, FEnum(en, _)): need(TEnumDecl(en));
				case _:
			}
			Texpr.iter(x -> walk(x, false), e);
		};
		walk(e, false);
		return out;
	}

	// what each `__init__` and static's value reaches (place asks again as it goes): computed once, in parallel, before
	// the files are ordered (ModuleOrder asks too)
	public final reached = new haxe.ds.ObjectMap<TExpr, Map<Int, Bool>>();

	function reachAll() {
		var l:Array<TExpr> = [];
		for (item in gen.items) {
			var init = initOf(item);
			if (init != null) l.push(init);
			for (f in item.statics) if (valued(f)) l.push(f.cfExpr);
		}
		var r:Array<Map<Int, Bool>> = [for (_ in l) null];
		gen.parallel([for (i in 0...l.length) i], i -> r[i] = reaches(l[i]));
		for (i in 0...l.length) reached.set(l[i], r[i]);
	}

	// a class's `__init__`'s code, or null
	static function initOf(item:Item):Null<TExpr> {
		var c = item.cls;
		return c == null || c.clInit == null ? null : c.clInit.cfExpr;
	}

	// whether a static's value runs code as its class's body does (a function runs nothing, and stays in the class, as
	// Genjs has it; one without a value is declared, before `__init__`)
	static function valued(f:TClassField):Bool
		return f.cfExpr != null && !f.cfExpr.eexpr.match(TFunction(_));

	// whether the type of file `other` is initialized before code of file `item` runs
	abstract function runsBefore(other:Int, item:Int):Bool;

	// (bundled) whether a deferred `__init__` reaches the type of index i
	function tainted(i:Int):Bool
		return false;

	// whether what e reaches is declared and initialized before `item` (or is item, but where code outside e reaches
	// it: a class's binding is the class once its body has run)
	function ready(item:Item, e:TExpr):Bool {
		var r = reached.get(e);
		for (i in r.keys()) {
			if (i == item.index) {
				if (r.get(i)) return false;
				continue;
			}
			var other = gen.items[i];
			if (other.file != item.file) {
				if (!runsBefore(other.file, item.file)) return false;
				continue;
			}
			if (i > item.index || tainted(i)) return false;
			if (!other.initInBody) return false;
			for (f in other.statics) if (!other.inBody.get(f)) return false;
		}
		return true;
	}

	// sets each item's initInBody and inBody (and, modules, initLate, atEnd and lazy)
	public function place() {
		reachAll();
		decide();
		if (gen.options.orderReport) {
			for (item in gen.items) {
				if (!item.initInBody) Sys.println("es: " + item.path + ".__init__ after the types");
				for (f in item.statics) if (!item.inBody.get(f)) Sys.println("es: " + item.path + "." + f.cfName + whereNot(item, f));
			}
		}
	}

	abstract function decide():Void;

	// (the report) where a static not in its class's body goes, and why
	abstract function whereNot(item:Item, f:TClassField):String;
}

// bundled: the files are loaded in order (main, then a split's parents before it), each once the one before has run, so
// another file's types are initialized. In a class, the statics after one that waits, wait too, in their order
@:access(hxmc.es.Generator)
class BundledPlacement extends StaticsPlacement {
	// types whose code a deferred `__init__` reaches: not initialized before it runs
	final taintedBy = new Map<Int, Bool>();

	function runsBefore(other:Int, item:Int):Bool
		return true;

	override function tainted(i:Int):Bool
		return taintedBy.exists(i);

	function decide() {
		var changed = true;
		while (changed) {
			changed = false;
			for (item in gen.items) {
				var init = StaticsPlacement.initOf(item);
				// (untyped code: what it declares at the top level, as Genjs has it, so not in a block)
				item.initInBody = init == null || (!hasRaw(init) && ready(item, init));
				var deferred = !item.initInBody;
				for (f in item.statics) {
					if (!StaticsPlacement.valued(f)) {
						item.inBody.set(f, true);
						continue;
					}
					if (!deferred && !ready(item, f.cfExpr)) deferred = true;
					item.inBody.set(f, !deferred);
				}
			}
			for (item in gen.items) {
				var init = StaticsPlacement.initOf(item);
				if (init != null && !item.initInBody) for (i in reached.get(init).keys()) if (!taintedBy.exists(i)) {
					taintedBy.set(i, true);
					changed = true;
				}
			}
		}
	}

	function whereNot(item:Item, f:TClassField):String
		return " after the types";
}

// modules: a file's types are initialized where its module has run before (ModuleOrder simulates the order). Each static
// is in its class's body, else assigned after its file's classes where it waits only for them, else lazy; an `__init__`
// that cannot run as its module does runs in the entry, before the main code (ModuleWriter.lowerLateInits)
@:access(hxmc.es.Generator)
class ModulePlacement extends StaticsPlacement {
	final modules:ModuleWriter;

	public function new(modules:ModuleWriter) {
		super(modules);
		this.modules = modules;
	}

	function runsBefore(other:Int, item:Int):Bool
		return modules.runsBefore(other, item);

	function decide() {
		// (the files' order first: a file whose statics reach a file that would run after it, imported first; ModuleOrder)
		modules.order.order();
		for (item in gen.items) {
			var init = StaticsPlacement.initOf(item);
			// (untyped code: what it declares at the top level, as Genjs has it, so not in a block)
			item.initInBody = init == null || (!hasRaw(init) && ready(item, init));
			if (init != null && !item.initInBody) item.initLate = !ready(item, init);
			for (f in item.statics) item.inBody.set(f, !StaticsPlacement.valued(f) || ready(item, f.cfExpr));
		}
		// (a static that waits only for its file's classes (a class after its own): assigned after them, in order; lazy
		// otherwise)
		for (item in gen.items) for (f in item.statics) if (!item.inBody.get(f)) {
			if (readyAtEnd(item, f.cfExpr)) item.atEnd.set(f, true) else item.lazy.set(f, true);
		}
	}

	// whether what e reaches is initialized once item's file's classes are: another file's that has run, one of its own
	// file's whose statics are in its body, or after it at the end
	function readyAtEnd(item:Item, e:TExpr):Bool {
		for (i in reached.get(e).keys()) {
			if (i == item.index) continue;
			var other = gen.items[i];
			if (other.file != item.file) {
				if (!runsBefore(other.file, item.file)) return false;
				continue;
			}
			if (!other.initInBody) return false;
			for (f in other.statics) if (!other.inBody.get(f) && !(other.atEnd.exists(f) && i < item.index)) return false;
		}
		return true;
	}

	function whereNot(item:Item, f:TClassField):String
		return (item.atEnd.exists(f) ? " after its file's classes" : " lazy") + " (" + waitsFor(item, f.cfExpr) + ")";

	// what keeps a static from its class's body: the classes it reaches that are not ready
	function waitsFor(item:Item, e:TExpr):String {
		var out = [];
		for (i in reached.get(e).keys()) if (i != item.index) {
			var other = gen.items[i];
			if (other.file != item.file) {
				if (!runsBefore(other.file, item.file))
					out.push(other.path + (modules.finished.exists(other.file) ? " (runs after)" : " (not run)"));
			} else if (i > item.index) out.push(other.path + " (declared after)");
			else if (!other.initInBody || Lambda.exists(other.statics, f -> !other.inBody.get(f))) out.push(other.path + " (not ready)");
		}
		out.sort(Reflect.compare);
		return out.join(", ");
	}
}
