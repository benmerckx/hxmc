// comparisons TypeScript checks: `this` with a value of a class extending its own (TypeScript's `this` is a type
// parameter, constrained to a class without the other's fields: no overlap, it says), as its class
// ts output has: Compare.ts: return d != (this as Shape);
// (and a downcast, as the class)
// ts output has: Compare.ts: return (s as Square);
// (a test of a field where a test of it holds (the matcher's switch, an if here), the field changed since by a method:
// TypeScript has it as the outer value still, the inner test of no overlap: as `any`)
// ts output has: Compare.ts: if ((this.token as any) == (1 as any)) {
// ts output has: Compare.ts: switch ((this.token as any)) {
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

class Reader {
	var token = 0;

	public function new() {}

	function next() token++;

	public function read():String {
		switch token {
			case 0:
				next();
				switch token {
					case 1: return "one";
					case _: return "other";
				}
			case _: return "rest";
		}
	}

	public function readSwitch():String {
		switch token {
			case 0 | 5:
				next();
				switch token {
					case 1: return "one";
					case 2: return "two";
					case 3: return "three";
					case _: return "other";
				}
			case 1: return "1";
			case 2: return "2";
			case _: return "rest";
		}
	}
}

class Compare {
	public static function run() return new Square().shared();

	static function square(s:Shape):Square return cast s;

	static function main() {
		trace(run(), new Shape().shared(), square(new Square()).side, new Reader().read(), new Reader().readSwitch());
	}
}
