package hxmc.es;

import core.TType;
import core.TFunctions.*;
import core.Meta;
import generators.Genjs;
import hxmc.es.Es;
import hxmc.es.Es.EsTools.*;
import hxmc.es.Generator;

// TypeScript's output (es-modules, an output named `.ts`, docs/js.md): what the generator does beyond JavaScript's. The
// files' types as the printer asks for them (Ts), what Haxe's code declares implicitly (its classes' variables, abstract
// methods), the casts past what TypeScript checks and Haxe does not, the declarations beside the files (TsDeclarations)
@:access(hxmc.es.Generator)
class TypeScript {
	final gen:Generator;
	final decls:TsDeclarations;
	// a binding of its own, which TypeScript narrows `x[index]` by, imported from the runtime; the files that use it
	public final enumIndex = new Sym(SLocal, "index");
	public final indexFiles = new Map<Int, Bool>();
	// Haxe's `EnumValue`, the base of an enum's values' types, imported from the runtime as a type
	public final enumValueType = new Sym(SLocal, "EnumValue");

	public function new(gen:Generator) {
		this.gen = gen;
		decls = new TsDeclarations(gen);
	}

	// an enum value's index's key, in the file being lowered (Generator.current)
	public function index():Ex {
		gen.rtUsed.set("index", true);
		gen.rtFiles.set(gen.current, true);
		indexFiles.set(gen.current, true);
		return ex(EId(enumIndex));
	}

	// a printer's types, as file f names them (`names`: what it names, which the file then imports)
	public function printer(p:Printer, f:OutFile, names:TypeNames) p.types = new Ts(t -> typeRef(f, names, t), () -> enumValueRef(names), gen.props);

	// (code names it: TypeNames.enumValue, which its file's imports take)
	public function enumValueRef(names:TypeNames):String {
		names.enumValue = true;
		return enumValueType.name;
	}

	// std's externs of what TypeScript's lib declares alike (es2022), by name
	// (not the buffers: a view's `buffer` is TypeScript's `ArrayBufferLike`, which Haxe's ArrayBuffer would not take)
	static final TS_LIB = ["Int8Array", "Uint8Array", "Uint8ClampedArray", "Int16Array", "Uint16Array",
		"Int32Array", "Uint32Array", "Float32Array", "Float64Array", "BigInt64Array", "BigUint64Array"];

	// a type's name in file f (null: none, `any`), imported as a type where it is another's (`names`)
	public function typeRef(f:OutFile, names:TypeNames, t:ModuleType):Null<String> {
		switch t {
			case TClassDecl(c) if (hasClassFlag(c, CExtern)):
				// (an extern of a class the program has, by its @:native path: that class)
				var item = gen.byPath.get(Generator.dot(c.clPath));
				if (item != null) return typeName(f, names, item.sym, item.file);
				// (std's extern of a class TypeScript's lib declares: that one)
				var p = Genjs.getGeneratedClassPath(c);
				// (over an ArrayBuffer, as Haxe has it: TypeScript's (5.7) are generic, `ArrayBufferLike` by default, which a `Blob` does not take)
				return p.pack.length == 0 && TS_LIB.contains(p.name) && StringTools.startsWith(Generator.dot(c.clModule.mPath), "js.lib.") ? p.name + "<ArrayBuffer>" : null;
			case TAbstractDecl({aPath: {pack: [], name: "EnumValue"}}):
				return enumValueRef(names);
			// (an abstract: its type, its module's, imported as a type where it is another's)
			case TAbstractDecl(a) if (Casts.branded(a)):
				var x = gen.abstractTypes.get(a);
				if (x == null) return null;
				return typeName(f, names, x.sym, x.file) + (gen.abstractClasses.exists(a) ? ".Self" : "");
			case TClassDecl({clKind: KAbstractImpl(_) | KModuleFields(_)}) | TAbstractDecl(_) | TTypeDecl(_):
				return null;
			case _:
		}
		var item = gen.byPath.get(Generator.dot(tPath(t)));
		return item == null ? null : typeName(f, names, item.sym, item.file);
	}

	// a binding's name as a type in file f: as the file has it (its own, imported as a value, aliased), else imported as a
	// type; by its module (`import("../a/B.ts").B`) where the file has the name or another export does
	function typeName(f:OutFile, names:TypeNames, s:Sym, file:Int):String {
		if (file == f.id) return s.name;
		var a = f.alias.get(s);
		if (a != null) return a;
		var exportCount = gen.modules.exportCount;
		if (!f.needs.exists(s) && f.taken != null && gen.files[file].path != null
			&& (f.taken.exists(s.name) || (exportCount != null && exportCount.exists(s.name) && exportCount.get(s.name) > 1)))
			return "import(" + Printer.quote(ModuleWriter.rel(f.path, gen.files[file].path)) + ")." + s.name;
		names.needs.set(s, file);
		return s.name;
	}

	// the names of its own bindings, apart from the program's
	public function name(pick:(Sym, String) -> Void) {
		pick(enumIndex, "index$");
		pick(enumValueType, "EnumValue$");
	}

	// (the runtime's, which a split's code uses: imported by the caller too)
	public function splitDone(split:Int, caller:Int) if (indexFiles.exists(split)) indexFiles.set(caller, true);

	// what file f imports of the runtime beside `$hx`
	public function runtimeImports(f:OutFile, names:Array<String>, as:(Sym, String) -> String) {
		if (indexFiles.exists(f.id)) names.push(as(enumIndex, "index"));
		if (f.names.enumValue) names.push((names.length == 0 ? "" : "type ") + as(enumValueType, "EnumValue"));
	}

	// a function of any arguments, returning anything: one of several signatures (@:overload), a constructor in two steps
	// (filters.ES6Ctors: `_hx_constructor` and the constructor that calls it, which a subclass calls without its arguments)
	public function method(f:TClassField, l:Fn) if (f.cfOverloads.length > 0 || Meta.has(Meta.Overload, f.cfMeta) || f.cfName == "_hx_constructor") widen(l);

	public function constructor(c:TClass, l:Fn) if (Lambda.exists(c.clFields, x -> x.cfName == "_hx_constructor")) widen(l);

	static function widen(l:Fn) {
		for (p in l.params) p.type = TDynamic(null);
		if (l.ret != null) l.ret = TDynamic(null);
		l.optFrom = 0;
	}

	// an abstract's method: its `this` taken as the abstract, as its callers have it, its code's the underlying type, as
	// Haxe has it (`m(self: A) { let this1: V = (self as any); ... }`)
	public function staticMethod(c:TClass, f:TClassField, l:Fn) {
		var a = switch c.clKind {
			case KAbstractImpl(a): a;
			case _: return;
		}
		// (a generic abstract's: its type parameters, a function's own, which its implementation's statics name)
		if (a.aParams.length > 0) {
			var own = l.tparams == null ? [] : l.tparams.toArray();
			var all = [for (p in a.aParams) if (!Lambda.exists(own, x -> x.ttpName == p.ttpName)) p].concat(own);
			l.tparams = haxe.ds.Vector.fromArrayCopy(all);
		}
		if (!hasClassFieldFlag(f, CfImpl) || hasClassFieldFlag(f, CfAbstractConstructor) || l.params.length == 0 || !Casts.branded(a)) return;
		var p0 = l.params[0];
		var self = new Sym(SLocal, p0.hint + "$");
		self.type = TAbstract(a, haxe.ds.Vector.fromArrayCopy([for (p in a.aParams) p.ttpType]));
		l.params[0] = self;
		l.body.unshift(st(SVar(VLet, [{name: p0, init: p0.type != null ? ex(EReinterpret(ex(EId(self)), p0.type)) : ex(EAs(ex(EId(self))))}])));
	}

	// a class's variables, declared; its abstract methods
	public function declarations(c:TClass, member:(Member, ?TClassField) -> Void) for (f in c.clFields) switch f.cfKind {
		case Var(_) if (isPhysicalField(f)):
			member(Generator.prot(f, Generator.readonly(f, MDeclare(Generator.fieldKey(f.cfName, Generator.ins(c)), f.cfType, false))), f);
		case Method(_) if (f.cfExpr == null && hasClassFlag(c, CAbstract)):
			member(Generator.prot(f, MAbstract(Generator.fieldKey(f.cfName, Generator.ins(c)), f.cfType, f.cfParams)));
		case _:
	}

	// a static variable of no value in the class, declared, as Haxe has it
	public function staticDeclaration(c:TClass, f:TClassField):Member
		return Generator.prot(f, Generator.readonly(f, MDeclare(Generator.fieldKey(f.cfName, Generator.sns(c)), f.cfType, true)));

	// a class's static assigned from outside it: past `protected` and `readonly`, its value lowered as code outside the
	// class (past `protected` too)
	public function staticAssigned(item:Item, c:TClass, f:TClassField):{target:Ex, value:Ex} {
		var self = ex(EId(item.sym));
		return {
			target: Properties.readonlyVar(f) ? Lower.field(ex(EAs(self)), f.cfName, Generator.sns(c))
				: !hasClassFieldFlag(f, CfPublic) ? ex(EFriend(self, f.cfName))
				: Lower.field(self, f.cfName, Generator.sns(c)),
			value: gen.lowerNow(l -> {
				l.cls = null;
				l.prepare(f.cfExpr);
				l.expr(f.cfExpr);
			})
		};
	}

	// an enum abstract's values, constants of their own types (Generator.enumConstEx), by name
	public function enumConsts(a:TAbstract, c:TClass, name:String):Map<String, Ex> {
		var consts = new Map<String, Ex>();
		for (f in c.clStatics) {
			var v = Casts.enumConst(f);
			if (v != null) consts.set(f.cfName, Generator.enumConstEx(a, v, name, f.cfName));
		}
		return consts;
	}

	// a class with a static of an ancestor's name, which Haxe lets differ and TypeScript's class checks as its own
	public static function staticClash(c:TClass):Bool {
		var s = c.clSuper;
		while (s != null) {
			for (f in c.clStatics) if (s.cls.clStatics.exists(f.cfName)) return true;
			s = s.cls.clSuper;
		}
		return false;
	}

	// a file's abstracts' types, first in it
	public function fileTypes(file:OutFile, body:Array<St>) {
		var types = decls.abstractTypesOf(file);
		for (i in 0...types.length) body.insert(i, types[i]);
	}

	// the runtime's module (TsDeclarations.runtimeModule), the externs' declarations, beside the files
	public function runtimeModule(source:String):String return TsDeclarations.runtimeModule(source, gen.rtUsed.exists("index"));

	public function written(dir:String) decls.externDeclarations(dir);
}
