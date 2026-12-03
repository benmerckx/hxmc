// An interpreter-style loop over Array<Dynamic>: a stack machine whose
// instructions are Dynamic values (an Int or Float pushes itself, a String
// is an operator, a Bool swaps the top two values), dispatching on each
// value's type and doing arithmetic on Dynamic numbers, as dynamic
// languages' interpreters, JSON-like data and visitors do. The time per
// instruction. Not a corpus case (times vary); built and run by hand:
//   bin/hxmc/hxmc -cp hxmc/test/micro -main DynInterpBench -cp bin/hxmc/std --custom-target hxmc=bin/dyninterp
//   bin/dyninterp [rounds] [kind]    (default 2000000 rounds, every kind)
// kind: dispatch (the type tests of each instruction only), interp (the
// whole machine: tests, Dynamic arithmetic, the Float results stored in a
// Dynamic array), words (interp with its numbers as tagged words: Words),
// sum and sumwords (one Float addition per instruction, its result a
// Dynamic, or a word), env and envwords (the same, its result stored in an
// environment of 1024 slots that lives long: the old space's barrier, and
// the boxes each minor collection copies).
// What the word kinds measure, and the opt-in type proposed from them:
// docs/plans/dynamic-words.md.
// macOS arm64, ns per instruction, the least of 7 interleaved runs, before
// the basic types' tests inline (hx_is: Dyn.isOf) -> after (MirBuild.isBasic):
//   dispatch 7.98 -> 1.81, interp 25.5 -> 18.6
import hxmc.rt.Tagged;

class DynInterpBench {
	static function main() {
		var args = Sys.args();
		var rounds = args.length > 0 ? Std.parseInt(args[0]) : 2000000;
		var kinds = args.length > 1 ? [args[1]] : ["dispatch", "interp", "words", "sum", "sumwords", "env", "envwords"];
		// ((x * 3 + 1.25) - x / 2) * 0.5 + i, the operands pushed as they come
		var prog:Array<Dynamic> = ["x", 3, "*", 1.25, "+", "x", 2, "/", "-", 0.5, "*", "i", "+", true, "-", 7, "%", 1, "+"];
		for (k in kinds) {
			var t0 = Sys.time();
			var r:Dynamic = switch k {
				case "dispatch": dispatch(prog, rounds);
				case "interp": interp(prog, rounds);
				case "words": Words.box(Words.interp(prog, rounds));
				case "sum": sum(prog, rounds);
				case "sumwords": Words.box(Words.sum(prog, rounds));
				case "env": env(prog, rounds);
				case "envwords": Words.box(Words.env(prog, rounds));
				case _: throw "kind: dispatch, interp, words, sum, sumwords, env, envwords";
			}
			var dt = Sys.time() - t0;
			Sys.println(k + ": " + Math.round(dt * 1e9 / (rounds * prog.length) * 100) / 100 + " ns/instruction (" + r + ")");
		}
	}

	// a Dynamic Float accumulated, one addition per instruction: the box
	// each result takes, alone
	static function sum(prog:Array<Dynamic>, rounds:Int):Dynamic {
		var acc:Dynamic = 0.5;
		for (r in 0...rounds)
			for (ins in prog) {
				acc = (acc : Float) + 0.25;
				if (acc > 1e6) acc = 0.5;
			}
		return acc;
	}

	static function env(prog:Array<Dynamic>, rounds:Int):Dynamic {
		var e:Array<Dynamic> = [for (i in 0...1024) i + 0.5];
		var k = 0;
		for (r in 0...rounds)
			for (ins in prog) {
				var v:Float = e[(k + 1) & 1023];
				e[k & 1023] = v > 1e6 ? 0.5 : v + 0.25;
				k++;
			}
		return e[0];
	}

	static function dispatch(prog:Array<Dynamic>, rounds:Int):Int {
		var n = 0;
		for (r in 0...rounds)
			for (ins in prog) {
				if (Std.isOfType(ins, Int)) n += 1;
				else if (Std.isOfType(ins, Float)) n += 2;
				else if (Std.isOfType(ins, String)) n += 3;
				else if (Std.isOfType(ins, Bool)) n += 4;
			}
		return n;
	}

	static function interp(prog:Array<Dynamic>, rounds:Int):Dynamic {
		var stack:Array<Dynamic> = [for (_ in 0...16) null];
		var acc:Dynamic = 0;
		var x:Dynamic = 1.5;
		for (r in 0...rounds) {
			var sp = 0;
			for (ins in prog) {
				if (Std.isOfType(ins, Int) || Std.isOfType(ins, Float)) {
					stack[sp++] = ins;
				} else if (Std.isOfType(ins, String)) {
					switch (ins : String) {
						case "x":
							stack[sp++] = x;
						case "i":
							stack[sp++] = r & 1023;
						case op:
							var b = stack[--sp], a = stack[--sp];
							stack[sp++] = arith(op, a, b);
					}
				} else if (Std.isOfType(ins, Bool)) {
					var t = stack[sp - 1];
					stack[sp - 1] = stack[sp - 2];
					stack[sp - 2] = t;
				}
			}
			acc = arith("+", acc, stack[0]);
			if (Std.isOfType(acc, Float) && acc > 1e6) acc = 0;
		}
		return acc;
	}

	static function arith(op:String, a:Dynamic, b:Dynamic):Dynamic {
		if (Std.isOfType(a, Int) && Std.isOfType(b, Int)) {
			var x:Int = a, y:Int = b;
			return switch op {
				case "+": x + y;
				case "-": x - y;
				case "*": x * y;
				case "/": x / y;
				case "%": x % y;
				case _: throw op;
			}
		}
		var x:Float = a, y:Float = b;
		return switch op {
			case "+": x + y;
			case "-": x - y;
			case "*": x * y;
			case "/": x / y;
			case "%": x % y;
			case _: throw op;
		}
	}
}

// interp with its numbers as tagged words (hxmc.rt.Tagged's encoding) in
// 64-bit integers, not boxes: what Dynamic, or an opt-in type, holding Int
// and Float values unboxed would give this loop. Numbers only: a word that
// is a reference would need a slot the collector scans, which an Int64
// array is not
@:access(hxmc.rt.Tagged)
class Words {
	public static function interp(prog:Array<Dynamic>, rounds:Int):hxmc.I64 {
		var stack = new haxe.ds.Vector<hxmc.I64>(16);
		var acc = Tagged.ofInt(0);
		var x = Tagged.ofFloat(1.5);
		for (r in 0...rounds) {
			var sp = 0;
			for (ins in prog) {
				if (Std.isOfType(ins, Int)) {
					stack[sp++] = Tagged.ofInt(ins);
				} else if (Std.isOfType(ins, Float)) {
					stack[sp++] = Tagged.ofFloat(ins);
				} else if (Std.isOfType(ins, String)) {
					switch (ins : String) {
						case "x":
							stack[sp++] = x;
						case "i":
							stack[sp++] = Tagged.ofInt(r & 1023);
						case op:
							var b = stack[--sp], a = stack[--sp];
							stack[sp++] = arith(op, a, b);
					}
				} else if (Std.isOfType(ins, Bool)) {
					var t = stack[sp - 1];
					stack[sp - 1] = stack[sp - 2];
					stack[sp - 2] = t;
				}
			}
			acc = arith("+", acc, stack[0]);
			if (num(acc) > 1e6) acc = Tagged.ofInt(0);
		}
		return acc;
	}

	public static function sum(prog:Array<Dynamic>, rounds:Int):hxmc.I64 {
		var acc = Tagged.ofFloat(0.5);
		for (r in 0...rounds)
			for (ins in prog) {
				acc = Tagged.ofFloat(num(acc) + 0.25);
				if (num(acc) > 1e6) acc = Tagged.ofFloat(0.5);
			}
		return acc;
	}

	public static function env(prog:Array<Dynamic>, rounds:Int):hxmc.I64 {
		var e = new haxe.ds.Vector<hxmc.I64>(1024);
		for (i in 0...1024)
			e[i] = Tagged.ofFloat(i + 0.5);
		var k = 0;
		for (r in 0...rounds)
			for (ins in prog) {
				var v = num(e[(k + 1) & 1023]);
				e[k & 1023] = Tagged.ofFloat(v > 1e6 ? 0.5 : v + 0.25);
				k++;
			}
		return e[0];
	}

	static function arith(op:String, a:hxmc.I64, b:hxmc.I64):hxmc.I64 {
		// (as Std.isOfType(v, Int) of Dynamic: a whole Float in range too)
		if (isInt(a) && isInt(b)) {
			var x = Std.int(num(a)), y = Std.int(num(b));
			return switch op {
				case "+": Tagged.ofInt(x + y);
				case "-": Tagged.ofInt(x - y);
				case "*": Tagged.ofInt(x * y);
				case "/": Tagged.ofFloat(x / y);
				case "%": Tagged.ofInt(x % y);
				case _: throw op;
			}
		}
		var x = num(a), y = num(b);
		return Tagged.ofFloat(switch op {
			case "+": x + y;
			case "-": x - y;
			case "*": x * y;
			case "/": x / y;
			case "%": x % y;
			case _: throw op;
		});
	}

	static inline function isInt(w:hxmc.I64):Bool {
		if (Tagged.isInt(w)) return true;
		var f = Tagged.floatOf(w);
		return Math.abs(f) < 2147483648.0 && Std.int(f) == f;
	}

	static inline function num(w:hxmc.I64):Float
		return Tagged.isInt(w) ? Tagged.intOf(w) : Tagged.floatOf(w);

	public static function box(w:hxmc.I64):Dynamic
		return Tagged.isInt(w) ? (Tagged.intOf(w) : Dynamic) : (Tagged.floatOf(w) : Dynamic);
}
