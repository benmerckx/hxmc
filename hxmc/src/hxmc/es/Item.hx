package hxmc.es;

import core.TType;
import hxmc.es.Es;

// A type that has a value in the output. Items keep Haxe's initialization order (com.types).
class Item {
	public final t:ModuleType;
	public final index:Int;
	public final sym:Sym;
	public final path:String;
	// output file index; 0 is the main file
	public var file = 0;
	// statics with a value (not methods), in source order
	public final statics:Array<TClassField> = [];
	// true if the static goes in the class body, false if it is assigned after the file's classes
	public final inBody = new Map<TClassField, Bool>();
	// modules: a static outside the body is either assigned at the end of the file or made lazy
	public final atEnd = new Map<TClassField, Bool>();
	public final lazy = new Map<TClassField, Bool>();
	public var initInBody = true;
	// modules: its `__init__` runs in the entry module
	public var initLate = false;
	public var decl:Null<ClassDecl> = null;
	public final values = new Map<TClassField, Ex>();
	public var init:Null<Array<St>> = null;
	public final fns = new Map<TClassField, Fn>();
	// parallel to decl's members: the field each one came from, if any (for Properties)
	public final memberFields:Array<Null<TClassField>> = [];

	public function new(t, index, sym, path) {
		this.t = t;
		this.index = index;
		this.sym = sym;
		this.path = path;
	}

	public var cls(get, never):Null<TClass>;

	function get_cls() return switch t {
		case TClassDecl(c): c;
		case _: null;
	}
}
