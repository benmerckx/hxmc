package hxmc.es;

import core.TType;
import core.Globals;
import core.Error;
import hxmc.es.Splits;
import hxmc.es.Es;
import hxmc.es.Es.EsTools.*;
import hxmc.es.Generator;

// what a lowering used of the program (Lower.Resolve's calls), in its order; `file`: the file its code is in
enum Use {
	// (a field's code begins: what it tells of the fields' names, -D hxmc.js.minify.fields)
	UScope(fields:Null<FieldNames.FieldLog>);
	UDeclare(s:Sym);
	UType(t:ModuleType, p:Pos, file:Int);
	UPath(path:String, file:Int);
	UIdent(name:String, file:Int);
	UModuleField(m:ModuleDef, f:TClassField, file:Int);
	// (a module-level function's name: its binding)
	UFnName(fn:Fn, m:ModuleDef, f:TClassField, file:Int);
	URt(name:String, file:Int);
	UIndex(file:Int);
	UAbstract(a:TAbstract, file:Int);
	URaw(text:String, file:Int);
	URefer(path:String);
	// (modules) a split's code lowered where it is called, back in the caller's file
	USplitDone(split:Int, caller:Int);
	// a Lower's locals' names, of its code's file
	ULocals(names:Array<String>, file:Int);
	// (Properties) what the code does with accessors, the names it reads dynamically, its string constants
	UAccessorCall(a:TClassField, args:Int, discarded:Bool);
	UAccessorTaken(a:TClassField);
	UDynamicName(n:String);
	UString(s:String);
	UStorage(p:TClassField, by:Null<TClass>);
	UReflected(t:T);
}

// A lowering of a part of the program (a type's code, the main code, ...): it changes nothing it shares with others,
// so they run in parallel. What it uses of the program it notes (Use); its references (Ref) the printers resolve. Generator
// replays the notes of all in the program's order (replay): the files' imports, the runtime's parts, the names in use
// are those of one lowering after the other.
@:access(hxmc.es.Generator)
class Lowering implements Lower.Resolve {
	final gen:Generator;
	// the file the code is in (modules: a split's, while its code is lowered where it is called)
	var file:Int;
	public final uses:Array<Use> = [];
	final features = new Map<String, Bool>();
	public final run:Null<Lowering->Void>;

	public function new(gen, file, run) {
		this.gen = gen;
		this.file = file;
		this.run = run;
	}

	public function lower():Lower return new Lower(gen.com, this);

	// a Lower is done: its locals' names are taken
	public function done(l:Lower) uses.push(ULocals(l.localNames(), file));

	public function fnName(fn:Fn, m:ModuleDef, f:TClassField) uses.push(UFnName(fn, m, f, file));

	public function type(t:ModuleType, p:Pos):Ex {
		uses.push(UType(t, p, file));
		return ex(ERef(RType(t)), p);
	}

	public function typeByPath(pack:Array<String>, name:String, p:Pos):Ex {
		var path = Generator.dot({pack: pack, name: name});
		if (!gen.byPath.exists(path)) Error.abort("es: " + path + " is not in the program", p);
		uses.push(UPath(path, file));
		return ex(ERef(RPath(path)));
	}

	public function moduleField(m:ModuleDef, f:TClassField, p:Pos):Ex {
		uses.push(UModuleField(m, f, file));
		return ex(ERef(RModuleField(m, f)), p);
	}

	public function abstractValue(a:TAbstract, p:Pos):Ex {
		uses.push(UAbstract(a, file));
		return ex(ERef(RAbstract(a)), p);
	}

	public function rt(name:String):Ex {
		uses.push(URt(name, file));
		return Generator.rtEx(name);
	}

	public function index():Ex {
		if (gen.ts == null) return rt("index");
		uses.push(UIndex(file));
		return ex(ERef(RIndex));
	}

	public function ident(name:String):Ex {
		var l = Generator.LEGACY.get(name);
		if (l != null) return ex(ERaw([RText(rawText(l))]));
		uses.push(UIdent(name, file));
		return ex(ERef(RIdent(name)));
	}

	public function rawText(code:String):String {
		var out = Generator.legacyText(code);
		uses.push(URaw(out, file));
		return out;
	}

	public function feature(f:String):Bool {
		var v = features.get(f);
		if (v == null) features.set(f, v = gen.feature(f));
		return v;
	}

	public function refer(path:String):Void uses.push(URefer(path));

	public function stdExtern(c:TClass):Bool return gen.stdExtern(c);

	public function split(e:TExpr):Null<SplitPoint> return gen.split(e);

	public function splitKey(name:String):Ex return ex(ERef(RSplitKey(name)));

	public function inSplit<R>(s:SplitPoint, f:Int->R):R {
		var id = gen.splitImports.fileOfSplit(s), caller = file;
		file = id;
		var r = f(id);
		file = caller;
		uses.push(USplitDone(id, caller));
		return r;
	}

	public function splitsInline():Bool return gen.modules != null;

	// (FieldNames.isDyn's memo, the lowering's own)
	final dyn = new Map<TAbstract, Int>();

	public function enterScope(e:TExpr):Void uses.push(UScope(gen.fieldNames == null ? null : FieldNames.FieldLog.of(e, dyn)));

	public function declare(s:Sym):Void uses.push(UDeclare(s));

	public function ts():Bool return gen.ts != null;

	public function modules():Bool return gen.modules != null;

	public function accessorCall(a:TClassField, args:Int, discarded:Bool) if (gen.propsOn) uses.push(UAccessorCall(a, args, discarded));

	public function accessorTaken(a:TClassField) if (gen.propsOn) uses.push(UAccessorTaken(a));

	public function dynamicName(n:String) if (gen.propsOn) uses.push(UDynamicName(n));

	public function stringConst(s:String) if (gen.propsOn) uses.push(UString(s));

	public function storage(p:TClassField, by:Null<TClass>) if (gen.propsOn) uses.push(UStorage(p, by));

	public function reflected(t:T) if (gen.propsOn) uses.push(UReflected(t));
}
