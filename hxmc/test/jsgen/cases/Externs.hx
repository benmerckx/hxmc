// externs of node modules (@:jsRequire), a module and an object in one: required in a
// single file, imported in modules; of an ES module (Externs.mjs): its default export, a named one, a named one's
// member, all of them (a class of statics, an enum abstract's values)
@:jsRequire("node:path")
extern class NodePath {
	static function join(a:String, b:String):String;
}

@:jsRequire("node:path", "posix")
extern class Posix {
	static function basename(p:String):String;
}

@:jsRequire("../../../../../hxmc/test/jsgen/cases/Externs.mjs", "default")
extern class Point {
	function new(x:Int);
	var x:Int;
}

@:jsRequire("../../../../../hxmc/test/jsgen/cases/Externs.mjs", "Named")
extern class Named {
	function new();
	function hi():String;
}

@:jsRequire("../../../../../hxmc/test/jsgen/cases/Externs.mjs", "Ns.Inner")
extern class Inner {
	function new();
	function hi():String;
}

@:jsRequire("../../../../../hxmc/test/jsgen/cases/Externs.mjs")
extern class Esm {
	static var A:Int;
}

@:jsRequire("../../../../../hxmc/test/jsgen/cases/Externs.mjs")
extern enum abstract Letter(Int) to Int {
	final A;
	final B;
}

class Externs {
	static function main() {
		trace(NodePath.join("a", "b"));
		trace(new Point(3).x, new Named().hi(), new Inner().hi(), Esm.A, (Letter.B : Int));
		js.Bundle.split("later", () -> Posix.basename("/x/y.txt")).then(v -> trace(v));
	}
}
