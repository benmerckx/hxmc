package hxmc.es;

import core.Define;
import core.Error;

// What the generator is asked to do (docs/js.md), read from the defines once, before typing. A combination that makes
// no sense is an error here; the rest of the generator reads only this.
@:structInit class Options {
	public final layout:Layout;
	// null: -D js.properties=off
	public final properties:Null<{report:Bool}>;
	public final sourceMaps:Null<{embedded:Bool, content:Bool}>;
	public final scheduling:Scheduling;
	public final orderReport:Bool;

	// null: hxmc's generator is not asked for (no -D js.mode, no output named .ts)
	public static function parse(defines:DefineContext, file:String, debug:Bool):Null<Options> {
		inline function has(k:String) return Define.rawDefined(defines, k);
		inline function value(k:String) return Define.rawDefinedValueSafe(defines, k);
		function reject(why:String):Dynamic {
			Error.abort(why, core.Globals.nullPos);
			return null;
		}
		var ts = StringTools.endsWith(file, ".ts");
		var bundledOnly = ["js.minify", "js.minify.fields", "js.minify.fields_report", "js.chunk.hash_length", "js.chunk.base", "js.dts"];
		var mode = value("js.mode");
		if (mode == "" && !ts) return null;
		if (mode != "bundled") for (k in bundledOnly) if (has(k)) reject(k + ": only with -D js.mode=bundled");
		var layout = switch mode {
			case "bundled":
				if (ts) reject("js.mode=bundled: an output named .ts is TypeScript, which is modules only");
				var fields = !has("js.minify.fields") ? null : {
					debug: value("js.minify.fields") == "debug",
					report: has("js.minify.fields_report") ? {names: value("js.minify.fields_report") == "names"} : null
				};
				if (fields == null && has("js.minify.fields_report")) reject("js.minify.fields_report: only with -D js.minify.fields");
				var hash = has("js.chunk.hash_length") ? Std.parseInt(value("js.chunk.hash_length")) : 8;
				if (hash == null || hash < 1) reject("js.chunk.hash_length: a number of characters, not " + value("js.chunk.hash_length"));
				Bundled({
					minify: !has("js.minify") ? Off : value("js.minify") == "aside" ? Aside : On,
					fieldNames: fields,
					hashLength: hash,
					chunkBase: has("js.chunk.base") ? value("js.chunk.base") : null,
					dts: has("js.dts")
				});
			case "" | "modules": Modules(ts ? Ts : Esm);
			case "hot":
				// (a patch is JavaScript the running program imports, which TypeScript is not until compiled)
				if (ts) reject("js.mode=hot: not with an output named .ts");
				Modules(Hot);
			case m: reject("js.mode: unknown mode " + m + " (bundled, modules, hot)");
		}
		var properties = switch value("js.properties") {
			case "": {report: false};
			case "reported": {report: true};
			case "off": null;
			case p: reject("js.properties: unknown value " + p + " (off, reported)");
		}
		if (has("js.serial") && has("js.parallel")) reject("js.serial and js.parallel: one or the other");
		return {
			layout: layout,
			properties: properties,
			sourceMaps: debug || has(Define.JsSourceMap) || has(Define.SourceMap) ? {
				embedded: value(Define.SourceMap) == "inline",
				content: has(Define.SourceMapContent)
			} : null,
			scheduling: has("js.serial") ? Serial : has("js.parallel") ? Parallel : Pool,
			orderReport: has("js.order_report")
		};
	}
}

enum Layout {
	Bundled(b:Bundling);
	Modules(kind:ModuleKind);
}

typedef Bundling = {
	minify:Minify,
	fieldNames:Null<{debug:Bool, report:Null<{names:Bool}>}>,
	hashLength:Int,
	chunkBase:Null<String>,
	dts:Bool,
}

enum Minify {
	Off;
	On;
	// also `<output>.min.js`, beside the unminified output
	Aside;
}

enum ModuleKind {
	Esm;
	Ts;
	Hot;
}

enum Scheduling {
	Pool;
	Serial;
	Parallel;
}
