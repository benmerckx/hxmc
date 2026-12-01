package hxmc.es;

import core.TType;
import core.TFunctions.*;
import core.Texpr;
import generators.Gctx;
import hxmc.es.Es.EsTools.*;
import hxmc.es.Generator;

// where the statics and `__init__`s go: in their class's body where what they reach is initialized before them, else
// after the file's classes, else lazy (a cycle of what they reach)
@:access(hxmc.es.Generator)
class StaticsPlacement {
	final gen:Generator;
	// types whose code a deferred `__init__` reaches: not initialized before it runs
	final tainted = new Map<Int, Bool>();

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
			var path = Generator.dot(tPath(t));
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
			owners.push(Generator.dot(c.clPath));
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
			if (gen.ts != null && inFn > 0) switch e.eexpr {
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

	// whether what e reaches is declared and initialized before `item` (or is item, but where code outside e reaches
	// it: a class's binding is the class once its body has run); another file's types are those of files loaded before
	// (main, a split's parents), all initialized
	function ready(item:Item, e:TExpr):Bool {
		var r = reached.get(e);
		for (i in r.keys()) {
			if (i == item.index) {
				if (r.get(i)) return false;
				continue;
			}
			var other = gen.items[i];
			// (modules: another file's, which runs before; bundled: a file loaded before)
			if (other.file != item.file) {
				if (gen.modules == null) continue;
				var a = gen.modules.finished.get(other.file), b = gen.modules.finished.get(item.file);
				if (a == null || b == null || a >= b) return false;
				continue;
			}
			if (i > item.index || tainted.exists(i)) return false;
			if (!other.initInBody) return false;
			for (f in other.statics) if (!other.inBody.get(f)) return false;
		}
		return true;
	}

	// (modules, the report) what keeps a static from its class's body: the classes it reaches that are not ready
	function waitsFor(item:Item, e:TExpr):String {
		var out = [];
		for (i in reached.get(e).keys()) if (i != item.index) {
			var other = gen.items[i];
			var a = gen.modules.finished.get(other.file), b = gen.modules.finished.get(item.file);
			if (other.file != item.file ? (a == null || b == null || a >= b) : (i > item.index || !other.initInBody || Lambda.exists(other.statics, f -> !other.inBody.get(f))))
				out.push(other.path + (other.file != item.file ? (a == null ? " (not run)" : " (runs after)") : (i > item.index ? " (declared after)" : " (not ready)")));
		}
		out.sort(Reflect.compare);
		return out.join(", ");
	}

	// (modules) whether what e reaches is initialized once item's file's classes are: another file's that has run, one of
	// its own file's whose statics are in its body, or after it at the end
	function readyAtEnd(item:Item, e:TExpr):Bool {
		for (i in reached.get(e).keys()) {
			if (i == item.index) continue;
			var other = gen.items[i];
			if (other.file != item.file) {
				var a = gen.modules.finished.get(other.file), b = gen.modules.finished.get(item.file);
				if (a == null || b == null || a >= b) return false;
				continue;
			}
			if (!other.initInBody) return false;
			for (f in other.statics) if (!other.inBody.get(f) && !(other.atEnd.exists(f) && i < item.index)) return false;
		}
		return true;
	}

	// what each `__init__` and static's value reaches (place asks again as it goes): computed once, in parallel
	public final reached = new haxe.ds.ObjectMap<TExpr, Map<Int, Bool>>();

	public function reachAll() {
		if (reached.iterator().hasNext()) return;
		var l:Array<TExpr> = [];
		for (item in gen.items) {
			var c = item.cls;
			if (c != null && c.clInit != null && c.clInit.cfExpr != null) l.push(c.clInit.cfExpr);
			for (f in item.statics) if (f.cfExpr != null && !f.cfExpr.eexpr.match(TFunction(_))) l.push(f.cfExpr);
		}
		var r:Array<Map<Int, Bool>> = [for (_ in l) null];
		gen.parallel([for (i in 0...l.length) i], i -> r[i] = reaches(l[i]));
		for (i in 0...l.length) reached.set(l[i], r[i]);
	}

	public function place() {
		reachAll();
		var changed = true;
		while (changed) {
			changed = false;
			for (item in gen.items) {
				var c = item.cls;
				var init = c == null ? null : (c.clInit == null ? null : c.clInit.cfExpr);
				// (untyped code: what it declares at the top level, as Genjs has it, so not in a block)
				item.initInBody = init == null || (!Generator.hasRaw(init) && ready(item, init));
				// (modules: one that cannot run as its module does runs in the entry, before the main code)
				if (gen.modules != null && init != null && !item.initInBody) item.initLate = !ready(item, init);
				// (bundled: the statics after one that waits, wait too, in their order; modules: each is lazy or not)
				var deferred = !item.initInBody && gen.modules == null;
				for (f in item.statics) {
					// (a function: runs nothing, in the class, as Genjs has it; one without a value: declared, before `__init__`)
					if (f.cfExpr == null || f.cfExpr.eexpr.match(TFunction(_))) {
						item.inBody.set(f, true);
						continue;
					}
					if (gen.modules != null) {
						item.inBody.set(f, ready(item, f.cfExpr));
						continue;
					}
					if (!deferred && !ready(item, f.cfExpr)) deferred = true;
					item.inBody.set(f, !deferred);
				}
			}
			if (gen.modules == null) 			for (item in gen.items) {
				var c = item.cls;
				var init = c == null ? null : (c.clInit == null ? null : c.clInit.cfExpr);
				if (init != null && !item.initInBody) for (i in reached.get(init).keys()) if (!tainted.exists(i)) {
					tainted.set(i, true);
					changed = true;
				}
			}
		}
		// (modules: a static that waits only for its file's classes (a class after its own) assigned after them, in order;
		// lazy otherwise)
		if (gen.modules != null) for (item in gen.items) for (f in item.statics) if (!item.inBody.get(f) && readyAtEnd(item, f.cfExpr))
			item.atEnd.set(f, true);
		// (modules: the `__init__`s that run in the entry, lowered as its code)
		if (gen.modules != null) for (item in gen.items) if (item.initLate) {
			gen.current = 0;
			var init = item.cls.clInit.cfExpr;
			gen.modules.lateInits.push(st(SComment(item.path + ".__init__")));
			for (s in Generator.initStatements(gen.lowerNow(lower -> {
				lower.prepare(init);
				lower.statements(init);
			}, true)))
				gen.modules.lateInits.push(s);
		}
		gen.current = 0;
		if (gen.options.orderReport) {
			for (item in gen.items) {
				if (!item.initInBody) Sys.println("es: " + item.path + ".__init__ after the types");
				for (f in item.statics) if (!item.inBody.get(f))
					Sys.println("es: " + item.path + "." + f.cfName + (gen.modules == null ? " after the types" : (item.atEnd.exists(f) ? " after its file's classes" : " lazy") + " (" + waitsFor(item, f.cfExpr) + ")"));
			}
		}
	}
}
