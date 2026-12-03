package hxmc.es;

import haxe.ds.ObjectMap;
import haxe.ds.StringMap;
import core.TType;
import core.TFunctions.*;
import core.Meta;

// Turns Haxe properties into JavaScript accessors (`get x()`, `set x(v)`), with @:isVar storage in a #private field.
// See docs/js.md for when this applies.
//
// A property, its overrides and its interface declarations form a family. `o.x` runs whichever accessor is behind `o`,
// so a family changes as a whole or not at all.
//
// The lowerings report what the code does with accessors (called, taken, named...). `decide` then settles every family
// before printing starts. After that, the printers only ask.
class Properties {
	public final families:Array<Family> = [];

	// Only families that may still change are in here.
	final byAccessor = new ObjectMap<TClassField, Family>();
	final changed = new ObjectMap<TClassField, Bool>();
	// A #private field is only visible to its own class body, so we track which class owns each storage.
	final owners = new ObjectMap<TClassField, TClass>();
	final storage = new ObjectMap<TClassField, Family>();
	// String constants are stored with a leading `'`.
	final names = new StringMap<Bool>();
	final words = new StringMap<Bool>();

	public function new(com:generators.Gctx) {
		var classes = [for (t in com.types) switch t {
			case TClassDecl(c) if (!c.clKind.match(KAbstractImpl(_) | KModuleFields(_))): c;
			case _: continue;
		}];
		var byDecl = new ObjectMap<TClassField, Family>();
		function familyOf(c:TClass, p:TClassField):Family {
			var f = byDecl.get(p);
			if (f == null) {
				f = new Family(realName(p));
				families.push(f);
				byDecl.set(p, f);
			}
			f.decls.push({c: c, p: p});
			return f;
		}
		function family(p:TClassField):Family {
			var f = byDecl.get(p);
			while (f.merged != null) f = f.merged;
			return f;
		}
		function union(a:Family, b:Family) {
			if (a == b) return;
			if (a.excluded == null) a.excluded = b.excluded;
			for (d in b.decls) a.decls.push(d);
			for (x in b.getters) a.getters.push(x);
			for (x in b.setters) a.setters.push(x);
			b.merged = a;
		}

		// Finds the class or interface that declares `name` for c.
		function decl(c:TClass, name:String):Null<{c:TClass, p:TClassField}> {
			var p = own(c, name);
			if (p != null) return p.cfKind.match(Var(_)) ? {c: c, p: p} : null;
			if (hasClassFlag(c, CInterface)) {
				for (i in c.clImplements) switch decl(i.cls, name) {
					case null:
					case d: return d;
				}
				return null;
			}
			return c.clSuper == null ? null : decl(c.clSuper.cls, name);
		}

		for (c in classes) for (p in c.clFields) if (isProperty(p)) familyOf(c, p);
		for (c in classes) for (p in c.clStatics) if (isProperty(p)) {
			var f = new Family(realName(p));
			f.statics = true;
			f.decls.push({c: c, p: p});
			families.push(f);
			var statics = ownStatics(c);
			var g = statics.get("get_" + realName(p)), s = statics.get("set_" + realName(p));
			if (g != null) add(f, g, true);
			if (s != null) add(f, s, false);
		}

		// Join each class's families with its interfaces' families.
		function interfaces(c:TClass, into:Array<TClass>) {
			for (i in c.clImplements) if (into.indexOf(i.cls) < 0) {
				into.push(i.cls);
				interfaces(i.cls, into);
			}
		}
		for (c in classes) {
			var is = [];
			interfaces(c, is);
			for (i in is) for (ip in i.clFields) if (byDecl.exists(ip)) {
				var mine = decl(c, realName(ip));
				if (mine == null || !byDecl.exists(mine.p)) {
					family(ip).excluded = 'implemented by ${dotPath(c)} as a field of another kind';
					continue;
				}
				union(family(mine.p), family(ip));
			}
		}

		for (c in classes) for (a in c.clFields) {
			var n = realName(a);
			var getter = StringTools.startsWith(n, "get_");
			if (!getter && !StringTools.startsWith(n, "set_")) continue;
			var d = decl(c, n.substr(4));
			if (d == null || !byDecl.exists(d.p)) continue;
			add(family(d.p), a, getter);
		}

		// A subclass field with the same name outside the family would be hidden by the ancestor's JS accessor.
		for (c in classes) for (x in c.clFields) {
			var s = c.clSuper;
			while (s != null) {
				var y = own(s.cls, realName(x));
				if (y != null && byDecl.exists(y)) {
					var f = family(y);
					if (f.excluded == null && !Lambda.exists(f.decls, o -> o.p == x)) f.excluded = 'redeclared by ${dotPath(c)}';
				}
				s = s.cls.clSuper;
			}
		}

		for (f in families) if (f.merged == null && f.excluded == null) {
			var p0 = f.decls[0].p;
			for (d in f.decls) {
				if (hasClassFlag(d.c, CExtern)) f.excluded = 'extern ${dotPath(d.c)}';
				else if (d.p.cfName != p0.cfName) f.excluded = 'named ${p0.cfName} and ${d.p.cfName} in the output';
				else {
					// Extern ancestors may have members their extern does not declare. For example, haxe.Exception's
					// `message` reads js.lib.Error's, which js.lib.Error leaves out.
					var s = d.c.clSuper;
					while (s != null && f.excluded == null) {
						if (hasClassFlag(s.cls, CExtern)) f.excluded = 'extends extern ${dotPath(s.cls)}';
						else switch byName(s.cls).get(p0.cfName) {
							case null:
							case x if (!Lambda.exists(f.decls, o -> o.p == x)): f.excluded = 'shadows ${dotPath(s.cls)}.${x.cfName}';
							case _:
						}
						s = s.cls.clSuper;
					}
				}
			}
			// JavaScript classes and functions already own these names.
			switch p0.cfName {
				case "constructor" | "__proto__" | "prototype": f.excluded = 'named ${p0.cfName}';
				case "name" | "length" | "caller" | "arguments" if (f.statics): f.excluded = 'a static named ${p0.cfName}';
				case _:
			}
			for (a in f.getters.concat(f.setters)) {
				if (a.cfKind.match(Method(MethDynamic))) f.keep(a, "dynamic");
				if (Meta.has(Meta.Keep, a.cfMeta)) f.keep(a, "@:keep");
				if (Meta.has(Meta.Expose, a.cfMeta)) f.keep(a, "@:expose");
			}
		}
		var roots = [for (f in families) if (f.merged == null) f];
		families.resize(0);
		for (f in roots) families.push(f);
		for (f in families) if (f.excluded == null) {
			for (a in f.getters.concat(f.setters)) byAccessor.set(a, f);
			for (d in f.decls) if (isPhysicalField(d.p)) {
				owners.set(d.p, d.c);
				storage.set(d.p, f);
			}
		}
	}

	// ---- Reports from the lowerings

	public function called(a:TClassField, args:Int, discarded:Bool) {
		var f = byAccessor.get(a);
		if (f == null) return;
		var getter = f.isGetter(a);
		if (getter ? args != 0 : args != 1) f.keep(a, "called with other arguments");
		// JS `o.x = v` evaluates to `v`, but the setter may return something else.
		else if (!getter && !discarded) f.keep(a, "value used");
	}

	public function taken(a:TClassField) {
		var f = byAccessor.get(a);
		if (f != null) f.keep(a, "taken as a value");
	}

	public function named(n:String) names.set(n, true);

	// Reflection may name an accessor by a string like "get_x". It never uses the @:native name.
	public function string(s:String) names.set("'" + s, true);

	static final fieldWords = ~/(?:\.\s*|["'])([A-Za-z_$][A-Za-z0-9_$]*)/;

	// Collects the field names that untyped code uses, as `.name` or quoted.
	public function raw(code:String) {
		var rest = code;
		while (fieldWords.match(rest)) {
			words.set(fieldWords.matched(1), true);
			rest = fieldWords.matchedRight();
		}
	}

	// `by` is null for code outside any class body, such as `__init__` or a split's initializer.
	// A #private field can only be used inside its own class.
	public function stored(p:TClassField, by:Null<TClass>) {
		var c = owners.get(p);
		if (c != null && c != by) exclude(p, by == null ? "storage used outside a class" : 'storage used by ${dotPath(by)}');
	}

	// Classes whose instances reflection may list (Reflect.fields, JSON.stringify). Type.getClass counts too, since we
	// cannot see what is done with the class afterwards.
	final reflectedClasses = new ObjectMap<TClass, Bool>();

	// getProperty and setProperty go through the JS accessor by name, so they do not count.
	public static function reflects(k:String):Null<Array<Int>> return switch k {
		case "Reflect.getProperty" | "Reflect.setProperty": null;
		case "Type.getClass" | "js.Boot.getClass": [0];
		case _: FieldNames.READS.get(k);
	}

	public function reflected(t:T) switch follow(t) {
		case TAbstract({aPath: {pack: [], name: "Null" | "Class"}}, [p]): reflected(p);
		case TAnon(a): switch a.aStatus {
				case ClassStatics(c): reflectedClasses.set(c, true);
				case _:
			}
		case TInst(c, _) if (!c.clKind.match(KTypeParameter(_))): reflectedClasses.set(c, true);
		case _:
	}

	function readByReflection(c:TClass):Bool {
		if (reflectedClasses.exists(c)) return true;
		for (i in c.clImplements) if (readByReflection(i.cls)) return true;
		return c.clSuper != null && readByReflection(c.clSuper.cls);
	}

	public function exclude(p:TClassField, why:String) {
		var f = storage.get(p);
		if (f != null && f.excluded == null) f.excluded = why;
	}

	// Asked by Generator before `decide`.
	public inline function mayBack(p:TClassField):Bool return storage.exists(p);

	// Call once all the code has been reported.
	public function decide() {
		for (f in families) {
			for (a in f.getters.concat(f.setters)) switch namedHow(a) {
				case null:
				case why: f.keep(a, why);
			}
			// Reflection reads storage by the property's name, so it must stay a plain field.
			if (f.excluded == null) for (d in f.decls) if (owners.exists(d.p)) switch storageNamed(d.p) {
				case null:
				case why: f.excluded = "storage " + why;
			}
			if (f.excluded != null) for (a in f.getters.concat(f.setters)) byAccessor.remove(a);
			if (f.excluded == null && f.getters.length + f.setters.length > 0) for (d in f.decls) changed.set(d.p, true);
		}
	}

	// Whether the property's storage is a #private field.
	public inline function backed(p:TClassField):Bool return changed.exists(p) && owners.exists(p);

	// Reading by name still works, since it calls the getter. Writing by name and listing fields do not (docs/js.md).
	function storageNamed(p:TClassField):Null<String> {
		var c = owners.get(p);
		if (c != null && readByReflection(c)) return "read by reflection";
		if (words.exists(p.cfName) || words.exists(realName(p))) return "named in untyped code";
		return null;
	}

	function namedHow(a:TClassField):Null<String> {
		if (names.exists(a.cfName) || names.exists(realName(a))) return "named dynamically";
		if (names.exists("'" + realName(a))) return "named in a string";
		if (words.exists(a.cfName) || words.exists(realName(a))) return "named in untyped code";
		return null;
	}

	// ---- Queries after `decide`. These may run in parallel.

	public inline function familyOf(a:TClassField):Null<Family> return byAccessor.get(a);

	// Unchanged properties keep their entry in `$hx.properties`.
	public inline function unchanged(p:TClassField):Bool return !changed.exists(p);

	// The name before @:native. Accessors are named `get_<name>` after this one.
	public static function realName(cf:TClassField):String {
		for (m in cf.cfMeta) if (m.meta == Meta.RealPath) switch m.exprs[0].expr {
			case EConst(String(s, _)): return s;
			case _:
		}
		return cf.cfName;
	}

	public static function accessorNamed(cf:TClassField):Bool {
		if (!cf.cfKind.match(Method(_))) return false;
		inline function is(n:String) return StringTools.startsWith(n, "get_") || StringTools.startsWith(n, "set_");
		return is(cf.cfName) || is(realName(cf));
	}

	final owns = new ObjectMap<TClass, StringMap<TClassField>>();

	// Looks up by real name. `byName` looks up by output name.
	function own(c:TClass, name:String):Null<TClassField> {
		var m = owns.get(c);
		if (m == null) {
			m = new StringMap();
			for (cf in c.clFields) m.set(realName(cf), cf);
			owns.set(c, m);
		}
		return m.get(name);
	}

	final statics = new ObjectMap<TClass, StringMap<TClassField>>();
	final fieldsByName = new ObjectMap<TClass, StringMap<TClassField>>();

	function ownStatics(c:TClass):StringMap<TClassField> {
		var m = statics.get(c);
		if (m == null) {
			m = new StringMap();
			for (cf in c.clStatics) m.set(realName(cf), cf);
			statics.set(c, m);
		}
		return m;
	}

	function byName(c:TClass):StringMap<TClassField> {
		var m = fieldsByName.get(c);
		if (m == null) {
			m = new StringMap();
			for (cf in c.clFields) m.set(cf.cfName, cf);
			fieldsByName.set(c, m);
		}
		return m;
	}

	function add(f:Family, a:TClassField, getter:Bool) {
		// Extern accessors are always inlined.
		if (hasClassFieldFlag(a, CfExtern)) return;
		if (getter) f.getters.push(a) else f.setters.push(a);
	}

	// For TypeScript `readonly`: a variable that only the constructor writes.
	public static function readonlyVar(f:TClassField):Bool return f.cfKind.match(Var({vRead: AccNormal | AccNo, vWrite: AccNo | AccNever | AccCtor}));

	// For TypeScript `readonly`: a JS accessor with no setter.
	public function readonlyProperty(p:TClassField):Bool return !unchanged(p) && !p.cfKind.match(Var({vWrite: AccCall}));

	public static function isProperty(p:TClassField):Bool return switch p.cfKind {
		case Var({vRead: r, vWrite: w}):
			(r.match(AccCall | AccNever | AccNo) && w.match(AccCall | AccNever | AccNo) && (r == AccCall || w == AccCall));
		case _: false;
	}

	// For -D js.properties=reported.
	public function report():String {
		var b = new StringBuf();
		var pure = 0, keeps = 0, excluded = 0, statics = 0, none = 0;
		var reasons = new StringMap<Int>(), excl = new StringMap<Int>();
		var details = [];
		inline function where(f:Family) return [for (d in f.decls) dotPath(d.c)].join(" ") + "." + f.name;
		for (f in families) {
			if (f.getters.length + f.setters.length == 0) {
				none++;
				continue;
			}
			if (f.statics) statics++;
			if (f.excluded != null) {
				details.push('unchanged ${where(f)}: ${f.excluded}');
				excluded++;
				var k = StringTools.startsWith(f.excluded, "extern") ? "extern member" : f.excluded.indexOf("has storage") >= 0 ? "a member has storage" : StringTools.startsWith(f.excluded, "implemented") ? "implemented by a field of another kind" : f.excluded;
				excl.set(k, (excl.exists(k) ? excl.get(k) : 0) + 1);
				continue;
			}
			for (a => r in f.kept) details.push('methods ${where(f)} (${a.cfName}): $r');
			if (f.kept.keys().hasNext()) {
				keeps++;
				var seen = new StringMap<Bool>();
				for (r in f.kept) if (!seen.exists(r)) {
					seen.set(r, true);
					reasons.set(r, (reasons.exists(r) ? reasons.get(r) : 0) + 1);
				}
			} else pure++;
		}
		b.add('properties: ${families.length} families (${statics} static)\n');
		b.add('  JS accessors only:      $pure\n');
		b.add('  JS accessors + methods: $keeps\n');
		for (r => n in reasons) b.add('    $r: $n\n');
		b.add('  unchanged:              $excluded\n');
		for (r => n in excl) b.add('    $r: $n\n');
		b.add('  no accessor left (inlined, or removed): $none\n');
		details.sort(Reflect.compare);
		for (d in details) b.add('    $d\n');
		return b.toString();
	}

	static function dotPath(c:TClass):String return generators.Genjs.dotPath(c.clPath);
}

class Family {
	public final name:String;
	public final decls:Array<{c:TClass, p:TClassField}> = [];
	public final getters:Array<TClassField> = [];
	public final setters:Array<TClassField> = [];
	public var statics = false;
	public var merged:Null<Family>;
	// Why the family keeps its Haxe form, or null if it changes.
	public var excluded:Null<String>;
	// Accessors that must stay methods, and why.
	public final kept = new ObjectMap<TClassField, String>();
	// All getters (or setters) stay methods together, since a call to one may reach an override.
	public var keepGetters = false;
	public var keepSetters = false;

	public function new(name) this.name = name;

	public var property(get, never):TClassField;

	inline function get_property() return decls[0].p;

	public inline function isGetter(a:TClassField):Bool return getters.indexOf(a) >= 0;

	public inline function keeps(getter:Bool):Bool return getter ? keepGetters : keepSetters;

	public function keep(a:TClassField, why:String) {
		if (!kept.exists(a)) kept.set(a, why);
		if (isGetter(a)) keepGetters = true else keepSetters = true;
	}
}
