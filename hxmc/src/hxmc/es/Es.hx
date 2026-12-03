package hxmc.es;

import core.Globals;
import core.Globals.Pos;
import core.TType;
import core.TFunctions.*;
import core.Texpr;
import generators.Genjs;

// The ES2022 tree. The generator makes every decision in the tree and the printer only writes it (docs/js.md).
// Bindings are symbols (Sym), named once the whole output is known. What a lowering cannot know from its own code,
// such as a type's binding or a field's new name, it leaves as a Ref or an Ns for Generator to resolve when printing.

class Sym {
	public final kind:SymKind;
	// the preferred name
	public final hint:String;
	// the name in the output, set by Generator
	public var name:String;
	// a local's Haxe type, for its TypeScript declaration
	public var type:Null<T> = null;

	public function new(kind, hint) {
		this.kind = kind;
		this.hint = hint;
		this.name = hint;
	}

	public function toString() return name;
}

enum SymKind {
	SLocal;
	SType(t:ModuleType);
	SModuleField(m:ModuleDef, f:TClassField);
	// a fixed runtime name (`$hx`)
	SRuntime;
	// a fixed global: an extern's native path or an untyped name
	SGlobal;
}

@:structInit class Ex {
	public var def:ExDef;
	public var pos:Null<Pos>;

	public inline function new(def, ?pos) {
		this.def = def;
		this.pos = pos;
	}
}

// resolved by Generator.refEx, which knows the whole program
enum Ref {
	// a type as a value: its binding, an npm module (@:jsRequire), an extern's native path, or a runtime name (`$hx.Int`)
	RType(t:ModuleType);
	// a program type by path (js.Boot)
	RPath(path:String);
	// an untyped name: a type by Genjs's flat name for it, otherwise a global path
	RIdent(name:String);
	RModuleField(m:ModuleDef, f:TClassField);
	// a split's key in the runtime's table; a number when minified
	RSplitKey(name:String);
	// TypeScript: the binding of `$hx.index`
	RIndex;
	// TypeScript: the object holding an abstract's implementation
	RAbstract(a:TAbstract);
}

// the namespace a field name is renamed in (FieldNames)
enum Ns {
	NGlobal;
	NInstance(c:TClass);
	NStatic(c:TClass);
	NStaticPath(path:String);
	NEnumCtor(e:TEnum);
	NEnumParam(e:TEnum);
	NCtorParam(ef:TEnumField);
}

enum ExDef {
	EId(s:Sym);
	ERef(r:Ref);
	EThis;
	ESuper;
	ENull;
	EUndefined;
	EBool(b:Bool);
	ENum(s:String);
	EStr(s:String);
	EArray(items:Array<Ex>);
	EObject(props:Array<Prop>);
	EFn(f:Fn);
	EClass(c:ClassDecl);
	// name is a valid identifier; Lower makes others EIndex
	EMember(o:Ex, name:String);
	// a Haxe field, renamed in its namespace by FieldNames
	EField(o:Ex, name:String, ns:Ns);
	// a Haxe field's name as a string (for `$hx.bind`)
	EFieldName(name:String, ns:Ns);
	EPrivate(o:Ex, name:String);
	// o.name, bypassing TypeScript's `protected` (for @:privateAccess, @:access, @:allow). TypeScript gets `o["name"]`,
	// which it checks like any member except for access.
	EFriend(o:Ex, name:String);
	EIndex(o:Ex, key:Ex);
	ECall(f:Ex, args:Array<Ex>);
	ENew(c:Ex, args:Array<Ex>);
	EUnary(op:String, x:Ex);
	EUpdate(op:String, prefix:Bool, x:Ex);
	EBinary(op:String, a:Ex, b:Ex);
	EAssign(op:String, a:Ex, b:Ex);
	ECond(c:Ex, a:Ex, b:Ex);
	ESeq(items:Array<Ex>);
	ESpread(x:Ex);
	// The TypeScript-only forms below print just the inner expression in JavaScript.
	// `x as any`, where Haxe accepts what TypeScript would not
	EAs(x:Ex);
	// `x as <type>` for a Haxe type
	ECastTo(x:Ex, t:T);
	// `x as unknown as <type>`: an abstract's value as its underlying type, or back
	EReinterpret(x:Ex, t:T);
	// `x as <type>` with the type as text (`const` gives `as const`)
	EAsType(x:Ex, type:String);
	// a generic function or class with Haxe's inferred type arguments (`f<A>`)
	ETypeArgs(f:Ex, args:Array<T>);
	EImport(path:Ex);
	// modules: a split's call. The `import()`s its code needs, then the code of the split's file.
	ESplit(file:Int, fn:Fn);
	// untyped code: text with expressions between its parts
	ERaw(parts:Array<RawPart>);
	// a call of an accessor method (Properties). Printed as the call, or as `o.x` / `o.x = v` when the value is unused,
	// depending on the property's family (Accessors.accessorEx)
	EAccessor(a:TClassField, call:Ex, discarded:Bool);
	// a property's storage (@:isVar): `o.x`, or `o.#x` where the family uses JavaScript accessors (Accessors.backedEx)
	EBacked(p:TClassField, field:Ex);
}

enum RawPart {
	RText(s:String);
	RValue(e:Ex);
}

@:structInit class Prop {
	public var key:Key;
	public var value:Ex;
	// for accessors: `get key() {...}` or `set key(v) {...}`, with value as the function
	@:optional public var kind:Null<MethodKind>;
}

enum Key {
	KName(s:String);
	KField(s:String, ns:Ns);
	KString(s:String);
	KPrivate(s:String);
	KComputed(e:Ex);
}

@:structInit class Fn {
	public var params:Array<Sym>;
	// the last parameter collects the rest
	public var rest:Bool;
	public var body:Array<St>;
	public var arrow:Bool;
	@:optional public var name:Null<Sym>;
	// TypeScript: the return type, type parameters, the first optional parameter, and `this: any` for a function
	// expression that uses `this`
	@:optional public var ret:Null<T>;
	@:optional public var tparams:Null<TypeParams>;
	@:optional public var optFrom:Null<Int>;
	@:optional public var thisAny:Null<Bool>;
	// an enum's constructor: a `function` (which `new` constructs), not a method
	@:optional public var ctor:Null<Bool>;
	// source position, for mapping a method's name
	@:optional public var pos:Null<Pos>;
	// TypeScript: parameters left untyped because the context types them (an enum constructor's declaration, a split's
	// `import()`s)
	@:optional public var contextual:Null<Bool>;
}

@:structInit class St {
	public var def:StDef;
	public var pos:Null<Pos>;

	public inline function new(def, ?pos) {
		this.def = def;
		this.pos = pos;
	}
}

enum StDef {
	SExpr(e:Ex);
	SVar(kind:VarKind, decls:Array<Decl>);
	SReturn(e:Null<Ex>);
	SIf(c:Ex, a:Array<St>, b:Null<Array<St>>);
	SBlock(body:Array<St>);
	SWhile(c:Ex, body:Array<St>);
	SDoWhile(body:Array<St>, c:Ex);
	SFor(init:Null<St>, test:Null<Ex>, update:Null<Ex>, body:Array<St>);
	SForOf(kind:VarKind, v:Sym, of:Ex, body:Array<St>);
	SBreak(label:Null<String>);
	SContinue(label:Null<String>);
	SThrow(e:Ex);
	STry(body:Array<St>, param:Null<Sym>, handler:Array<St>);
	SSwitch(on:Ex, cases:Array<Case>);
	SLabel(label:String, body:St);
	SClass(c:ClassDecl);
	SFunction(f:Fn);
	SExport(s:St);
	SInterface(name:Sym, c:TClass);
	// `const name = $hx.declareEnum(...)`. TypeScript also gets the constructors' types (index: the binding of `$hx.index`).
	SEnum(name:Sym, call:Ex, en:TEnum, index:Sym);
	SComment(text:String);
	SRaw(code:String);
	// a blank line, dropped in tight output. A file may be split here to print its parts in parallel.
	SBlank;
	// printed as one run, so tight output can merge consecutive declarations (`let a=1,b=2;`)
	SGroup(body:Array<St>);
}

enum VarKind {
	VConst;
	VLet;
}

@:structInit class Decl {
	public var name:Sym;
	public var init:Null<Ex>;
}

@:structInit class Case {
	// null: `default`
	public var tests:Null<Array<Ex>>;
	public var body:Array<St>;
	// written after the tests, one each (`case 0: // Leaf`)
	@:optional public var comments:Null<Array<String>>;
}

@:structInit class ClassDecl {
	public var name:Sym;
	public var superClass:Null<Ex>;
	public var members:Array<Member>;
	// TypeScript: type parameters, the super class's type arguments, `abstract`
	@:optional public var tparams:Null<TypeParams>;
	@:optional public var superArgs:Null<Array<T>>;
	@:optional public var isAbstract:Null<Bool>;
	@:optional public var interfaces:Null<Array<T>>;
}

enum Member {
	MMethod(key:Key, f:Fn, isStatic:Bool, kind:MethodKind);
	// type: TypeScript's declared type
	MField(key:Key, value:Null<Ex>, isStatic:Bool, type:Null<T>);
	// TypeScript only: a field declaration (no runtime effect), an abstract method, a `protected` member
	MDeclare(key:Key, type:T, isStatic:Bool);
	MAbstract(key:Key, type:T, tparams:TypeParams);
	MProtected(m:Member);
	// TypeScript: a field written only in its constructor, or never (`final`, `(default, null)`)
	MReadonly(m:Member);
	MStaticBlock(body:Array<St>);
	MComment(text:String);
}

enum MethodKind {
	MkMethod;
	MkGet;
	MkSet;
	MkConstructor;
}

// helpers for building the tree and for questions about Haxe types and code
inline function ex(def:ExDef, ?pos:Pos):Ex return new Ex(def, pos);

inline function st(def:StDef, ?pos:Pos):St return new St(def, pos);

inline function identStart(c:Int):Bool return (c >= "a".code && c <= "z".code) || (c >= "A".code && c <= "Z".code) || c == "_".code || c == "$".code;

inline function identPart(c:Int):Bool return identStart(c) || (c >= "0".code && c <= "9".code);

// no EReg: lowerings and printers run in parallel, and an EReg keeps match state
function validIdent(s:String):Bool {
	if (s.length == 0 || !identStart(StringTools.fastCodeAt(s, 0))) return false;
	for (i in 1...s.length) if (!identPart(StringTools.fastCodeAt(s, i))) return false;
	return true;
}

function dot(p:GlobalTypePath):String return Genjs.dotPath(p);

// the module of a class holding module-level fields (Haxe 5's, or a nameless class whose statics are top-level)
function fieldsModule(c:TClass):Null<ModuleDef> return switch c.clKind {
	case KModuleFields(m): m;
	case _ if (c.clPath.pack.length == 0 && c.clPath.name == ""): c.clModule;
	case _: null;
}

function key(name:String):Key return validIdent(name) ? KName(name) : KString(name);

function fieldKey(name:String, ns:Ns):Key return validIdent(name) ? KField(name, ns) : KString(name);

inline function ins(c:TClass):Ns return NInstance(c);

inline function sns(c:TClass):Ns return NStatic(c);

// TypeScript: `readonly` for a variable only its constructor writes
function readonly(f:TClassField, m:Member):Member return Properties.readonlyVar(f) ? MReadonly(m) : m;

// TypeScript: Haxe's `private` becomes `protected`, except accessor methods, which structures and interfaces name
function prot(f:TClassField, m:Member):Member
	return hasClassFieldFlag(f, CfPublic) || ~/^(get|set)_/.match(f.cfName) ? m : MProtected(m);

function bare(m:Member):Member return switch m {
	case MProtected(x) | MReadonly(x): bare(x);
	case _: m;
}

function rtEx(name:String):Ex return ex(EMember(ex(EId(new Sym(SGlobal, "$hx"))), name));

// Genjs's runtime names, still used by untyped code
final LEGACY = [
	"$global" => "globalThis",
	"$hxClasses" => "$hx.classes",
	"$hxEnums" => "$hx.enums",
	"$hx_exports" => "globalThis",
];

function legacyText(code:String):String return ~/\$[A-Za-z_]+/g.map(code, r -> {
	var l = LEGACY.get(r.matched(0));
	l == null ? r.matched(0) : l;
});

// `__init__` code after the types. Wrapped in a block if it declares, unless untyped code might declare too.
function initStatements(init:Array<St>):Array<St> {
	var declares = false, raw = false;
	for (s in init) switch s.def {
		case SVar(_) | SFunction(_) | SClass(_): declares = true;
		case SExpr({def: ERaw(_)}) | SRaw(_): raw = true;
		case _:
	}
	return declares && !raw ? [st(SBlock(init))] : init;
}

// untyped code: js.Syntax.code or untyped names
function hasRaw(e:TExpr):Bool {
	var found = false;
	function walk(e:TExpr) {
		if (found) return;
		switch e.eexpr {
			case TIdent(_) | TCall({eexpr: TField(_, FStatic({clPath: {pack: ["js"], name: "Syntax"}}, {cfName: "code" | "plainCode"}))}, _): found = true;
			case _: Texpr.iter(walk, e);
		}
	}
	walk(e);
	return found;
}

// names a binding may not take: ES2022 reserved words (strict mode, modules) and a few globals
final RESERVED = [
	for (k in [
		"await", "break", "case", "catch", "class", "const", "continue", "debugger", "default", "delete", "do", "else", "enum", "export",
		"extends", "false", "finally", "for", "function", "if", "implements", "import", "in", "instanceof", "interface", "let", "new", "null",
		"package", "private", "protected", "public", "return", "static", "super", "switch", "this", "throw", "true", "try", "typeof", "var",
		"void", "while", "with", "yield", "arguments", "eval", "undefined", "NaN", "Infinity"
	])
		k => true
];
