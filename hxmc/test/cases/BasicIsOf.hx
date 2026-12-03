// Std.isOfType, Std.downcast, cast and catch with a basic type (Int, Float,
// Bool, String, Array, Date): hx_is expanded inline (MirBuild.isBasic, a
// comparison of the type index), an Int's test of a Float's box by the
// runtime (a whole Float within Int's range is an Int). Null is none of
// them; a one-byte string and a UTF-16 one are both Strings.
class Point {
	public var x = 1;

	public function new() {}
}

enum Shape {
	Dot;
}

class BasicIsOf {
	static function kinds(v:Dynamic):String {
		return [
			Std.isOfType(v, Int), Std.isOfType(v, Float), Std.isOfType(v, Bool), Std.isOfType(v, String), Std.isOfType(v, Array),
			Std.isOfType(v, Date), Std.isOfType(v, Dynamic)
		].map(b -> b ? "1" : "0").join("");
	}

	static function downcasts(v:Dynamic):String {
		var s:Null<String> = Std.downcast(v, String);
		var a:Null<Array<Dynamic>> = Std.downcast(v, Array);
		return (s == null ? "-" : s) + " " + (a == null ? "-" : "" + a.length);
	}

	static function casts(v:Dynamic):String {
		var r = [];
		for (k in 0...4)
			try {
				var c:Dynamic = switch k {
					case 0: cast(v, Int);
					case 1: cast(v, Float);
					case 2: cast(v, Bool);
					case _: cast(v, String);
				}
				r.push(c == null ? "n" : "y");
			} catch (e:Dynamic) {
				r.push("x");
			}
		return r.join("");
	}

	static function caught(v:Dynamic):String {
		try {
			throw v;
		} catch (i:Int) {
			return "Int " + i;
		} catch (f:Float) {
			return "Float " + f;
		} catch (s:String) {
			return "String " + s;
		} catch (b:Bool) {
			return "Bool " + b;
		} catch (e:Dynamic) {
			return "other";
		}
	}

	// a type parameter's value: tested as its word (hx_tag_is), not through
	// a box
	static function generic<T>(v:T):String
		return (Std.isOfType(v, Int) ? "I" : "-") + (Std.isOfType(v, Float) ? "F" : "-") + (Std.isOfType(v, String) ? "S" : "-");

	static function main() {
		var values:Array<Dynamic> = [
			null, 0, 5, -7, 1000000, 2147483647, 3.0, -0.0, 2.5, 1e300, Math.NaN, Math.POSITIVE_INFINITY, 2147483648.0, -2147483648.0, true,
			false, "", "str", "☃", [], [1, 2], Date.fromTime(0), {x: 1}, new Point(), Dot, Point, function() {}
		];
		for (v in values)
			trace(kinds(v) + " " + downcasts(v) + " " + casts(v) + " " + caught(v));
		// typed values, converted to Dynamic for the test
		var i = 3, f = 4.0, g = 4.5, b = true, s = "s";
		trace([Std.isOfType(i, Int), Std.isOfType(i, Float), Std.isOfType(f, Int), Std.isOfType(g, Int), Std.isOfType(b, Bool), Std.isOfType(s, String)]);
		var n:Null<Int> = null, m:Null<Float> = 2.0;
		trace([Std.isOfType(n, Int), Std.isOfType(m, Int), Std.isOfType(m, Float)]);
		trace(generic(1) + " " + generic(1.5) + " " + generic(2.0) + " " + generic("s") + " " + generic(null));
		// the tested value evaluated once
		var k = 0;
		function next():Dynamic
			return values[k++];
		var hits = 0;
		for (_ in 0...values.length)
			if (Std.isOfType(next(), String)) hits++;
		trace(hits + " " + k);
	}
}
