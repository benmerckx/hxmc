// externs of an ES module (JsImport.mjs, its types JsImport.d.mts) by @:js.import, as Genjs has them: its default export
// (@default), the export of the extern's name, another one by name, all of them (@star); a relative path the output's,
// as from its main file: in a module of a package (jsimport.Deep), from there; TypeScript: an extern a module names as a
// type only, imported as one
// ts output has: jsimport/Deep.ts: import type Point from "../../../../../../hxmc/test/jsgen/cases/JsImport.mjs";
// ts output has: jsimport/Deep.ts: import { Named as Hello } from "../../../../../../hxmc/test/jsgen/cases/JsImport.mjs";
// ts output has: import * as Mod from "../../../../../hxmc/test/jsgen/cases/JsImport.mjs";
// ts: import { Deep } from "./jsimport/Deep.ts";
// ts: const s: string = Deep.show(null!);
@:js.import(@default "../../../../../hxmc/test/jsgen/cases/JsImport.mjs")
extern class Point {
	function new(x:Int);
	var x:Int;
}

@:js.import("../../../../../hxmc/test/jsgen/cases/JsImport.mjs")
extern class Named {
	function new();
	function hi():String;
}

@:js.import("../../../../../hxmc/test/jsgen/cases/JsImport.mjs", "Named")
extern class Hello {
	function new();
	function hi():String;
}

@:js.import(@star "../../../../../hxmc/test/jsgen/cases/JsImport.mjs")
extern class Mod {
	static var A:Int;
	static function twice(x:Int):Int;
}

class JsImport {
	static function main() {
		var p = new Point(3);
		trace(p.x, new Named().hi(), Mod.A, Mod.twice(21));
		trace(jsimport.Deep.hello());
		trace(jsimport.Deep.x(p));
	}
}
