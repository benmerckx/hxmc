package hxmc.es;

import haxe.ds.Vector;
import core.Globals;
import core.Globals.*;
import core.Ast;
import core.TType;
import core.TFunctions.*;
import core.TOther.ExtType;
import core.Meta;
import core.Error;
import core.Texpr;
import generators.Gctx;
import generators.Genjs;
import hxmc.es.Es;

using core.ds.VectorTools;

// What a lowering may ask of the program. Lowerings run in parallel, so answers are references (Ref) resolved when
// printing, and uses are recorded for Generator to replay in program order.
interface Resolve {
	function type(t:ModuleType, p:Pos):Ex;
	function typeByPath(pack:Array<String>, name:String, p:Pos):Ex;
	function moduleField(m:ModuleDef, f:TClassField, p:Pos):Ex;
	function rt(name:String):Ex;
	// the key of an enum value's index (`$hx.index`)
	function index():Ex;
	// an untyped name: a global, or one of Genjs's runtime names
	function ident(name:String):Ex;
	// untyped code with Genjs's runtime names replaced
	function rawText(code:String):String;
	function feature(f:String):Bool;
	// records a static field the code uses, so reflection data (Rtti) can be kept
	function refer(path:String):Void;
	// std externs are not declared in _externs.d.ts
	function stdExtern(c:TClass):Bool;
	function split(e:TExpr):Null<Splits.SplitPoint>;
	// a split's key in the runtime's table of files (a number when minified)
	function splitKey(name:String):Ex;
	// with js.mode=modules a split's code is lowered at its call site, as part of the split's own file
	function inSplit<R>(s:Splits.SplitPoint, f:Int->R):R;
	function splitsInline():Bool;
	// Marks the start of a field's code. Minified locals are named apart per field (FieldNames).
	function enterScope(e:TExpr):Void;
	function declare(s:Sym):Void;
	function ts():Bool;
	// an abstract's implementation object, for enum abstract values like `A.X`
	function abstractValue(a:TAbstract, p:Pos):Ex;
	// Uses that Properties needs to decide which properties can change.
	function accessorCall(a:TClassField, args:Int, discarded:Bool):Void;
	function accessorTaken(a:TClassField):Void;
	function dynamicName(n:String):Void;
	function stringConst(s:String):Void;
	// `by` is null for code outside any class body
	function storage(p:TClassField, by:Null<TClass>):Void;
	// a type whose fields reflection reads (FieldNames.READS)
	function reflected(t:T):Void;
}

// Lowers a typed expression to the JavaScript AST (Es). Decisions that depend only on the code are made here, such
// as arrows, `const`, statements used as values, and how enums are written.
class Lower {
	final com:Gctx;
	final r:Resolve;
	final locals = new Map<Int, Sym>();
	// locals assigned after their declaration (`let`)
	var assigned = new Map<Int, Bool>();
	// opaque abstract locals used with `x++` or `x |= y`, typed `any`
	final computed = new Map<Int, Bool>();
	// `_gthis` locals printed as `this`
	final thisAliases = new Map<Int, Bool>();
	var catchVars:Array<Ex> = [];
	// `cls` decides which protected fields the code may read in TypeScript
	final ts:Bool;
	public var cls:Null<TClass> = null;
	// `readonly` fields may be written directly in their own class's constructor
	public var ctorOf:Null<TClass> = null;
	var depth = 0;
	var retType:Null<T> = null;

	public function new(com:Gctx, r:Resolve) {
		this.com = com;
		this.r = r;
		this.ts = r.ts();
	}

	// An abstract's constructor is the static `new`, called as `A.new(...)`.
	public static function staticName(c:TClass, f:TClassField):String
		return c.clKind.match(KAbstractImpl(_)) && hasClassFieldFlag(f, CfAbstractConstructor) ? "new" : f.cfName;

	// ------------------------------------------------------------------ entry points

	// Runs on each field's code before lowering it, to find which locals are reassigned.
	public function prepare(e:TExpr) {
		r.enterScope(e);
		function walk(e:TExpr) {
			switch e.eexpr {
				case TBinop(OpAssign | OpAssignOp(_), {eexpr: TLocal(v)}, _) | TUnop(Increment | Decrement, _, {eexpr: TLocal(v)}):
					assigned.set(v.vId, true);
					// `(x as any)++` is not a valid target, so the local itself is typed `any`
					if (ts && !e.eexpr.match(TBinop(OpAssign, _, _)) && Casts.opaque(v.vType)) computed.set(v.vId, true);
				case _:
			}
			Texpr.iter(walk, e);
		}
		walk(e);
	}

	public function func(f:TFunc, canArrow:Bool, p:Pos, ?t:T, ?tparams:TypeParams):Fn {
		depth++;
		var r = funcIn(f, canArrow, p, t, tparams);
		depth--;
		return r;
	}

	function funcIn(f:TFunc, canArrow:Bool, p:Pos, ?t:T, ?tparams:TypeParams):Fn {
		var arrow = canArrow && !hasOwnThis(f);
		var params = [for (a in f.tfArgs) local(a.variable)];
		var n = f.tfArgs.length;
		var last = n > 0 ? f.tfArgs[n - 1] : null;
		var rest = last != null && last.defaultValue == null && ExtType.isRest(follow(last.variable.vType));
		// TypeScript allows no required argument after an optional one
		var optFrom:Null<Int> = null;
		var sig = t == null ? null : switch follow(t) {
			case TFun(s): s;
			case _: null;
		}
		for (i in 0...n) if (optFrom == null && !(rest && i == n - 1)
			&& (f.tfArgs[i].defaultValue != null || (sig != null && i < sig.args.length && sig.args[i].optional)))
			optFrom = i;
		var oldRet = retType;
		retType = f.tfType;
		var body:Array<St> = [];
		// `a ??= v`, because in Haxe a null argument also takes the default
		for (a in f.tfArgs) switch a.defaultValue {
			case null | {eexpr: TConst(TNull)}:
			// an enum abstract default is written by name (`A.X`)
			case d:
				var v = d.eexpr.match(TConst(_)) && Casts.enumOfValue(a.variable.vType) != null ? expr({eexpr: d.eexpr, etype: a.variable.vType, epos: d.epos}) : as(expr(d), d.etype, a.variable.vType);
				body.push(st(SExpr(ex(EAssign("??=", ex(EId(local(a.variable))), v)))));
		}
		var oldCatch = catchVars;
		catchVars = [];
		aliasThis(f.tfExpr);
		stmt(f.tfExpr, body);
		catchVars = oldCatch;
		retType = oldRet;
		return {
			params: params,
			rest: rest,
			body: body,
			arrow: arrow,
			ret: f.tfType,
			tparams: tparams,
			optFrom: optFrom,
			thisAny: canArrow && !arrow,
			pos: p
		};
	}

	public function statements(e:TExpr):Array<St> {
		var out = [];
		aliasThis(e);
		stmt(e, out);
		return out;
	}

	// ------------------------------------------------------------------ (TypeScript) narrowing

	// The indexes a local enum value may still have, following TypeScript's narrowing. A `dead` local is `never` to
	// TypeScript (the matcher repeated a test an outer one decided), so its index and arguments are read as `any`.
	var possible = new Map<Int, Array<Int>>();
	var dead = new Map<Int, Bool>();

	static function enumLocal(x:TExpr):Null<TVar> return switch Texpr.skip(x).eexpr {
		case TLocal(v) if (narrowable(x)): v;
		case _: null;
	}

	function isKnown(x:TExpr, k:Int):Bool {
		var v = enumLocal(x);
		if (v == null || dead.exists(v.vId)) return false;
		var p = possibleOf(v);
		return p.length == 1 && p[0] == k;
	}

	function isDead(x:TExpr):Bool {
		var v = enumLocal(x);
		return v != null && dead.exists(v.vId);
	}

	static function refined(v:TVar, t:T):Bool return switch [follow(v.vType), follow(t)] {
		case [TEnum(a, pa), TEnum(b, pb)]: a == b && pa.length > 0 && !core.TUnification.fastEq(v.vType, t);
		case _: false;
	}

	function possibleOf(v:TVar):Array<Int> {
		var p = possible.get(v.vId);
		if (p != null) return p;
		return switch follow(v.vType) {
			case TEnum(en, _): [for (n in en.eConstrs.names()) en.eConstrs.find(n).efIndex];
			case _: [];
		}
	}

	// `v[index] == k`
	function indexTest(c:TExpr):Null<{v:TVar, k:Int}> {
		if (!ts) return null;
		return switch Texpr.skip(c).eexpr {
			case TBinop(OpEq, a, b):
				switch [Texpr.skip(a).eexpr, Texpr.skip(b).eexpr] {
					case [TEnumIndex(x), TConst(TInt(k))] if (enumLocal(x) != null): {v: enumLocal(x), k: k};
					case _: null;
				}
			case _: null;
		}
	}

	// runs f with v narrowed to `set` (null or empty means dead), then restores the old state
	function knowing<R>(v:TVar, set:Null<Array<Int>>, f:Void->R):R {
		var id = v.vId;
		var oldP = possible.get(id), oldD = dead.exists(id);
		if (set == null || set.length == 0) dead.set(id, true) else possible.set(id, set);
		var r = f();
		if (oldP == null) possible.remove(id) else possible.set(id, oldP);
		if (oldD) dead.set(id, true) else dead.remove(id);
		return r;
	}

	// lowers a condition and its branches, each branch knowing what the test established
	function narrowing<R>(c:TExpr, yes:Void->R, no:Null<Void->R>):{c:Ex, yes:R, no:Null<R>} {
		// TypeScript narrows a field compared with a constant inside the branch, just like a switch case
		var key = ts ? switch Texpr.skip(c).eexpr {
			case TBinop(OpEq, x, {eexpr: TConst(_)}) | TBinop(OpEq, {eexpr: TConst(_)}, x): fieldKey(x);
			case _: null;
		} : null;
		if (key != null && !decided.exists(key)) {
			var then = yes;
			yes = () -> {
				decided.set(key, true);
				var r = then();
				decided.remove(key);
				r;
			}
		}
		var t = indexTest(c);
		if (t == null || dead.exists(t.v.vId)) return {c: expr(c), yes: yes(), no: no == null ? null : no()};
		var set = possibleOf(t.v);
		// already decided: TypeScript would report no overlap, so the test reads the value as `any`
		if (!set.contains(t.k)) return {c: knowing(t.v, null, () -> expr(c)), yes: knowing(t.v, null, yes), no: no == null ? null : no()};
		return {
			c: expr(c),
			yes: knowing(t.v, [t.k], yes),
			no: no == null ? null : knowing(t.v, [for (i in set) if (i != t.k) i], no)
		};
	}

	// ------------------------------------------------------------------ locals

	public function local(v:TVar):Sym {
		var s = locals.get(v.vId);
		if (s == null) {
			s = new Sym(SLocal, RESERVED.exists(v.vName) || GLOBALS.exists(v.vName) || (ts && v.vName == "index") ? "$" + v.vName : v.vName);
			s.type = computed.exists(v.vId) ? TDynamic(null) : v.vType;
			locals.set(v.vId, s);
		}
		// on every use, because filters.ES6Ctors can share a local between two fields
		r.declare(s);
		return s;
	}

	// globals a local would hide from untyped code (Genjs's kwds2), so such locals are renamed
	static final GLOBALS = [
		for (s in [
			"Infinity", "NaN", "decodeURI", "decodeURIComponent", "encodeURI", "encodeURIComponent", "escape", "eval", "isFinite", "isNaN",
			"parseFloat", "parseInt", "undefined", "unescape", "JSON", "Number", "Object", "console", "window", "require", "globalThis"
		])
			s => true
	];

	public function localNames():Array<String> return [for (s in locals) s.name];

	// `var _gthis = this` becomes plain `this` when every use is inside arrows
	function aliasThis(e:TExpr) {
		var candidates = new Map<Int, Bool>();
		function find(e:TExpr) switch e.eexpr {
			case TBlock(el): for (x in el) find(x);
			case TVar(v, {eexpr: TConst(TThis)}) if (!assigned.exists(v.vId)): candidates.set(v.vId, true);
			case _:
		}
		find(e);
		if (!candidates.iterator().hasNext()) return;
		var bad = new Map<Int, Bool>();
		function walk(e:TExpr, ownThis:Bool) {
			// a split's initializer runs in its own file, so `this` there must be captured
			if (r.split(e) != null) {
				Texpr.iter(x -> walk(x, true), e);
				return;
			}
			switch e.eexpr {
				case TLocal(v) if (ownThis && candidates.exists(v.vId)):
					bad.set(v.vId, true);
				case TFunction(f):
					walk(f.tfExpr, ownThis || hasOwnThis(f));
					return;
				case _:
			}
			Texpr.iter(x -> walk(x, ownThis), e);
		}
		walk(e, false);
		for (k in candidates.keys()) if (!bad.exists(k)) thisAliases.set(k, true);
	}

	// ------------------------------------------------------------------ statements

	function block(e:TExpr):Array<St> {
		var out = [];
		stmt(e, out);
		return out;
	}

	public function stmt(e:TExpr, out:Array<St>):Void {
		var p = e.epos;
		inline function push(d:StDef) out.push(st(d, p));
		switch e.eexpr {
			case TBlock(el):
				var i = 0;
				while (i < el.length) {
					var n = loop(el, i, out);
					if (n == 0) {
						stmt(el[i], out);
						i++;
					} else i += n;
				}
			case TMeta(m = {exprs: [{expr: EConst(Int(i, _))}]}, e1) if ((m.meta : core.MetaList.StrictMeta) == LoopLabel):
				switch e1.eexpr {
					case TWhile(_):
						var inner = block(e1);
						push(SLabel("loop" + i, inner.length == 1 ? inner[0] : st(SBlock(inner), p)));
					case TBreak: push(SBreak("loop" + i));
					case TContinue: push(SContinue("loop" + i));
					case _: stmt(e1, out);
				}
			case TMeta(_, e1) | TParenthesis(e1) | TCast(e1, null):
				stmt(e1, out);
			case TVar(v, _) if (thisAliases.exists(v.vId)):
			case TVar(v, init) if (init != null && statementLike(init)):
				push(SVar(VLet, [{name: local(v), init: null}]));
				var target = mk(TLocal(v), v.vType, p);
				stmt(distribute(init, x -> mk(TBinop(OpAssign, target, x), v.vType, x.epos)), out);
			case TVar(v, init):
				var kind = init != null && !assigned.exists(v.vId) ? VConst : VLet;
				// a copy of a narrowed enum local is narrowed too
				var from = ts && init != null && narrowable(mk(TLocal(v), v.vType, p)) ? enumLocal(init) : null;
				if (from != null) {
					if (dead.exists(from.vId)) dead.set(v.vId, true);
					if (possible.exists(from.vId)) possible.set(v.vId, possible.get(from.vId));
				}
				// Use the source local's declared type, so an inlined abstract's `this` keeps the abstract type.
				var seen = init == null ? null : switch Texpr.skip(init).eexpr {
					case TLocal(w) if (ts): w.vType;
					case _: init.etype;
				}
				push(SVar(kind, [{name: local(v), init: init == null ? null : valueAs(init, v.vType, seen)}]));
			case TBinop(OpAssign, target, value) if (statementLike(value) && pureTarget(target)):
				stmt(distribute(value, x -> mk(TBinop(OpAssign, target, x), target.etype, x.epos)), out);
			case TReturn(v) if (v != null && statementLike(v)):
				stmt(distribute(v, x -> mk(TReturn(x), e.etype, x.epos)), out);
			case TReturn(v):
				push(SReturn(v == null ? null : retType == null ? expr(v) : as(expr(v), v.etype, retType)));
			case TThrow(v):
				push(SThrow(expr(v)));
			case TBreak:
				push(SBreak(null));
			case TContinue:
				push(SContinue(null));
			case TIf(c, a, b):
				var n = narrowing(c, () -> block(a), b == null ? null : () -> block(b));
				push(SIf(n.c, n.yes, n.no));
			case TWhile(c, body, NormalWhile):
				push(SWhile(expr(c), block(body)));
			case TWhile(c, body, DoWhile):
				push(SDoWhile(block(body), expr(c)));
			case TSwitch(sw):
				push(switchStatement(sw));
			case TTry(body, catches):
				if (catches.length != 1) Error.abort("Unhandled try/catch, please report", p);
				var c = catches[0];
				var b = block(body);
				var v = local(c.variable);
				catchVars.unshift(ex(EId(v)));
				var h = block(c.expr);
				catchVars.shift();
				push(STry(b, v, h));
			case TFunction(_):
				push(SExpr(expr(e)));
			case TConst(_) | TLocal(_) | TTypeExpr(_):
			case TObjectDecl(fields):
				for (f in fields) stmt(f.expr, out);
			case TCall({eexpr: TIdent("__feature__")}, el) if (el.length >= 2 && el[0].eexpr.match(TConst(TString(_)))):
				var f = switch el[0].eexpr {
					case TConst(TString(f)): f;
					case _: throw "assert";
				}
				if (r.feature(f)) stmt(el[1], out) else if (el.length > 2) stmt(el[2], out);
			case TCall({eexpr: TField(_, FStatic({clPath: {pack: ["js"], name: "Lib"}}, {cfName: "rethrow"}))}, []) if (catchVars.length > 0):
				push(SThrow(catchVars[0]));
			// an accessor call whose result is unused may become `o.x = v`
			case TCall(callee, args) if (accessorOf(callee) != null && r.split(e) == null):
				push(SExpr(call(e, callee, args, true)));
			case _:
				push(SExpr(expr(e)));
		}
	}

	static function uses(v:TVar, e:TExpr):Int {
		var n = 0;
		function walk(e:TExpr) {
			switch e.eexpr {
				case TLocal(x) if (x.vId == v.vId): n++;
				case TVar(x, _) if (x.vId == v.vId): n++;
				case _:
			}
			Texpr.iter(walk, e);
		}
		walk(e);
		return n;
	}

	static function usesIn(v:TVar, el:haxe.ds.Vector<TExpr>, from:Int):Int {
		var n = 0;
		for (i in from...el.length) n += uses(v, el[i]);
		return n;
	}

	static function namesLike(e:TExpr, x:TVar):Bool {
		var found = false;
		function walk(e:TExpr) {
			switch e.eexpr {
				case TLocal(v) if (v.vId != x.vId && v.vName == x.vName): found = true;
				case _:
			}
			if (!found) Texpr.iter(walk, e);
		}
		walk(e);
		return found;
	}

	static function generated(v:TVar):Bool return v.vKind.match(VGenerated) || StringTools.startsWith(v.vName, "_g");

	// Turns the filters' expansion of `for (x in array)` and `for (i in a...b)` back into `for (const x of a)` and
	// `for (let i = a; i < b; i++)`, when the counters have no other use. Returns how many statements it consumed.
	function loop(el:haxe.ds.Vector<TExpr>, i:Int, out:Array<St>):Int {
		var g = switch el[i].eexpr {
			case TVar(v, {eexpr: TConst(_) | TLocal(_)}) if (generated(v)): v;
			case TVar(v, _) if (generated(v)): v;
			case _: return 0;
		}
		// optional `_g1`, holding the array or the end bound
		var g1:Null<TVar> = null, g1Init:Null<TExpr> = null, j = i + 1;
		if (j < el.length) switch el[j].eexpr {
			case TVar(v, init) if (generated(v) && init != null):
				g1 = v;
				g1Init = init;
				j++;
			case _:
		}
		if (j >= el.length) return 0;
		var gInit = switch el[i].eexpr {
			case TVar(_, init): init;
			case _: null;
		}
		var rest = function(body:haxe.ds.Vector<TExpr>, from:Int):Array<St> {
			var b = [];
			for (k in from...body.length) stmt(body[k], b);
			return b;
		}
		inline function unusedAfter(v:TVar) return usesIn(v, el, j + 1) == 0;
		var loopExpr = switch el[j].eexpr {
			case TWhile(cond, body, flag): mk(TWhile(Texpr.skip(cond), body, flag), el[j].etype, el[j].epos);
			case _: return 0;
		}
		switch loopExpr.eexpr {
			// for (x in array)
			case TWhile({eexpr: TBinop(OpLt, {eexpr: TLocal(c)}, {eexpr: TField({eexpr: TLocal(a)}, FInstance({clPath: {pack: [], name: "Array"}}, _, {cfName: "length"}))})},
				{eexpr: TBlock(body)}, NormalWhile)
				if (c.vId == g.vId && gInit != null && gInit.eexpr.match(TConst(TInt(0))) && body.length >= 2):
				var x = switch body[0].eexpr {
					case TVar(x, {eexpr: TArray({eexpr: TLocal(a2)}, {eexpr: TLocal(c2)})}) if (a2.vId == a.vId && c2.vId == g.vId): x;
					case _: return 0;
				}
				if (!body[1].eexpr.match(TUnop(Increment, _, {eexpr: TLocal({vId: _ == g.vId => true})}))) return 0;
				var ownArray = g1 != null && g1.vId == a.vId;
				if (!ownArray && (g1 != null || assigned.exists(a.vId))) return 0;
				if (usesIn(g, body, 2) != 0 || usesIn(a, body, 2) != 0 && ownArray || !unusedAfter(g) || (ownArray && !unusedAfter(a))) return 0;
				// The iterated expression is inside the loop variable's scope, where a local of the same name is not yet initialized.
				if (namesLike(ownArray ? g1Init : mk(TLocal(a), a.vType, el[j].epos), x)) return 0;
				var of = ownArray ? expr(g1Init) : ex(EId(local(a)));
				out.push(st(SForOf(assigned.exists(x.vId) ? VLet : VConst, local(x), of, rest(body, 2)), el[j].epos));
				return j - i + 1;
			// for (i in a...b)
			case TWhile({eexpr: TBinop(OpLt, {eexpr: TLocal(c)}, end)}, {eexpr: TBlock(body)}, NormalWhile) if (c.vId == g.vId && body.length >= 1 && gInit != null):
				var x = switch body[0].eexpr {
					case TVar(x, {eexpr: TUnop(Increment, Postfix, {eexpr: TLocal(c2)})}) if (c2.vId == g.vId): x;
					case _: return 0;
				}
				if (assigned.exists(x.vId) || usesIn(g, body, 1) != 0 || !unusedAfter(g)) return 0;
				if (namesLike(gInit, x) || namesLike(end, x) || (g1Init != null && namesLike(g1Init, x))) return 0;
				var decls:Array<Decl> = [{name: local(x), init: expr(gInit)}];
				var test = switch end.eexpr {
					case TLocal(e) if (g1 != null && e.vId == g1.vId):
						if (usesIn(g1, body, 0) != 0 || !unusedAfter(g1)) return 0;
						// an end that cannot change is used directly, otherwise it is evaluated once as in Haxe
						switch g1Init.eexpr {
							case TConst(_): expr(g1Init);
							case TLocal(l) if (!assigned.exists(l.vId)): expr(g1Init);
							case _:
								decls.push({name: local(g1), init: expr(g1Init)});
								ex(EId(local(g1)));
						}
					case TConst(_) if (g1 == null): expr(end);
					case _: return 0;
				}
				out.push(st(SFor(st(SVar(VLet, decls)), ex(EBinary("<", ex(EId(local(x))), test)), ex(EUpdate("++", false, ex(EId(local(x))))), rest(body, 1)), el[j].epos));
				return j - i + 1;
			case _:
				return 0;
		}
	}

	// Fields an enclosing switch or test has decided. TypeScript reports a second test of one against a constant as
	// impossible, as in the matcher's `switch (a.length) { case 0: if (a.length == 3)`.
	final decided = new Map<String, Bool>();

	static function fieldKey(e:TExpr):Null<String> return switch Texpr.skip(e).eexpr {
		case TField(x, f): switch Texpr.skip(x).eexpr {
				case TLocal(v): v.vId + "." + fieldName(f);
				case TConst(TThis): "this." + fieldName(f);
				case _: null;
			}
		case _: null;
	}

	function decidedTest(a:TExpr, b:TExpr):Bool {
		function on(x:TExpr, c:TExpr) {
			var k = fieldKey(x);
			return k != null && decided.exists(k) && Texpr.skip(c).eexpr.match(TConst(_));
		}
		return on(a, b) || on(b, a);
	}

	function switchStatement(sw:TSwitch):StDef {
		// Each case narrows the local enum. If an outer test ruled a case out, it all reads as `any` instead.
		var v = switch Texpr.skip(sw.switchSubject).eexpr {
			case TEnumIndex(x) if (ts): enumLocal(x);
			case _: null;
		}
		var set = v == null || dead.exists(v.vId) ? null : possibleOf(v);
		function value(p:TExpr):Null<Int> return switch p.eexpr {
			case TConst(TInt(i)): i;
			case _: null;
		}
		for (c in sw.switchCases) for (p in c.casePatterns) if (set != null && !set.contains(value(p))) set = null;
		if (v != null && set == null && !dead.exists(v.vId)) return knowing(v, null, () -> switchStatement(sw));
		inline function knowingCase<R>(vals:Array<Int>, f:Void->R):R return v == null || dead.exists(v.vId) ? f() : knowing(v, vals, f);
		var on = expr(sw.switchSubject);
		// on an enum abstract, cases are written by name (`case A.X:`)
		var enumOf = ts ? Casts.enumCases(sw.switchSubject.etype) : null;
		if (enumOf != null && !Lambda.foreach(sw.switchCases.toArray(), c -> Lambda.foreach(c.casePatterns.toArray(), p -> Casts.enumName(enumOf, p) != null)))
			enumOf = null;
		function test(p:TExpr):Ex return if (p.eexpr.match(TConst(TNull))) ex(ENull) else if (enumOf != null)
			member(r.abstractValue(enumOf, p.epos), Casts.enumName(enumOf, p)) else expr(p);
		// other branded abstracts are compared with their literal cases as `any`
		if (ts && enumOf == null && Casts.literalCast(sw.switchSubject.etype) && !on.def.match(EAs(_))) on = ex(EAs(on));
		// A field an outer case decided may have changed since, say by a method call, but TypeScript still narrows it.
		var key = ts ? fieldKey(sw.switchSubject) : null;
		var wasDecided = key != null && decided.exists(key);
		if (wasDecided) on = any(on);
		var names:Null<Array<String>> = switch Texpr.skip(sw.switchSubject).eexpr {
			case TEnumIndex(x):
				switch follow(x.etype) {
					case TEnum(en, _):
						var a = [];
						for (n in en.eConstrs.names()) {
							var f = en.eConstrs.find(n);
							a[f.efIndex] = f.efName;
						}
						a;
					case _: null;
				}
			case _: null;
		}
		var cases:Array<Case> = [];
		for (c in sw.switchCases) {
			if (key != null) decided.set(key, true);
			var body = knowingCase([for (p in c.casePatterns) value(p)], () -> block(c.caseExpr));
			if (key != null && !wasDecided) decided.remove(key);
			if (!terminates(body)) body.push(st(SBreak(null)));
			var comments = names == null ? null : [
				for (p in c.casePatterns) switch p.eexpr {
					case TConst(TInt(i)) if (names[i] != null): names[i];
					case _: "?";
				}
			];
			cases.push({tests: [for (p in c.casePatterns) test(p)], body: scoped(body), comments: comments});
		}
		if (sw.switchDefault != null) {
			var rest = set == null ? null : [for (i in set) if (!Lambda.exists(sw.switchCases.toArray(), c -> Lambda.exists(c.casePatterns.toArray(), p -> value(p) == i))) i];
			cases.push({tests: null, body: scoped(knowingCase(rest, () -> block(sw.switchDefault)))});
		}
		return SSwitch(on, cases);
	}

	static function terminates(body:Array<St>):Bool {
		if (body.length == 0) return false;
		return switch body[body.length - 1].def {
			case SReturn(_) | SThrow(_) | SBreak(_) | SContinue(_): true;
			case SBlock(b): terminates(b);
			case SIf(_, a, b): b != null && terminates(a) && terminates(b);
			case _: false;
		}
	}

	// a case that declares something gets its own block
	static function scoped(body:Array<St>):Array<St> {
		for (s in body) if (s.def.match(SVar(_) | SClass(_) | SFunction(_))) return [st(SBlock(body))];
		return body;
	}

	// ------------------------------------------------------------------ values

	public static function statementLike(e:TExpr):Bool return switch e.eexpr {
		case TVar(_) | TWhile(_) | TThrow(_) | TSwitch(_) | TTry(_): true;
		case TBlock([e1]): statementLike(e1);
		case TBlock(el): el.length > 0;
		case TIf(_, a, b): b != null && (statementLike(a) || statementLike(b));
		case TMeta(_, e1) | TParenthesis(e1): statementLike(e1);
		case _: false;
	}

	// applies sink to the value at the end of every branch of e
	static function distribute(e:TExpr, sink:TExpr->TExpr):TExpr {
		inline function with(d:TExprDef) return mk(d, e.etype, e.epos);
		return switch e.eexpr {
			case TBlock(el) if (el.length > 0):
				var a = el.toArray();
				a[a.length - 1] = distribute(a[a.length - 1], sink);
				with(TBlock(Vector.fromArrayCopy(a)));
			case TIf(c, a, b) if (b != null): with(TIf(c, distribute(a, sink), distribute(b, sink)));
			case TSwitch(sw):
				with(TSwitch({
					switchSubject: sw.switchSubject,
					switchCases: sw.switchCases.map(c -> ({casePatterns: c.casePatterns, caseExpr: distribute(c.caseExpr, sink)} : TSwitchCase)),
					switchDefault: sw.switchDefault == null ? null : distribute(sw.switchDefault, sink),
					switchExhaustive: sw.switchExhaustive
				}));
			case TTry(b, catches): with(TTry(distribute(b, sink), catches.map(c -> {variable: c.variable, expr: distribute(c.expr, sink)})));
			case TMeta(m, e1): with(TMeta(m, distribute(e1, sink)));
			case TParenthesis(e1): distribute(e1, sink);
			case TVar(_) | TWhile(_) | TThrow(_) | TReturn(_) | TBreak | TContinue: e;
			case _: sink(e);
		}
	}

	// an assignment's target that can be written in each branch
	static function pureTarget(e:TExpr):Bool return switch e.eexpr {
		case TLocal(_) | TConst(TThis) | TTypeExpr(_): true;
		case TField(x, FInstance(_, _, _) | FStatic(_, _) | FAnon(_) | FDynamic(_)): pureTarget(x);
		case _: false;
	}

	// a statement where a value is expected: an arrow called in place, returning it
	function statementValue(e:TExpr):Ex {
		var body = [];
		var oldRet = retType;
		retType = e.etype;
		stmt(distribute(e, x -> mk(TReturn(x), x.etype, x.epos)), body);
		retType = oldRet;
		return ex(ECall(ex(EFn({params: [], rest: false, body: body, arrow: true, ret: e.etype}), e.epos), []), e.epos);
	}

	static function binop(op:Binop):String return switch op {
		case OpAdd: "+";
		case OpMult: "*";
		case OpDiv: "/";
		case OpSub: "-";
		case OpAssign: "=";
		case OpEq: "==";
		case OpNotEq: "!=";
		case OpGt: ">";
		case OpGte: ">=";
		case OpLt: "<";
		case OpLte: "<=";
		case OpAnd: "&";
		case OpOr: "|";
		case OpXor: "^";
		case OpBoolAnd: "&&";
		case OpBoolOr: "||";
		case OpShl: "<<";
		case OpShr: ">>";
		case OpUShr: ">>>";
		case OpMod: "%";
		case OpNullCoal: "??";
		case OpIn: "in";
		case OpAssignOp(op): binop(op) + "=";
		case OpInterval | OpArrow: throw "assert";
	}

	public static function member(o:Ex, name:String, ?p:Pos):Ex return validIdent(name) ? ex(EMember(o, name), p) : ex(EIndex(o, ex(EStr(name))), p);

	// the namespace FieldNames minifies the field's name in
	static function nsOf(f:TFieldAccess):Ns return switch f {
		case FInstance(c, _, _): NInstance(c);
		case FStatic(c, _): NStatic(c);
		case FClosure(c, _) if (c != null): NInstance(c.cls);
		case _: NGlobal;
	}

	public static function field(o:Ex, name:String, ns:Ns, ?p:Pos):Ex return validIdent(name) ? ex(EField(o, name, ns), p) : ex(EIndex(o, ex(EStr(name))), p);


	// records a read or write of a property's @:isVar storage for Properties
	function stored(f:TClassField, e:Ex):Ex {
		if (!f.cfKind.match(Var(_)) || !Properties.isProperty(f) || !isPhysicalField(f)) return e;
		r.storage(f, cls);
		return ex(EBacked(f, e), e.pos);
	}

	static function accessorOf(callee:TExpr):Null<TClassField> return switch callee.eexpr {
		case TField(_, FInstance(c, _, cf) | FStatic(c, cf)) if (!hasClassFlag(c, CExtern) && !hasClassFieldFlag(cf, CfExtern) && Properties.accessorNamed(cf)): cf;
		case _: null;
	}

	static function firstOptional(s:TSignature):Null<Int> {
		for (i in 0...s.args.length) if (s.args[i].optional) return i;
		return null;
	}

	// a local of enum type, which TypeScript narrows by tests on its index
	static function narrowable(x:TExpr):Bool return switch Texpr.skip(x).eexpr {
		case TLocal(v): switch follow(v.vType) {
				case TEnum(en, _): !hasEnumFlag(en, EnExtern);
				case _: false;
			}
		case _: false;
	}

	static function paramName(ef:TEnumField, i:Int):String return switch follow(ef.efType) {
		case TFun(s): s.args[i].name;
		case _: throw "assert";
	}

	// Genjs.isDynamicIterator: `.iterator()` on what may be an Array
	static function dynamicIterator(x:TExpr):Bool {
		function loop(t:T):Bool {
			return switch follow(t) {
				case TInst({clPath: {pack: [], name: "Array"}}, _) | TInst({clKind: KTypeParameter(_)}, _) | TAnon(_) | TDynamic(_) | TMono(_):
					true;
				case TAbstract(a, tl) if (!Meta.has(Meta.CoreType, a.aMeta)):
					loop(core.Abstract.getUnderlyingType(a, tl));
				case _: false;
			}
		}
		return loop(x.etype);
	}

	public function expr(e:TExpr):Ex {
		var p = e.epos;
		inline function mkx(d:ExDef) return ex(d, p);
		var s = r.split(e);
		if (s != null) return splitCall(s, p);
		if (statementLike(e)) return statementValue(e);
		return switch e.eexpr {
			// inlined enum abstract values by name (`A.X`), only in functions: module code may run before `A` exists
			case TConst(TInt(_) | TFloat(_) | TString(_) | TBool(_)) | TCast({eexpr: TConst(TInt(_) | TFloat(_) | TString(_) | TBool(_))}, null) if (ts && depth > 0 && enumNamed(e) != null):
				member(r.abstractValue(Casts.enumOfValue(e.etype), e.epos), enumNamed(e));
			// a literal typed as a branded abstract lacks the brand
			case TConst(TInt(_) | TFloat(_) | TString(_) | TBool(_)) | TObjectDecl(_) | TArrayDecl(_)
				| TBinop(OpAdd | OpSub | OpMult | OpDiv | OpMod | OpShl | OpShr | OpUShr | OpAnd | OpOr | OpXor, _, _) | TUnop(Neg | NegBits, _, _)
				if (ts && Casts.literalCast(e.etype)):
				any(expr({eexpr: e.eexpr, etype: tDynamic, epos: e.epos}));
			case TConst(TInt(i)): mkx(ENum(Std.string(i)));
			case TConst(TFloat(s)): mkx(ENum(s));
			case TConst(TString(s)):
				r.stringConst(s);
				mkx(EStr(s));
			case TConst(TBool(b)): mkx(EBool(b));
			case TConst(TNull): mkx(ENull);
			case TConst(TThis): mkx(EThis);
			case TConst(TSuper): mkx(ESuper);
			case TLocal(v) if (thisAliases.exists(v.vId)): mkx(EThis);
			// TypeScript does not refine a GADT value after a match
			case TLocal(v) if (ts && refined(v, e.etype)): any(mkx(EId(local(v))));
			// Haxe may type a local differently from its declaration, like an abstract's `this`
			case TLocal(v) if (ts && Casts.need(v.vType, e.etype)): any(mkx(EId(local(v))));
			case TLocal(v): mkx(EId(local(v)));
			case TArray(a, i): mkx(EIndex(arrayObject(a, i), expr(i)));
			case TBinop(OpAssign | OpAssignOp(_), a, b):
				mkx(EAssign(switch e.eexpr {
					case TBinop(op, _, _): binop(op);
					case _: throw "assert";
				}, target(a), assignedValue(a, b)));
			// the right side knows the result of the index test
			case TBinop(OpBoolAnd, a, b) if (indexTest(a) != null):
				var n = narrowing(a, () -> expr(b), null);
				mkx(EBinary("&&", n.c, n.yes));
			// TypeScript compares anything with null, so the typer's casts can go
			case TBinop(op = OpEq | OpNotEq, a, b) if (ts && (isNull(a) || isNull(b))):
				mkx(EBinary(binop(op), expr(uncast(a)), expr(uncast(b))));
			// TypeScript may have narrowed an enum value
			case TBinop(op = OpEq | OpNotEq, a, b) if (ts && (Casts.enumLike(a.etype) || Casts.enumLike(b.etype))):
				mkx(EBinary(binop(op), any(expr(a)), expr(b)));
			// TypeScript rejects comparisons with no overlap or with a fresh value, so both sides become `any`. `this`
			// against a subclass value is cast to its class, because TypeScript's `this` is a type parameter.
			case TBinop(op = OpEq | OpNotEq, a, b) if (ts):
				var x = thisOfSub(a, b) ? mkx(ECastTo(expr(a), a.etype)) : operand(a);
				var y = thisOfSub(b, a) ? mkx(ECastTo(expr(b), b.etype)) : operand(b);
				Casts.disjoint(a.etype, b.etype) || fresh(x) || fresh(y) || decidedTest(a, b) ? mkx(EBinary(binop(op), any(x), any(y))) : mkx(EBinary(binop(op), x, y));
			case TBinop(op = OpSub | OpMult | OpDiv | OpMod | OpShl | OpShr | OpUShr | OpAnd | OpOr | OpXor, a, b) if (ts):
				mkx(EBinary(binop(op), num(a), num(b)));
			case TBinop(op, a, b): mkx(EBinary(binop(op), native(a), native(b)));
			case TField(x, f) if (fieldName(f) == "iterator" && dynamicIterator(x) && !f.match(FStatic(_) | FEnum(_))):
				mkx(ECall(r.rt("iterator"), [expr(x)]));
			case TField(x, f) if (fieldName(f) == "keyValueIterator" && dynamicIterator(x) && !f.match(FStatic(_) | FEnum(_))):
				mkx(ECall(r.rt("keyValueIterator"), [expr(x)]));
			case TField(x, FInstance(_, _, f) | FStatic(_, f) | FAnon(f)) if (Meta.has(Meta.SelfCall, f.cfMeta)):
				expr(x);
			case TField(x, fa = FClosure(c, f)):
				if (c == null) r.dynamicName(f.cfName) else if (Properties.accessorNamed(f)) r.accessorTaken(f);
				if (Meta.has(Meta.SelfCall, f.cfMeta)) expr(x) else mkx(ECall(r.rt("bind"), [expr(x), mkx(EFieldName(f.cfName, nsOf(fa)))]));
			// statics of the unnamed class live at the top level, as in Genjs
			case TField(_, FStatic(c = {clPath: {pack: [], name: ""}}, f)):
				hasClassFlag(c, CExtern) ? r.ident(f.cfName) : r.moduleField(c.clModule, f, p);
			case TField(_, FStatic({clKind: KModuleFields(m)}, f)):
				r.moduleField(m, f, p);
			case TField(_, FStatic({clPath: {pack: [], name: "$hx"}}, f)):
				r.rt(f.cfName);
			case TField({eexpr: TTypeExpr(TClassDecl({clPath: {pack: [], name: "$hx"}}))}, FDynamic(name)):
				r.rt(name);
			case TField(_, FStatic(c, f)):
				r.refer(Genjs.dotPath(c.clPath) + "." + f.cfName);
				var o = r.type(TClassDecl(c), p);
				// a renamed std extern like `@:native("Error") V8Error` has members TypeScript's type lacks
				if (ts && r.stdExtern(c) && renamed(c)) o = any(o);
				var n = staticName(c, f);
				stored(f, ts && !hasClassFieldFlag(f, CfPublic) && !visible(c, f, null) && !o.def.match(EAs(_)) ? ex(EFriend(o, n), p) : field(o, n, NStatic(c), p));
			case TField(_, FEnum(en, ef)) if (ts && gadtCtor(en, ef) && !follow(ef.efType).match(TFun(_))):
				any(enumValue(en, ef, e.etype, p));
			case TField(_, FEnum(en, ef)):
				enumValue(en, ef, e.etype, p);
			// Genjs's index field, which haxe.Serializer reads untyped
			case TField(x, FDynamic("_hx_index")):
				mkx(EIndex(expr(x), r.index()));
			case TField(x, f):
				switch f {
					case FAnon(cf): r.dynamicName(cf.cfName);
					case FDynamic(n): r.dynamicName(n);
					case _:
				}
				var o = fieldObject(x, f);
				switch f {
					// a protected field that Haxe let the code read, as with `@:privateAccess`
					case FInstance(c, _, cf) if (ts && !o.def.match(EAs(_)) && !x.eexpr.match(TConst(TSuper)) && !hasClassFlag(c, CExtern)
						&& !hasClassFieldFlag(cf, CfPublic) && !visible(c, cf, switch follow(x.etype) {
							case TInst(r, _): r;
							case _: null;
						})):
						stored(cf, ex(EFriend(o, cf.cfName), p));
					case FInstance(_, _, cf): stored(cf, field(o, fieldName(f), nsOf(f), p));
					case _: field(o, fieldName(f), nsOf(f), p);
				}
			case TTypeExpr(t): r.type(t, p);
			// The next casts keep the type as `x as unknown as T`. This one is between an abstract and its underlying type.
			case TCast(x, null) if (ts && Casts.thisCast(x.etype, e.etype) && Casts.need(x.etype, e.etype) && !Casts.isDynamic(e.etype)):
				mkx(EReinterpret(expr(x), withoutNull(e.etype)));
			// from a Dynamic local, which TypeScript may have narrowed (say by `instanceof`), or an abstract over Dynamic
			case TCast(x, null) if (ts && ((Casts.isDynamic(x.etype) && Texpr.skip(x).eexpr.match(TLocal(_))) || Casts.overAny(x.etype))
				&& !Casts.isDynamic(e.etype) && !Casts.tsAny(e.etype) && !Casts.mentionsMonoOrParam(e.etype)):
				mkx(EReinterpret(expr(x), withoutNull(e.etype)));
			// related classes: `x as C`, but `this` needs `unknown` first since TypeScript's `this` is a type parameter
			case TCast(x, null) if (ts && Casts.relatedClasses(x.etype, e.etype) && Casts.need(x.etype, e.etype) && !Casts.mentionsMonoOrParam(e.etype)):
				Texpr.skip(x).eexpr.match(TConst(TThis)) ? mkx(EReinterpret(expr(x), withoutNull(e.etype))) : mkx(ECastTo(expr(x), withoutNull(e.etype)));
			case TCast(x, null) if (ts):
				(Casts.isDynamic(e.etype) && !Casts.isDynamic(x.etype)) || (Casts.isDynamic(x.etype) && !Casts.isDynamic(e.etype) && Texpr.skip(x).eexpr.match(TLocal(_))) ? any(expr(x)) : as(expr(x), x.etype, e.etype);
			case TParenthesis(x) | TMeta(_, x) | TCast(x, null): expr(x);
			case TObjectDecl(fields):
				mkx(EObject([
					for (f in fields)
						({key: validIdent(f.key.name) ? KField(f.key.name, NGlobal) : KString(f.key.name), value: expr(f.expr)} : Prop)
				]));
			// inside an abstract's code, Haxe lets elements differ from the array's type
			case TArrayDecl(el):
				var t = switch follow(e.etype) {
					case TInst({clPath: {pack: [], name: "Array"}}, [t]) if (ts): t;
					case _: null;
				}
				mkx(EArray([for (x in el) t == null ? expr(x) : as(expr(x), x.etype, t)]));
			// a std extern returning an array of Any or Dynamic may be `unknown[]` in TypeScript's lib (`Object.values`)
			case TCall(callee = {eexpr: TField(_, FStatic(c, _))}, args) if (ts && r.stdExtern(c) && mentionsAny(e.etype)): any(call(e, callee, args));
			case TCall(callee, args): call(e, callee, args);
			case TNew({clPath: {pack: [], name: "Array"}}, _, args) if (args.length == 0): mkx(EArray([]));
			// A Haxe String is a primitive. `new String(s)` would be an object that is not `===` to s.
			case TNew(c = {clPath: {pack: [], name: "String"}}, _, [a]): as(mkx(ECall(r.type(TClassDecl(c), p), [expr(a)])), TInst(c, haxe.ds.Vector.fromArrayCopy([])), e.etype);
			case TNew(c, _, args):
				var ctor = r.type(TClassDecl(c), p);
				// TypeScript may not infer a generic class's type arguments from the constructor arguments
				if (ts && !hasClassFlag(c, CExtern) && c.clParams.length > 0 && ctor.def.match(EId(_) | ERef(_))) switch e.eexpr {
					case TNew(_, params, _) if (params.length == c.clParams.length): ctor = ex(ETypeArgs(ctor, params.toArray()), p);
					case _:
				}
				// trailing `null`s are dropped as in callArgs
				var sig = !ts || c.clConstructor == null ? null : switch follow(applyParams(c.clParams, switch e.eexpr {
					case TNew(_, params, _): params;
					case _: throw "assert";
				}, c.clConstructor.cfType)) {
					case TFun(s): s;
					case _: null;
				}
				var a = trimDefaults([for (i in 0...args.length) {
					var v = expr(args[i]);
					sig != null && i < sig.args.length && !ExtType.isRest(follow(sig.args[i].type)) ? as(v, args[i].etype, sig.args[i].type) : v;
				}], args, hasClassFlag(c, CExtern) ? null : c.clConstructor);
				var made = if (c.clConstructor != null && Meta.has(Meta.SelfCall, c.clConstructor.cfMeta)) mkx(ECall(ctor, a)) else mkx(ENew(ctor, a));
				// Haxe may type the result differently, for example as an abstract made by @:forward.new
				switch e.eexpr {
					case TNew(_, params, _) if (ts && (ctor.def.match(ETypeArgs(_)) || follow(e.etype).match(TAbstract(_)))): as(made, TInst(c, params), e.etype);
					case _: made;
				}
			case TUnop(Spread, _, x): mkx(ESpread(native(x)));
			case TUnop(op = Increment | Decrement, flag, x): mkx(EUpdate(op == Increment ? "++" : "--", flag == Prefix, target(x)));
			case TUnop(Not, _, x): mkx(EUnary("!", native(x)));
			case TUnop(Neg, _, x): mkx(EUnary("-", native(x)));
			case TUnop(NegBits, _, x): mkx(EUnary("~", native(x)));
			case TFunction(f): mkx(EFn(func(f, true, p, e.etype)));
			case TIf(c, a, b):
				var n = narrowing(c, () -> as(expr(a), a.etype, e.etype), b == null ? null : () -> as(expr(b), b.etype, e.etype));
				mkx(ECond(n.c, n.yes, n.no == null ? mkx(ENull) : n.no));
			case TCast(x, t):
				r.refer("js.Boot.__cast");
				mkx(ECall(ts ? ex(EFriend(r.typeByPath(["js"], "Boot", p), "__cast"), p) : field(r.typeByPath(["js"], "Boot", p), "__cast", NStaticPath("js.Boot"), p), [expr(x), r.type(t, p)]));
			case TEnumIndex(x): mkx(EIndex(ts && isDead(x) ? any(expr(x)) : expr(x), r.index()));
			// direct access only when a test narrowed the local to this constructor
			case TEnumParameter(x, ef, i) if (!ts || isKnown(x, ef.efIndex)): field(expr(x), paramName(ef, i), NCtorParam(ef), p);
			case TEnumParameter(x, ef, i): field(any(expr(x)), paramName(ef, i), NCtorParam(ef), p);
			case TIdent(s): r.ident(s);
			case TReturn(_) | TBreak | TContinue: Error.abort("This expression cannot be compiled to Javascript", p);
			case TVar(_) | TBlock(_) | TWhile(_) | TSwitch(_) | TTry(_) | TThrow(_): statementValue(e);
		}
	}

	// the target of an assignment or `++`; an `iterator` field is written by name, not through the helper
	function target(e:TExpr):Ex {
		return switch e.eexpr {
			case TField(x, f = FInstance(_) | FAnon(_) | FDynamic(_)) if (Genjs.isIteratorFieldAccess(f)): field(expr(x), fieldName(f), nsOf(f), e.epos);
			// a `readonly` field written outside its own constructor
			case TField(x, fa = FInstance(_, _, cf) | FStatic(_, cf)) if (ts && Properties.readonlyVar(cf)
				&& !(fa.match(FInstance(_)) && depth == 1 && ctorOf != null && Lambda.has(ctorOf.clFields, cf) && Texpr.skip(x).eexpr.match(TConst(TThis)))):
				var o = switch fa {
					case FStatic(c, _): r.type(TClassDecl(c), e.epos);
					case _: expr(x);
				}
				field(ex(EAs(o), o.pos), cf.cfName, nsOf(fa), e.epos);
			case TParenthesis(x) | TMeta(_, x): target(x);
			case _: expr(e);
		}
	}

	// A split's call loads its file ($hx.load) and calls its initializer with the captures.
	function splitCall(s:Splits.SplitPoint, p:Pos):Ex {
		// js.mode=modules: the code is inlined here and closes over the captures
		if (r.splitsInline()) return r.inSplit(s, file -> ex(ESplit(file, func(s.fn, true, p)), p));
		var name = "split";
		for (v in s.captures) if (v.vName == name) name += "$";
		var param = new Sym(SLocal, name);
		param.type = TDynamic(null);
		var init = ex(ECall(ex(EIndex(ex(EId(param)), ex(ENum(Std.string(s.index))))), [for (v in s.captures) expr(mk(TLocal(v), v.vType, p))]), p);
		var load = ex(ECall(r.rt("load"), [r.splitKey(s.name)]), p);
		return ex(ECall(ex(EMember(load, "then")), [ex(EFn({params: [param], rest: false, arrow: true, body: [st(SReturn(init))]}))]), p);
	}

	// an enum constructor with arguments, used as a value, becomes an arrow that calls `new`
	function enumValue(en:TEnum, ef:TEnumField, t:T, p:Pos):Ex {
		var c = field(r.type(TEnumDecl(en), p), ef.efName, NEnumCtor(en), p);
		return switch [follow(ef.efType), follow(t)] {
			case [TFun(_), TFun(s)]:
				var ps = [for (a in s.args) {
					var v = new Sym(SLocal, RESERVED.exists(a.name) || a.name == "" ? "$" + a.name : a.name);
					if (ts) v.type = a.type;
					r.declare(v);
					v;
				}];
				ex(EFn({params: ps, rest: false, arrow: true, body: [st(SReturn(ex(ENew(c, [for (v in ps) ex(EId(v))]), p)))], optFrom: ts ? firstOptional(s) : null}), p);
			case _: c;
		}
	}

	function call(e:TExpr, callee:TExpr, args:Vector<TExpr>, discarded = false):Ex {
		var p = e.epos;
		inline function mkx(d:ExDef) return ex(d, p);
		inline function values() return [for (a in args) expr(a)];
		return switch [callee.eexpr, args] {
			case [TField(_, FStatic({clPath: {pack: ["js"], name: "Syntax"}}, {cfName: meth})), _]:
				syntax(e, meth, args, callee.epos);
			case [TField(_, FStatic({clPath: {pack: ["js"], name: "Lib"}}, {cfName: "rethrow"})), []]:
				if (catchVars.length == 0) Error.abort("js.Lib.rethrow can only be called inside a catch block", callee.epos);
				mkx(ECall(ex(EFn({params: [], rest: false, arrow: true, body: [st(SThrow(catchVars[0]))]})), []));
			case [TField(_, FStatic({clPath: {pack: ["js"], name: "Lib"}}, {cfName: "getOriginalException"})), []]:
				if (catchVars.length == 0) Error.abort("js.Lib.getOriginalException can only be called inside a catch block", callee.epos);
				catchVars[0];
			case [TIdent("__define_feature__"), [_, x]]:
				expr(x);
			case [TIdent("__feature__"), el] if (el.length >= 2 && el[0].eexpr.match(TConst(TString(_)))):
				var f = switch el[0].eexpr {
					case TConst(TString(f)): f;
					case _: throw "assert";
				}
				if (r.feature(f)) expr(el[1]) else if (el.length > 2) expr(el[2]) else mkx(EUndefined);
			case [TIdent("__resources__"), []]:
				var out = [];
				com.resources.iter((name, data) -> out.push(ex(EObject([
					{key: KName("name"), value: ex(EStr(name))},
					{key: KName("data"), value: ex(EStr(codegen.Codegen.bytesSerialize(data)))}
				]))));
				// Resource adds a `str` cache field later
				any(mkx(EArray(out)));
			case [TIdent("`trace"), [v, infos]]:
				if (r.feature("haxe.Log.trace")) mkx(ECall(field(r.typeByPath(["haxe"], "Log", p), "trace", NStaticPath("haxe.Log")), [expr(v), expr(infos)])) else {
					var at = switch infos.eexpr {
						case TObjectDecl(fields) if (fields.length >= 2 && fields[0].key.name == "fileName" && fields[1].key.name == "lineNumber"):
							switch [fields[0].expr.eexpr, fields[1].expr.eexpr] {
								case [TConst(TString(f)), TConst(TInt(l))]: f + ":" + l + ":";
								case _: null;
							}
						case _: null;
					}
					var log = member(ex(EId(new Sym(SGlobal, "console"))), "log");
					mkx(ECall(log, at == null ? [expr(v)] : [ex(EStr(at)), expr(v)]));
				}
			case [TField(x, f), []] if (fieldName(f) == "iterator" && dynamicIterator(x) && !f.match(FStatic(_) | FEnum(_))):
				mkx(ECall(r.rt("getIterator"), [expr(x)]));
			case [TField(x, f), []] if (fieldName(f) == "keyValueIterator" && dynamicIterator(x) && !f.match(FStatic(_) | FEnum(_))):
				mkx(ECall(r.rt("getKeyValueIterator"), [expr(x)]));
			case [TField(_, FEnum(en, ef)), _]:
				var n = mkx(ENew(field(r.type(TEnumDecl(en), p), ef.efName, NEnumCtor(en), p), values()));
				ts && gadtCtor(en, ef) ? any(n) : n;
			case _:
				var f = native(callee);
				if (ts) f = typeArgs(f, callee);
				// TypeScript rejects a spread argument to a function with fixed arguments
				if (ts && Lambda.exists(args.toArray(), a -> a.eexpr.match(TUnop(Spread, _, _))) && !f.def.match(ESuper)) f = any(f);
				switch callee.eexpr {
					case TField(_, FStatic(cl, cf) | FInstance(cl, _, cf)):
						var k = Genjs.dotPath(cl.clPath) + "." + cf.cfName;
						var l = Properties.reflects(k);
						if (l != null) for (i in l) if (i < args.length) r.reflected(Texpr.skip(args[i]).etype);
					case _:
				}
				var c = mkx(ECall(f, callArgs(callee, args)));
				var a = accessorOf(callee);
				if (a == null) c else {
					r.accessorCall(a, args.length, discarded);
					mkx(EAccessor(a, c, discarded));
				}
		}
	}

	// A call's arguments, without trailing `null`s passed to optional arguments of a known Haxe method. Haxe has no
	// `undefined`, so a missing argument and `null` mean the same.
	function callArgs(callee:TExpr, args:Vector<TExpr>):Array<Ex> {
		var sig = switch follow(callee.etype) {
			case TFun(s): s;
			case _: null;
		}
		// A generic enum constructor passed as a function needs `any`, since TypeScript would not infer its type
		// arguments. An abstract method's first argument is `this`, typed as the abstract (TsWriter.staticMethod).
		var self = switch callee.eexpr {
			case TField(_, FStatic({clKind: KAbstractImpl(a)}, cf)) if (ts && hasClassFieldFlag(cf, CfImpl) && !hasClassFieldFlag(cf, CfAbstractConstructor)
				&& Casts.branded(a)):
				TAbstract(a, Vector.fromArrayCopy([for (_ in a.aParams) tDynamic]));
			case _: null;
		}
		var out = [for (i in 0...args.length) {
			var v = expr(args[i]);
			if (!ts) v else if (i == 0 && self != null) as(v, args[i].etype, self) else if (genericCtor(args[i])) any(v) else if (sig != null && i < sig.args.length && !ExtType.isRest(follow(sig.args[i].type)))
				as(v, args[i].etype, sig.args[i].type) else v;
		}];
		var target = switch callee.eexpr {
			case TField(_, FStatic(c, cf)) if (!hasClassFlag(c, CExtern) && !hasClassFieldFlag(cf, CfExtern)): cf;
			case TField(_, FInstance(c, _, cf)) if (!hasClassFlag(c, CExtern) && !hasClassFlag(c, CInterface) && !hasClassFieldFlag(cf, CfExtern)): cf;
			case _: null;
		}
		return trimDefaults(out, args, target);
	}

	public static function trimDefaults(out:Array<Ex>, args:Vector<TExpr>, target:Null<TClassField>):Array<Ex> {
		// not for `dynamic` methods, which may be replaced by any function
		var params = switch target == null ? null : target.cfKind {
			case Method(MethNormal | MethInline): switch follow(target.cfType) {
					case TFun(s): s.args;
					case _: return out;
				}
			case _: return out;
		}
		var n = out.length;
		while (n > 0 && n <= params.length && params[n - 1].optional && Texpr.skip(args[n - 1]).eexpr.match(TConst(TNull)))
			n--;
		return n == out.length ? out : out.slice(0, n);
	}

	function syntax(e:TExpr, meth:String, args:Vector<TExpr>, pos:Pos):Ex {
		var p = e.epos;
		inline function mkx(d:ExDef) return ex(d, p);
		return switch [meth, args] {
			case ["construct", _] if (args.length >= 1):
				var a = [for (i in 1...args.length) expr(args[i])];
				switch args[0].eexpr {
					case TConst(TString(s)): mkx(ENew(r.ident(s), a));
					case _: mkx(ENew(expr(args[0]), a));
				}
			case ["instanceof", [o, t]]: mkx(EBinary("instanceof", o.eexpr.match(TConst(_)) ? any(expr(o)) : expr(o), expr(t)));
			case ["typeof", [o]]: mkx(EUnary("typeof", expr(o)));
			case ["strictEq", [a, b]]: mkx(EBinary("===", expr(a), expr(b)));
			case ["strictNeq", [a, b]]: mkx(EBinary("!==", expr(a), expr(b)));
			case ["delete", [o, f]]: mkx(EUnary("delete", ex(EIndex(expr(o), expr(f)), p)));
			case ["code", _] if (args.length >= 1):
				var codeStr = switch args[0].eexpr {
					case TConst(TString(s)): s;
					case _: Error.abort("The `code` argument for js.Syntax.code must be a string constant", args[0].epos);
				}
				var rest = args.slice(1);
				if (rest.length == 0 && codeStr == "this") return mkx(EThis);
				var parts:Array<RawPart> = [];
				function reveal(x:TExpr):TExpr return switch x.eexpr {
					case TCast(y, _) | TMeta(_, y): reveal(y);
					case _: x;
				}
				var vals:Array<TExpr> = [
					for (a in rest) switch reveal(a).eexpr {
						case TIf(_) | TBinop(_) | TUnop(_): ({eexpr: TParenthesis(a), etype: a.etype, epos: a.epos} : TExpr);
						case _: a;
					}
				];
				codegen.Codegen.interpolateCode(com.error, codeStr, vals, s -> parts.push(RText(r.rawText(s))), a -> {
					var v = expr(a);
					// parenthesized, since the operators around it in raw code are unknown
					parts.push(RValue(switch a.eexpr {
						case TParenthesis(_): ex(ERaw([RText("("), RValue(v), RText(")")]));
						case _: v;
					}));
				}, args[0].epos);
				mkx(ERaw(parts));
			case ["plainCode", [code]]:
				switch code.eexpr {
					case TConst(TString(s)): mkx(ERaw([RText(r.rawText(s.split("\r\n").join("\n")))]));
					case _: Error.abort("The `code` argument for js.Syntax.plainCode must be a string constant", code.epos);
				}
			case ["field", [o, f]]:
				switch Texpr.skip(f) {
					// the object may lack the field
					case {eexpr: TConst(TString(s))}:
						r.dynamicName(s);
						member(any(expr(o)), s, p);
					case _: mkx(EIndex(any(expr(o)), expr(f)));
				}
			case _:
				Error.abort('Unknown js.Syntax method `$meth` with ${args.length} arguments', pos);
		}
	}

	// ------------------------------------------------------------------ TypeScript casts (Casts)

	// An opaque abstract's value that JavaScript indexes, calls, iterates or reads a field of is cast (Casts.opaque).
	function native(e:TExpr):Ex {
		if (!ts || !Casts.opaque(e.etype)) return expr(e);
		// cast to the underlying type when there is one: `x as unknown as Array<T>`
		var u = Casts.underlying(e.etype);
		return Casts.isDynamic(u) ? any(expr(e)) : ex(EReinterpret(expr(e), withoutNull(u)), e.epos);
	}

	static function withoutNull(t:T):T return switch t {
		case TAbstract({aPath: {pack: [], name: "Null"}}, [x]): x;
		case t: t;
	}

	// casts x when TypeScript would not accept a `from` where a `to` is expected
	function as(x:Ex, from:T, to:T):Ex return ts && (Casts.need(from, to) || extraLiteral(x, to) || (literal(x) && Casts.literalCast(to))) ? any(x) : x;

	// literals and arithmetic, which TypeScript types on its own whatever Haxe says
	static function literal(x:Ex):Bool return switch x.def {
		case EObject(_) | EArray(_) | ENum(_) | EStr(_): true;
		case EBinary("-" | "*" | "/" | "%" | "<<" | ">>" | ">>>" | "&" | "|" | "^", _, _) | EUnary("-" | "~", _): true;
		case _: false;
	}

	static function mentionsAny(t:T):Bool return switch follow(t) {
		case TInst({clPath: {pack: [], name: "Array"}}, [p]): follow(p).match(TDynamic(_) | TAbstract({aPath: {pack: [], name: "Any"}}, _));
		case _: false;
	}

	// an extern whose @:native name differs from its own (the original path is kept in @:realPath)
	static function renamed(c:TClass):Bool {
		for (m in c.clMeta) switch m {
			case {meta: core.MetaList.StrictMeta.RealPath, exprs: [{expr: EConst(String(path, _))}]}: return path.split(".").pop() != c.clPath.name;
			case _:
		}
		return false;
	}

	// An operand of `==`. An abstract cast to its underlying type keeps that type (`x as unknown as T`), because two
	// different brands would have no overlap.
	function operand(e:TExpr):Ex return switch e.eexpr {
		case TCast(x, null) if (Casts.thisCast(x.etype, e.etype) && !Casts.isDynamic(e.etype)):
			ex(EReinterpret(expr(x), withoutNull(e.etype)), e.epos);
		case _: expr(e);
	}

	static function thisOfSub(t:TExpr, o:TExpr):Bool {
		if (!Texpr.skip(t).eexpr.match(TConst(TThis))) return false;
		return switch [follow(t.etype), follow(o.etype)] {
			case [TInst(c, _), TInst(s, _)]: s != c && extendsClass(s, c);
			case _: false;
		}
	}

	static function enumNamed(e:TExpr):Null<String> {
		var a = Casts.enumOfValue(e.etype);
		return a == null ? null : Casts.enumName(a, e);
	}

	static function isNull(e:TExpr):Bool return Texpr.skip(e).eexpr.match(TConst(TNull));

	static function uncast(e:TExpr):TExpr return switch e.eexpr {
		case TCast(x, null) | TParenthesis(x) | TMeta(_, x): uncast(x);
		case _: e;
	}

	// values TypeScript considers never `==` to another: new arrays, objects, functions, instances, and NaN
	static function fresh(x:Ex):Bool return switch x.def {
		case EArray(_) | EObject(_) | EFn(_) | ENew(_, _): true;
		case EId(s): s.name == "NaN";
		case ERef(RIdent("NaN")): true;
		case ERaw([RText("NaN")]): true;
		case EMember(_, "NaN"): true;
		case _: false;
	}

	// raw `$hx.` runtime references (Genjs names like `$hxClasses`) are already `any`
	function any(x:Ex):Ex return ts && !x.def.match(EAs(_) | ERaw([RText(StringTools.startsWith(_, "$hx.") => true)])) ? ex(EAs(x), x.pos) : x;

	// an object literal with a field the target structure lacks
	static function extraLiteral(x:Ex, to:T):Bool return switch [x.def, follow(to)] {
		case [_, TAbstract({aPath: {pack: [], name: "Null"}}, [p])]: extraLiteral(x, p);
		// TypeScript cannot know a literal matches a type parameter
		case [EObject(_), TInst({clKind: KTypeParameter(_)}, _)]: true;
		case [EObject(props), TAnon(a)] if (!a.aFields.isEmpty() && !a.aFields.exists("")):
			Lambda.exists(props, p -> switch p.key {
				case KName(n) | KString(n) | KField(n, _): !a.aFields.exists(n);
				case _: false;
			});
		case _: false;
	}

	// Untyped code may assign to a class itself, which TypeScript types as its constructor.
	function assignedValue(target:TExpr, value:TExpr):Ex {
		var v = expr(value);
		if (!ts) return v;
		return Texpr.skip(target).eexpr.match(TTypeExpr(_)) ? any(v) : valueAs(value, target.etype, null, v);
	}

	// e's value where `to` is expected. Untyped globals and their results are cast unless `to` is `any`, because
	// TypeScript has its own types for them (node's `setInterval` returns a `Timeout`, not an Int).
	function valueAs(e:TExpr, to:T, ?from:T, ?x:Ex):Ex {
		if (x == null) x = expr(e);
		if (from == null) from = e.etype;
		if (!ts) return x;
		var inner = Texpr.skip(e);
		return inner.eexpr.match(TIdent(_) | TCall({eexpr: TIdent(_)}, _)) && !Casts.tsAny(to) && !x.def.match(ERaw(_)) ? any(x) : as(x, from, to);
	}

	function num(e:TExpr):Ex return Casts.numeric(e.etype) ? expr(e) : any(expr(e));

	// the object of `a[i]`; a non-number key (untyped code) may be missing from its TypeScript type
	function arrayObject(a:TExpr, i:TExpr):Ex {
		var o = native(a);
		if (!ts) return o;
		var key = i;
		while (key.eexpr.match(TCast(_, null))) key = switch key.eexpr {
			case TCast(k, _): k;
			case _: key;
		}
		// with several casts in a row (inlined arguments), TypeScript sees the innermost type
		var inner = a;
		while (inner.eexpr.match(TCast(_, null) | TMeta(_, _) | TParenthesis(_))) inner = switch inner.eexpr {
			case TCast(y, _) | TMeta(_, y) | TParenthesis(y): y;
			case _: inner;
		}
		return !Casts.numeric(key.etype) && (!Casts.tsAny(inner.etype) || inner.eexpr.match(TIdent(_) | TTypeExpr(_))) ? any(o) : o;
	}

	// `moz`, `webkit`, `ms` or `o` before a capital (`webkitHidden`)
	static function vendorPrefixed(name:String):Bool {
		for (v in ["moz", "webkit", "ms", "o"]) if (StringTools.startsWith(name, v) && name.length > v.length) {
			var c = StringTools.fastCodeAt(name, v.length);
			if (c >= "A".code && c <= "Z".code) return true;
		}
		return false;
	}


	// the object of a field access, as `any` where TypeScript would not have the field Haxe reads
	function fieldObject(x:TExpr, f:TFieldAccess):Ex {
		// drop the typer's implicit cast to the underlying type (`@:forward`) where TypeScript accepts the abstract as is
		switch x.eexpr {
			case TCast(y, null) if (ts && Casts.implicitThis(y.etype, x.etype) && !Casts.need(y.etype, x.etype)): x = y;
			case _:
		}
		var o = native(x);
		if (!ts) return o;
		// with several casts in a row, TypeScript sees the innermost type unless the outer cast keeps its own
		var inner = x;
		while (inner.eexpr.match(TCast(_, null) | TMeta(_, _) | TParenthesis(_))) inner = switch inner.eexpr {
			case TCast(y, _) | TMeta(_, y) | TParenthesis(y): y;
			case _: inner;
		}
		if (inner != x && !o.def.match(EReinterpret(_, _) | ECastTo(_, _)) && ((Casts.isDynamic(x.etype) && !Casts.isDynamic(inner.etype)) || Casts.need(inner.etype, x.etype))) return any(o);
		// Untyped globals and untyped code (like `window`) are Dynamic in Haxe but have their own TypeScript types.
		if (inner.eexpr.match(TIdent(_))) return any(o);
		if (o.def.match(ERaw(_)) && f.match(FDynamic(_) | FAnon(_))) return any(o);
		// TypeScript types an array literal of enum values as a union of the listed ones
		switch [x.eexpr, follow(x.etype)] {
			case [TArrayDecl(_), TInst({clPath: {pack: [], name: "Array"}}, [t])] if (Casts.enumLike(t)): return any(o);
			case _:
		}
		return switch f {
			// TypeScript only knows a type parameter's constraint
			case FInstance(_, _, _) | FAnon(_) if (follow(x.etype).match(TInst({clKind: KTypeParameter(_)}, _))): any(o);
			// vendor-prefixed extern members are missing from TypeScript's lib
			case FInstance(c, _, cf) if (hasClassFlag(c, CExtern) && vendorPrefixed(cf.cfName)): any(o);
			case FDynamic(_) if (!Casts.tsAny(x.etype) && !x.eexpr.match(TConst(TSuper))): any(o);
			case _: o;
		}
	}

	// whether TypeScript lets code in `cls` read the protected field cf of c, on a value of class recv (null for statics)
	function visible(c:TClass, cf:TClassField, recv:Null<TClass>):Bool {
		if (cls == null || hasClassFlag(c, CInterface)) return cls != null;
		var d = c;
		while (d != null && !Lambda.has(d.clFields, cf) && !Lambda.has(d.clStatics, cf)) d = d.clSuper == null ? null : d.clSuper.cls;
		if (d == null) d = c;
		inline function sub(a:TClass, b:TClass):Bool {
			var x = a;
			while (x != null && x != b) x = x.clSuper == null ? null : x.clSuper.cls;
			return x != null;
		}
		return sub(cls, d) && (recv == null || sub(recv, cls));
	}

	// Adds explicit type arguments to a generic method call. A call on `any` cannot take them.
	function typeArgs(f:Ex, callee:TExpr):Ex {
		function anyOn(e:Ex):Bool return switch e.def {
			case EAs(_): true;
			case EAsType(o, _): anyOn(o);
			case EMember(o, _) | EField(o, _, _) | EIndex(o, _) | ECall(o, _) | ETypeArgs(o, _) | EFriend(o, _): anyOn(o);
			case EAccessor(_, c, _): anyOn(c);
			case EBacked(_, x): anyOn(x);
			case _: false;
		}
		if (anyOn(f)) return f;
		return switch callee.eexpr {
			case TField(o, FStatic(c, cf) | FInstance(c, _, cf)) if (paramsOf(c, cf).length > 0 && !hasClassFlag(c, CExtern)
				&& f.def.match(EMember(_) | EField(_) | EIndex(_) | EId(_) | ERef(_) | EFriend(_)) && (o.eexpr.match(TTypeExpr(_)) || follow(o.etype).match(TInst(_, _))) && typed(o)):
				var args = instantiation(paramsOf(c, cf), cf.cfType, callee.etype);
				args == null ? f : ex(ETypeArgs(f, args), f.pos);
			case _: f;
		}
	}

	static function typed(e:TExpr):Bool return switch e.eexpr {
		case TTypeExpr(_) | TConst(TThis | TSuper): true;
		// the declared return type matters too: a method returning an abstract may be `any`
		case TCall(f, _): typed(f) && !Casts.tsAny(e.etype) && !declaredAny(f);
		case TField(_, FInstance(c, _, _) | FStatic(c, _)) if (hasClassFlag(c, CExtern)): false;
		case TField(x, _) | TParenthesis(x) | TMeta(_, x): !Casts.tsAny(e.etype) && typed(x);
		case _: !Casts.tsAny(e.etype);
	}

	static function declaredAny(f:TExpr):Bool return switch Texpr.skip(f).eexpr {
		// a static returning a type parameter that is not its own (an abstract's) is out of scope, so `any`
		case TField(_, FStatic(c, cf)): switch follow(cf.cfType) {
				case TFun(s): Casts.tsAny(s.ret) || switch follow(s.ret) {
						case TInst({clKind: KTypeParameter(p)}, _): !Lambda.exists(paramsOf(c, cf), x -> x.ttpName == p.ttpName);
						case _: false;
					}
				case _: false;
			}
		case TField(_, FInstance(_, _, cf)): switch follow(cf.cfType) {
				case TFun(s): Casts.tsAny(s.ret);
				case _: false;
			}
		case _: false;
	}

	// methods of an abstract's implementation take the abstract's type parameters first (abstractThis)
	static function paramsOf(c:TClass, cf:TClassField):Array<TypedTypeParam> {
		var own = cf.cfParams.toArray();
		return switch c.clKind {
			case KAbstractImpl(a) if (a.aParams.length > 0):
				[for (p in a.aParams) if (!Lambda.exists(own, x -> x.ttpName == p.ttpName)) p].concat(own);
			case _: own;
		}
	}

	// type arguments for params, found by matching a field's declared type ft against its type t at the use
	static function instantiation(params:Array<TypedTypeParam>, ft:T, t:T):Null<Array<T>> {
		var found = new Map<String, T>();
		function walk(d:T, a:T, depth:Int) {
			if (depth > 20) return;
			switch [d, a] {
				case [TInst({clKind: KTypeParameter(p)}, _), _] if (Lambda.exists(params, x -> x.ttpName == p.ttpName) && !found.exists(p.ttpName)):
					found.set(p.ttpName, a);
				case [TMono(m), _] if (m.tmType != null): walk(m.tmType, a, depth + 1);
				case [_, TMono(m)] if (m.tmType != null): walk(d, m.tmType, depth + 1);
				case [TLazy(l), _]: walk(lazyType(l), a, depth + 1);
				case [_, TLazy(l)]: walk(d, lazyType(l), depth + 1);
				case [TFun(s1), TFun(s2)] if (s1.args.length == s2.args.length):
					for (i in 0...s1.args.length) walk(s1.args[i].type, s2.args[i].type, depth + 1);
					walk(s1.ret, s2.ret, depth + 1);
				case [TInst(c1, p1), TInst(c2, p2)] if (c1 == c2 && p1.length == p2.length):
					for (i in 0...p1.length) walk(p1[i], p2[i], depth + 1);
				case [TEnum(e1, p1), TEnum(e2, p2)] if (e1 == e2 && p1.length == p2.length):
					for (i in 0...p1.length) walk(p1[i], p2[i], depth + 1);
				case [TAbstract(a1, p1), TAbstract(a2, p2)] if (a1 == a2 && p1.length == p2.length):
					for (i in 0...p1.length) walk(p1[i], p2[i], depth + 1);
				case [TType(t1, p1), TType(t2, p2)] if (t1 == t2 && p1.length == p2.length):
					for (i in 0...p1.length) walk(p1[i], p2[i], depth + 1);
				case _:
			}
		}
		walk(ft, t, 0);
		var out = [];
		for (p in params) {
			var a = found.get(p.ttpName);
			if (a == null) return null;
			out.push(a);
		}
		return out;
	}

	// A GADT constructor fixes the enum's type arguments (`IntLit(i:Int):Expr<Int>`). TypeScript does not relate that
	// to the enum's parameters (Ts.enumTypes), so its values are cast, like a refined match value.
	static function gadtCtor(en:TEnum, ef:TEnumField):Bool {
		function isParam(t:T, p:TypedTypeParam) return switch [t, p.ttpType] {
			case [TInst(a, _), TInst(b, _)]: a == b;
			case _: false;
		}
		var ret = switch follow(ef.efType) {
			case TFun(s): s.ret;
			case t: t;
		}
		return switch follow(ret) {
			case TEnum(_, args): Lambda.exists([for (i in 0...args.length) i], i -> i < en.eParams.length && !isParam(args[i], en.eParams[i])
					&& !Lambda.exists(ef.efParams.toArray(), p -> isParam(args[i], p)));
			case _: false;
		}
	}

	static function genericCtor(e:TExpr):Bool return switch e.eexpr {
		case TParenthesis(x) | TMeta(_, x): genericCtor(x);
		case TField(_, FEnum(en, ef)): en.eParams.length > 0 && follow(ef.efType).match(TFun(_));
		case _: false;
	}

	// whether f uses its own `this`, `super` or `arguments`, also in untyped code; such a function cannot be an arrow
	static function hasOwnThis(f:TFunc):Bool {
		function names(s:String):Bool {
			var i = 0, n = s.length;
			inline function word(c:Int) return (c >= "a".code && c <= "z".code) || (c >= "A".code && c <= "Z".code) || (c >= "0".code && c <= "9".code) || c == "_".code || c == "$".code;
			while (i < n) {
				if (word(StringTools.fastCodeAt(s, i))) {
					var s0 = i;
					while (i < n && word(StringTools.fastCodeAt(s, i))) i++;
					switch s.substring(s0, i) {
						case "this" | "super" | "arguments" | "eval": return true;
						case _:
					}
				} else i++;
			}
			return false;
		}
		function loop(e:TExpr):Bool {
			return switch e.eexpr {
				case TConst(TThis | TSuper): true;
				case TIdent(s): names(s);
				case TFunction(_): false;
				case TCall(c, args) if (Genjs.isCodeInjectionFunction(c)):
					switch args.length > 0 ? args[0].eexpr : null {
						case TConst(TString(s)):
							if (names(s)) return true;
							for (i in 1...args.length) if (loop(args[i])) return true;
							false;
						case _: true;
					}
				case _: Texpr.checkExpr(loop, e);
			}
		}
		for (a in f.tfArgs) if (a.defaultValue != null && loop(a.defaultValue)) return true;
		return loop(f.tfExpr);
	}
}
