// an interface's properties in TypeScript's output: their accessors, `get` where one reads, `set` where it writes (a
// getter alone: read-only); an optional one as a variable (an accessor is not optional)
// ts output has: get area(): number;
// ts output has: get size(): number;
// ts output has: set size(v: number);
// ts output has: label?: string
// ts: import type { Shape } from "./Accessors.ts";
// ts: declare const s: Shape;
// ts: const a: number = s.area + s.size;
// ts: s.size = a;
// ts: // @ts-expect-error
// ts: s.area = a;
interface Shape {
	var area(get, never):Float;
	var size(get, set):Float;
	@:optional var label(get, never):String;
}

class Square implements Shape {
	public var area(get, never):Float;
	public var size(get, set):Float;
	public var label(get, never):String;

	var side:Float;

	public function new(side) this.side = side;

	function get_area() return side * side;

	function get_size() return side;

	function set_size(v) return side = v;

	function get_label() return "square";
}

class Accessors {
	static function main() {
		var s:Shape = new Square(2);
		trace(s.area);
		s.size = 3;
		trace(s.area + " " + s.label);
	}
}
