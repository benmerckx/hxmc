// untyped code's values in TypeScript's output: what an untyped global returns, which TypeScript has a type of its own
// for (`void`, where Haxe has an Int), cast; a meta-property's member, `new.target.name`, untyped code's path
// ts: import { Untyped } from "./Untyped.ts";
// ts: export { Untyped };
// ts output has: (new.target as any).name
// ts output has: (queueMicrotask(
class Made {
	public var by:String;

	public function new() by = js.Syntax.code("new.target.name");
}

class Untyped {
	static function main() {
		var r:Int = untyped queueMicrotask(() -> {});
		trace(r == null, new Made().by != null);
	}
}
