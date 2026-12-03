package hxmc.es;

import haxe.Json;
import haxe.crypto.Md5;
import haxe.io.Path;

// The hot reload record, `_hx_hot.json`, written next to the entry file. It stores a hash for each part of each
// declaration, the names each file exports, and the runtime parts. The next build diffs against it, and
// HotWriter turns the diff into a patch or a restart. See "Hot reload" in docs/js.md.
//
// The record always describes the running program. A patch does not reload files or the runtime, so after a
// patch the record keeps the files and runtime as they were first loaded.
typedef HotRecord = {
	var seq:Int;
	// file path => exported names
	var files:haxe.DynamicAccess<Array<String>>;
	var runtime:Array<String>;
	// declaration path => part name => hash
	var units:haxe.DynamicAccess<haxe.DynamicAccess<String>>;
	// The patch file, or why a restart is needed. Neither is set on the first build or when nothing changed.
	@:optional var patch:Null<String>;
	@:optional var reload:Null<String>;
}

typedef HotDiff = {
	var added:Array<String>;
	var changed:Array<String>;
	var removed:Array<String>;
}

class Hot {
	public static final RECORD = "_hx_hot.json";
	public static final DIR = "_hx_hot";

	final dir:String;
	final prev:Null<HotRecord>;
	final cur:HotRecord;
	final reasons:Array<String> = [];

	public function new(dir:String) {
		this.dir = dir;
		var path = Path.join([dir, RECORD]);
		var was:Null<HotRecord> = try sys.FileSystem.exists(path) ? Json.parse(sys.io.File.getContent(path)) : null catch (_:Dynamic) null;
		// A record from an older format counts as none.
		prev = was != null && was.units != null ? was : null;
		cur = {
			seq: was == null ? 0 : was.seq + 1,
			files: {},
			runtime: [],
			units: {}
		};
	}

	public static function hash(s:String):String return Md5.encode(s);

	public function file(path:String, names:Array<String>) {
		names.sort(Reflect.compare);
		cur.files.set(path, names);
	}

	public function runtime(parts:Array<String>) {
		parts.sort(Reflect.compare);
		cur.runtime = parts;
	}

	// Records a declaration's parts. Returns null if nothing changed or the declaration is new.
	public function unit(path:String, parts:Map<String, String>):Null<HotDiff> {
		var m = new haxe.DynamicAccess<String>();
		for (k => v in parts) m.set(k, v);
		cur.units.set(path, m);
		var was = prev == null ? null : prev.units.get(path);
		if (was == null) return null;
		var d:HotDiff = {added: [], changed: [], removed: []};
		for (k => v in parts) if (!was.exists(k)) d.added.push(k) else if (was.get(k) != v) d.changed.push(k);
		for (k in was.keys()) if (!parts.exists(k)) d.removed.push(k);
		for (l in [d.added, d.changed, d.removed]) l.sort(Reflect.compare);
		return d.added.length + d.changed.length + d.removed.length == 0 ? null : d;
	}

	public function restart(why:String) reasons.push(why);

	// Changed exports always need a restart. A patch may also use runtime parts the running program never loaded.
	public function compare(patching:Bool) {
		if (prev == null) return;
		for (path => names in cur.files) {
			var was = prev.files.get(path);
			if (was != null && was.join(",") != names.join(",")) reasons.push(path + ": its exports changed");
		}
		if (patching) for (p in cur.runtime) if (!prev.runtime.contains(p)) reasons.push("the runtime's " + p + " is new");
	}

	public var first(get, never):Bool;

	function get_first() return prev == null;

	public var reload(get, never):Null<String>;

	function get_reload() return reasons.length == 0 ? null : reasons.join("; ");

	public function patchPath():String return DIR + "/" + cur.seq + ".js";

	public function save(patch:Null<String>) {
		if (prev != null && reload == null) {
			// Keep files and runtime as loaded. New files keep their current entry.
			for (path => names in prev.files) cur.files.set(path, names);
			cur.runtime = prev.runtime;
			cur.patch = patch;
		} else if (prev != null) cur.reload = reload;
		sys.io.File.saveContent(Path.join([dir, RECORD]), Json.stringify(cur, null, "\t"));
	}
}
