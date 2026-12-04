// @:expose, and what `-D js.dts` declares of it (`<output>.d.ts`, the bundled-dts variant: checked with tsc where JsGenCheck has
// one): an exposed class (its public API, its unexposed ancestor's, properties as JavaScript has them, `readonly` where
// only the class writes), an exposed static function and variable, under a path and at the top level
// dts has: declare namespace lib.shapes {
// dts has: class Circle {
// dts has: constructor(r: number);
// dts has: area(): number;
// dts has: readonly radius: number;
// dts has: readonly id: string;
// dts has: label: string;
// dts has: readonly kind: string;
// dts has: describe(): string;
// dts has: static unit(): lib.shapes.Circle;
// dts has: declare function makeCircle(r: number): lib.shapes.Circle;
// dts has: let version: string;
// dts has: perimeter(): HxTypes.Length;
// dts has: const brand: unique symbol;
// dts has: type Length = number & { readonly [HxTypes.brand]: { readonly "Length": number } };
// output has: $hx.expose("Exposed.greet",
// output has: $hx.expose("lib.b",
// (modules: the entry exports them under the last part of their path, a static's value once the program has loaded)
// modules output has: export { Circle } from "./Exposed.js";
// modules output has: export { greet } from "./Exposed.js";
// modules output has: export { b } from "./Exposed.js";
// modules output has: export const makeCircle = Circle.make;
// modules output has: export const version = Circle.version;
// modules output lacks: $hx.expose
// ts: import { Circle, greet, b, makeCircle, version } from "./main.ts";
// ts: const c: Circle = Circle.unit();
// ts: const s: string = greet() + b + c.describe() + version + makeCircle(2).area();
// dts lacks: get_kind
// dts lacks: secret
class Shape {
	public final id:String;
	public var label(get, set):String;
	public var kind(get, never):String;

	var name = "shape";

	public function new(id:String) {
		this.id = id;
	}

	function get_label() return name;

	function set_label(v:String) return name = v;

	function get_kind() return "shape";

	public function describe() return kind + " " + label;
}

@:expose("lib.shapes.Circle")
class Circle extends Shape {
	public var radius(default, null):Float;

	var secret = 42;

	public function new(r:Float) {
		super("c" + r);
		radius = r;
	}

	public function area() return Math.PI * radius * radius;

	public function perimeter():Length return new Length(2 * Math.PI * radius);

	public static function unit() return new Circle(1);

	@:expose("makeCircle") static function make(r:Float) return new Circle(r);

	@:expose("lib.version") static var version = "1.0";
}

// (an abstract its API names: a type of its own, branded, under HxTypes)
abstract Length(Float) to Float {
	public inline function new(v:Float) this = v;
}

// (module-level: under the module's path or the one given; read by nothing, the minifier names them too)
@:expose function greet() return "hi";

@:expose("lib.b") final b = "c";

class Exposed {
	static function main() {
		var c = Circle.unit();
		c.label = "one";
		var p:Float = c.perimeter();
		trace(c.describe(), c.id, c.radius, c.area() > 3, p > 6);
	}
}
