// comparisons TypeScript checks: `this` with a value of a class extending its own (TypeScript's `this` is a type
// parameter, constrained to a class without the other's fields: no overlap, it says), as its class
// ts output has: Compare.ts: return d != (this as Shape);
// (and a downcast, as the class)
// ts output has: Compare.ts: return (s as Square);
// ts: import { Compare } from "./Compare.ts";
// ts: const b: boolean = Compare.run();
class Shape {
	var data:Square = null;

	public function new() {}

	public function shared():Bool {
		var d = data;
		return d != this;
	}
}

class Square extends Shape {
	public var side = 1;

	public function new() {
		super();
		data = this;
	}
}

class Compare {
	public static function run() return new Square().shared();

	static function square(s:Shape):Square return cast s;

	static function main() {
		trace(run(), new Shape().shared(), square(new Square()).side);
	}
}
