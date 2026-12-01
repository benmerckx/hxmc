package hxmc.es;

import core.Define;
import core.Error;

// What the generator is asked to do (docs/js.md), read from the defines once, before typing: a combination that makes
// no sense is an error there, and the rest of the generator reads only this.
@:structInit class Options {
	public final layout:Layout;
	// -D hxmc.js.properties (=off: none): properties as JavaScript's accessors; _report: which, and why not
	public final properties:Null<{report:Bool}>;
	// --debug, -D js-source-map, -D source-map (=inline: embedded in the files), -D source-map-content: the sources in them too
	public final sourceMaps:Null<{embedded:Bool, content:Bool}>;
	public final scheduling:Scheduling;
	// -D hxmc.js.order_report: the modules' order and the statics' places, and why
	public final orderReport:Bool;

	// the options, or null without -D hxmc.js
	public static function parse(defines:DefineContext, file:String, debug:Bool):Null<Options> {
		inline function has(k:String) return Define.rawDefined(defines, k);
		inline function value(k:String) return Define.rawDefinedValueSafe(defines, k);
		function reject(why:String):Dynamic {
			Error.abort(why, core.Globals.nullPos);
			return null;
		}
		var ts = StringTools.endsWith(file, ".ts");
		var bundledOnly = ["hxmc.js.minify", "hxmc.js.minify.fields", "hxmc.js.hash_length", "hxmc.js.chunk_base", "dts"];
		var layout = switch value("hxmc.js") {
			case "": return null;
			case "es":
				if (ts) reject("hxmc.js=es: TypeScript's output (an output named .ts) is es-modules's");
				if (has("hxmc.js.hot")) reject("hxmc.js.hot: es-modules's (-D hxmc.js=es-modules)");
				var fields = !has("hxmc.js.minify.fields") ? null : {
					debug: value("hxmc.js.minify.fields") == "debug",
					report: has("hxmc.js.minify.fields_report") ? {names: value("hxmc.js.minify.fields_report") == "names"} : null
				};
				if (fields == null && has("hxmc.js.minify.fields_report")) reject("hxmc.js.minify.fields_report: of -D hxmc.js.minify.fields");
				var hash = has("hxmc.js.hash_length") ? Std.parseInt(value("hxmc.js.hash_length")) : 8;
				if (hash == null || hash < 1) reject("hxmc.js.hash_length: a number of characters, not " + value("hxmc.js.hash_length"));
				Bundled({
					minify: !has("hxmc.js.minify") ? Off : value("hxmc.js.minify") == "aside" ? Aside : On,
					fieldNames: fields,
					hashLength: hash,
					chunkBase: has("hxmc.js.chunk_base") ? value("hxmc.js.chunk_base") : null,
					dts: has("dts")
				});
			case "es-modules":
				// (a bundler minifies modules, and their fields are what other modules import; the splits are import()s, the
				// declarations TypeScript's output's)
				for (k in bundledOnly) if (has(k)) reject(k + ": the bundled output's (-D hxmc.js=es), not es-modules's");
				if (has("hxmc.js.hot")) {
					// (a patch is JavaScript the running program imports, which TypeScript's output is not until compiled)
					if (ts) reject("hxmc.js.hot: not with TypeScript's output (an output named .ts)");
					Modules(Hot);
				} else Modules(ts ? Ts : Esm);
			case m: reject("hxmc.js: unknown mode " + m + " (es, es-modules)");
		}
		var properties = value("hxmc.js.properties") == "off" ? null : {report: has("hxmc.js.properties_report")};
		if (properties == null && has("hxmc.js.properties_report")) reject("hxmc.js.properties_report: not with -D hxmc.js.properties=off");
		if (has("hxmc.js.serial") && has("hxmc.js.parallel")) reject("hxmc.js.serial and hxmc.js.parallel: one or the other");
		return {
			layout: layout,
			properties: properties,
			sourceMaps: debug || has(Define.JsSourceMap) || has(Define.SourceMap) ? {
				embedded: value(Define.SourceMap) == "inline",
				content: has(Define.SourceMapContent)
			} : null,
			scheduling: has("hxmc.js.serial") ? Serial : has("hxmc.js.parallel") ? Parallel : Pool,
			orderReport: has("hxmc.js.order_report")
		};
	}
}

// -D hxmc.js=es: a file, and one per split; -D hxmc.js=es-modules: an ES module per Haxe module
enum Layout {
	Bundled(b:Bundling);
	Modules(kind:ModuleKind);
}

typedef Bundling = {
	// -D hxmc.js.minify (=aside: also `<output>.min.js`)
	minify:Minify,
	// -D hxmc.js.minify.fields (=debug: readable names); _report (=names: each name)
	fieldNames:Null<{debug:Bool, report:Null<{names:Bool}>}>,
	// -D hxmc.js.hash_length: of the splits' files' names
	hashLength:Int,
	// -D hxmc.js.chunk_base: where the splits' files are (else where the main file was loaded from)
	chunkBase:Null<String>,
	// -D dts: the declarations beside the output
	dts:Bool,
}

enum Minify {
	Off;
	On;
	Aside;
}

enum ModuleKind {
	Esm;
	// an output named `.ts`
	Ts;
	// -D hxmc.js.hot: a patch of the program running, where it can be one
	Hot;
}

// the lowerings: on the compiler's pool (none with -D disable-parallelism), one after the other (-D hxmc.js.serial),
// in parallel even so (-D hxmc.js.parallel)
enum Scheduling {
	Pool;
	Serial;
	Parallel;
}
