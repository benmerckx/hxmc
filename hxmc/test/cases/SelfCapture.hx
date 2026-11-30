// A local that a closure in its own initializer captures: Haxe's analyzer
// makes `var f = function() ... f() ...` of `var f; f = function() ...
// f() ...`, so the closure is made before the local holds it (it is boxed,
// and the closure stored in the box after). Each prints what it computes.
class SelfCapture {
	static function countdown() {
		var out = [];
		var m:Int->Void;
		m = n -> {
			out.push(n);
			if (n > 0) m(n - 1);
		};
		m(3);
		Sys.println("countdown " + out.join(","));
	}

	// in a closure, capturing that closure's argument too
	static function nested() {
		var out = [];
		[1, 2].map(k -> {
			var m:Int->Void;
			m = n -> {
				out.push(n * k);
				if (n > 0) m(n - 1);
			};
			m(2);
			return 0;
		});
		Sys.println("nested " + out.join(","));
	}

	// assigned again later: the closures see the new value
	static function reassigned() {
		var m:Int->Int;
		m = n -> n > 0 ? m(n - 1) + 1 : 0;
		var a = m(3);
		var old = m;
		m = n -> old(n) * 10;
		Sys.println("reassigned " + a + " " + m(3));
	}

	// one per iteration, kept and called after the loop
	static function perIteration() {
		var fs:Array<Int->Int> = [];
		for (i in 0...3) {
			var f:Int->Int;
			f = n -> n == 0 ? i : f(n - 1) + 100;
			fs.push(f);
		}
		Sys.println("perIteration " + [for (f in fs) f(2)].join(","));
	}

	// a tree walked by a recursive closure, as hx2go walks typed expressions
	static function walk() {
		var tree:Array<Dynamic> = [([1, ([2, 3] : Array<Dynamic>)] : Array<Dynamic>), [4], 5];
		var sum = 0;
		var visit:Dynamic->Void;
		visit = (x:Dynamic) -> {
			if (Std.isOfType(x, Array)) for (y in (x : Array<Dynamic>)) visit(y) else sum += x;
		};
		visit(tree);
		Sys.println("walk " + sum);
	}

	static function main() {
		countdown();
		nested();
		reassigned();
		perIteration();
		walk();
	}
}
