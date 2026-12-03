package hxmc.es;

import core.TType;
import core.TFunctions.*;
import core.Texpr;
import generators.Gctx;
import hxmc.es.Es;
import hxmc.es.Generator;

// Decides where each static initializer and `__init__` goes. It stays in the class body when everything it uses is
// already initialized. Otherwise it is moved later, or made lazy. Bundled and modules output differ in the details.
@:access(hxmc.es.Generator)
abstract class StaticsPlacement {
	final gen:Generator;

	public function new(gen:Generator) {
		this.gen = gen;
	}

	// Returns the items e may reach when it runs, following the statics, constructors and methods it calls. An instance
	// method call follows every override. A function literal counts only if it is called or passed on. The value is
	// true when the item is reached from another class's code.
	public function reaches(e:TExpr):Map<Int, Bool> {
		var out = new Map<Int, Bool>(), seen = new Map<TClassField, Bool>();
		// Inside its own body a class can refer to itself before it is fully set up. Code from another class needs the
		// finished class binding.
		var owners:Array<String> = [];
		function need(t:ModuleType) {
			var path = dot(tPath(t));
			var i = gen.byPath.get(path);
			if (i != null) out.set(i.index, (owners.length > 0 && owners[owners.length - 1] != path) || out.get(i.index) == true);
		}
		var walk:(TExpr, Bool) -> Void = null;
		// TypeScript: Lower refers to enum abstract values through their object, but only inside functions.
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
				// An instance field's initial value runs in the constructor.
				case e if (instance): body(e);
				case e: walk(e, true);
			}
			owners.pop();
		}
		function ctor(c:TClass) {
			while (c != null) {
				need(TClassDecl(c));
				if (c.clConstructor != null) field(c.clConstructor, c);
				// filters.ES6Ctors moves constructor code into this method and calls it untyped.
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
			// A split's code runs later, once its file is loaded.
			if (gen.splitCalls.exists(e)) return;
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
				case TParenthesis(x) | TMeta(_, x) | TCast(x, _):
					walk(x, runs);
					return;
				// A local function is most likely called nearby.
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

	// Computed once, in parallel, before ModuleOrder runs, since ModuleOrder needs it too.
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

	static function initOf(item:Item):Null<TExpr> {
		var c = item.cls;
		return c == null || c.clInit == null ? null : c.clInit.cfExpr;
	}

	// Function values run nothing and always stay in the class, as in Genjs.
	static function valued(f:TClassField):Bool
		return f.cfExpr != null && !f.cfExpr.eexpr.match(TFunction(_));

	abstract function runsBefore(other:Int, item:Int):Bool;

	// Bundled only: whether a deferred `__init__` reaches item i.
	function tainted(i:Int):Bool
		return false;

	// Whether everything e reaches is initialized before `item`. `item` itself is fine unless another class's code
	// reaches it, because the class binding only exists once its body has run.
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

	// For js.order_report.
	abstract function whereNot(item:Item, f:TClassField):String;
}

// Bundled files load one after another, so types from other files are always ready. Within a class, once one static
// is deferred, all later ones are too, to keep their order.
@:access(hxmc.es.Generator)
class BundledPlacement extends StaticsPlacement {
	// Types a deferred `__init__` reaches. They are not ready before it runs.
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
				// Untyped code must stay at the top level, as in Genjs, so its declarations stay global.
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

// For modules, another file is ready only if ModuleOrder's simulation runs it first. A static that is not ready goes
// after its file's classes if it only waits for them, and is lazy otherwise. An `__init__` that is not ready runs in
// the entry, before the main code.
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
		// The order must be known before `ready` can be asked.
		modules.order.order();
		for (item in gen.items) {
			var init = StaticsPlacement.initOf(item);
			// Untyped code must stay at the top level, as in Genjs, so its declarations stay global.
			item.initInBody = init == null || (!hasRaw(init) && ready(item, init));
			if (init != null && !item.initInBody) item.initLate = !ready(item, init);
			for (f in item.statics) item.inBody.set(f, !StaticsPlacement.valued(f) || ready(item, f.cfExpr));
		}
		for (item in gen.items) for (f in item.statics) if (!item.inBody.get(f)) {
			if (readyAtEnd(item, f.cfExpr)) item.atEnd.set(f, true) else item.lazy.set(f, true);
		}
	}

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
