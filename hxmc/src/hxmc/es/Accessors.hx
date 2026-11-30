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

// the properties JavaScript has as accessors (Properties decides which): their members, the code that reads and writes
// them, and what reflection sees of them
@:access(hxmc.es.Chunk)
class Accessors {
	final chunk:Chunk;

	public function new(chunk:Chunk) {
		this.chunk = chunk;
	}

	// the families decided: what all the code told, and the statics with storage set after their classes (`#x` is the
	// class body's), which cannot change
	public function decideProperties() {
		for (item in chunk.items) for (f in item.statics) if (chunk.props.mayBack(f) && !item.inBody.get(f)) chunk.props.exclude(f, "a static set after its class");
		chunk.props.decide();
		if (Gctx.rawDefined(chunk.com, "hxmc.js.properties_report")) Sys.println(chunk.props.report());
	}

	// an accessor's call as its family is: the property (`o.x`; `o.x = v`, its value used for nothing), else the call
	// (and through `super`, where the family keeps its methods); TypeScript's `o["get_x"]()` (protected) `o["x"]`
	public function accessorEx(a:TClassField, call:Ex, discarded:Bool):Ex {
		var f = chunk.props == null ? null : chunk.props.familyOf(a);
		if (f == null) return call;
		var getter = f.isGetter(a);
		return switch call.def {
			case ECall(m = {def: EField(o, _, _) | EFriend(o, _)}, args) if ((getter ? args.length == 0 : discarded && args.length == 1)
				&& !(o.def.match(ESuper) && f.keeps(getter))):
				var prop = switch m.def {
					case EField(_, _, ns): Lower.field(o, f.property.cfName, ns, m.pos);
					case _: ex(EFriend(o, f.property.cfName), m.pos);
				}
				getter ? prop : ex(EAssign("=", prop, args[0]), call.pos);
			case _: call;
		}
	}

	// a property's storage as its family is: the class's #private field (`o.#x`), else the field
	public function backedEx(p:TClassField, field:Ex):Ex {
		if (chunk.props == null || !chunk.props.backed(p)) return field;
		return switch field.def {
			case EField(o, _, _) | EFriend(o, _): ex(EPrivate(o, p.cfName), field.pos);
			case _: field;
		}
	}

	// whether a property's storage is a #private field
	public inline function isBacked(f:TClassField):Bool return chunk.props != null && chunk.props.backed(f);

	// a static's member (its value in the class's body): of a property with storage, the #private field
	public function staticMember(c:TClass, f:TClassField, v:Null<Ex>):Member
		return isBacked(f) ? MField(KPrivate(f.cfName), v, true, f.cfType) : Chunk.prot(f, Chunk.readonly(f, MField(Chunk.fieldKey(f.cfName, Chunk.sns(c)), v, true, f.cfType)));

	// a class's members, its accessors of properties that change as JS accessors: the accessor itself, or (its family keeps
	// them as methods) the method and, after the class's first accessor of the family, the JS accessors that call it, or
	// the ancestor's through `super` where the class has only one of the pair (a JS accessor hides its ancestors' pair);
	// the storage of its properties with storage, #private fields, first (`statics`: those with values in the body)
	public function accessorMembers(item:Item, c:TClass, members:Array<Member>):Array<Member> {
		if (chunk.props == null) return members;
		var out:Array<Member> = [];
		for (st in [false, true]) for (f in (st ? c.clStatics : c.clFields))
			if (isBacked(f) && !(st && item.statics.contains(f))) out.push(MField(KPrivate(f.cfName), null, st, f.cfType));
		for (i in 0...members.length) {
			var cf = item.memberFields[i];
			// (TypeScript: the storage's declaration, above)
			if (cf != null && isBacked(cf)) continue;
			var fam = cf == null ? null : chunk.props.familyOf(cf);
			if (fam == null) {
				out.push(members[i]);
				continue;
			}
			var getter = fam.isGetter(cf);
			switch members[i] {
				case MMethod(_, fn, isStatic, MkMethod) if (!fam.keeps(getter)):
					// (TypeScript: a setter returns nothing)
					var f = getter || !chunk.tsOut ? fn : withBody(fn, voidReturns(fn.body));
					out.push(Chunk.prot(fam.property, MMethod(Chunk.fieldKey(fam.property.cfName, isStatic ? Chunk.sns(c) : Chunk.ins(c)), f, isStatic, getter ? MkGet : MkSet)));
				case m:
					out.push(m);
			}
			if (firstAccessor(item, cf, fam)) for (m in jsAccessors(c, fam)) out.push(Chunk.prot(fam.property, m));
		}
		return out;
	}

	// a function's copy, of other statements
	static function withBody(f:Fn, body:Array<St>):Fn return {
		params: f.params,
		rest: f.rest,
		body: body,
		arrow: f.arrow,
		name: f.name,
		ret: f.ret,
		tparams: f.tparams,
		optFrom: f.optFrom,
		thisAny: f.thisAny,
		ctor: f.ctor,
		pos: f.pos,
		contextual: f.contextual
	};

	// statements whose `return v` (not a nested function's) are `v; return`
	static function voidReturns(body:Array<St>):Array<St> {
		var out = [];
		for (s in body) switch s.def {
			case SReturn(v) if (v != null):
				out.push(st(SExpr(v), s.pos));
				out.push(st(SReturn(null), s.pos));
			case _:
				out.push(st(switch s.def {
					case SIf(c, a, b): SIf(c, voidReturns(a), b == null ? null : voidReturns(b));
					case SBlock(b): SBlock(voidReturns(b));
					case SWhile(c, b): SWhile(c, voidReturns(b));
					case SDoWhile(b, c): SDoWhile(voidReturns(b), c);
					case SFor(i, t, u, b): SFor(i, t, u, voidReturns(b));
					case SForOf(k, v, o, b): SForOf(k, v, o, voidReturns(b));
					case STry(b, p, h): STry(voidReturns(b), p, voidReturns(h));
					case SSwitch(on, cases): SSwitch(on, [for (c in cases) ({tests: c.tests, body: voidReturns(c.body), comments: c.comments} : Case)]);
					case SLabel(l, b): SLabel(l, voidReturns([b])[0]);
					case d: d;
				}, s.pos));
		}
		return out;
	}

	static function firstAccessor(item:Item, cf:TClassField, fam:Properties.Family):Bool {
		for (x in item.memberFields) if (x != null && (fam.isGetter(x) || fam.setters.indexOf(x) >= 0)) return x == cf;
		return false;
	}

	// (a property in `$hx.properties`: one JavaScript does not have as its own)
	public function reflected(p:TClassField):Bool return chunk.props == null || chunk.props.unchanged(p);

	// (c's own accessor of the list, its code in the output)
	static function ownAccessor(c:TClass, l:Array<TClassField>, isStatic:Bool):Null<TClassField> {
		for (x in (isStatic ? c.clStatics : c.clFields))
			if (x.cfKind.match(Method(_)) && x.cfExpr != null && x.cfExpr.eexpr.match(TFunction(_)) && l.indexOf(x) >= 0) return x;
		return null;
	}

	static function inheritedAccessor(c:TClass, l:Array<TClassField>):Bool {
		var s = c.clSuper;
		while (s != null) {
			if (ownAccessor(s.cls, l, false) != null) return true;
			s = s.cls.clSuper;
		}
		return false;
	}

	// the JS accessors c needs besides its accessors that are JS accessors themselves: none unless c has one of fam's; then
	// one calling c's accessor that stays a method, or the ancestor's through `super`
	function jsAccessors(c:TClass, fam:Properties.Family):Array<Member> {
		var isStatic = fam.statics;
		var halves = [for (getter in [true, false]) {
			var l = getter ? fam.getters : fam.setters;
			if (l.length == 0) continue;
			{getter: getter, own: ownAccessor(c, l, isStatic), inherited: !isStatic && inheritedAccessor(c, l)};
		}];
		var out:Array<Member> = [];
		if (!Lambda.exists(halves, h -> h.own != null && (!fam.keeps(h.getter) || !h.inherited))) return out;
		var ns = isStatic ? Chunk.sns(c) : Chunk.ins(c), name = fam.property.cfName;
		for (h in halves) {
			if (h.own != null && !fam.keeps(h.getter)) continue;
			if (h.own == null && !h.inherited) continue;
			var on = ex(h.own != null ? EThis : ESuper);
			var v = new Sym(SLocal, "v");
			// (TypeScript: of the property's type)
			v.type = fam.property.cfType;
			var body = if (h.getter)
				[st(SReturn(h.own != null ? ex(ECall(Lower.field(on, h.own.cfName, ns), [])) : Lower.field(on, name, ns)))]
			else
				[st(SExpr(h.own != null ? ex(ECall(Lower.field(on, h.own.cfName, ns), [ex(EId(v))])) : ex(EAssign("=", Lower.field(on, name, ns), ex(EId(v))))))];
			out.push(MMethod(Chunk.fieldKey(name, ns), {params: h.getter ? [] : [v], rest: false, arrow: false, body: body, ret: h.getter ? fam.property.cfType : null}, isStatic, h.getter ? MkGet : MkSet));
		}
		return out;
	}
}
