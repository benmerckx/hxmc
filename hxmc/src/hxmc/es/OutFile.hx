package hxmc.es;

import hxmc.es.Es;

// one file of the output: the main file, a split, or a module
class OutFile {
	public final id:Int;
	public final chunk:Splits.Chunk;
	public final items:Array<Item> = [];
	// bindings from other files it uses, mapped to their file
	public final needs = new Map<Sym, Int>();
	public final inits:Array<Fn> = [];
	public var file:Null<String>;
	// modules: its output path, and the files it imports in order
	public var path:Null<String>;
	public var deps:Array<Int> = [];
	public var smap:Null<SourceMap> = null;
	// modules: local names for imports that clash with its own names (ModuleWriter.aliases)
	public final alias = new Map<Sym, String>();
	public var taken:Null<Map<String, Bool>> = null;

	public function new(id, chunk) {
		this.id = id;
		this.chunk = chunk;
	}
}
