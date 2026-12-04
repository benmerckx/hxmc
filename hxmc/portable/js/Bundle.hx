package js;

// Code splitting for hxmc's JavaScript generator. See docs/js.md.
// `Bundle.split(name, () -> ...)` runs the initializer once the split's file is loaded.
// With other generators this fallback runs it a microtask later, so the program behaves the same.
class Bundle {
	static final p:js.lib.Promise<Int> = js.lib.Promise.resolve(42);

	// Overrides where split files are loaded from. Defaults to js.chunk.base or the main file's URL.
	public static var base:Null<String> = null;

	// Named `import` in the output (a Haxe keyword). Replace it to, for example, retry failed loads,
	// which a browser's `import()` does not do.
	@:keep @:native("import") public static dynamic function importModule(url:String):js.lib.Promise<Dynamic>
		return js.Syntax.code("import({0})", url);

	public static function split<T>(name:String, init:() -> T):js.lib.Promise<T> {
		return p.then(_ -> init());
	}
}
