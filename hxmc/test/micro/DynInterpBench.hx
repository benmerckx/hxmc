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
// Dynamic array).
// macOS arm64, ns per instruction, the least of 7 interleaved runs, before
// the basic types' tests inline (hx_is: Dyn.isOf) -> after (MirBuild.isBasic):
//   dispatch 7.98 -> 1.81, interp 25.5 -> 18.6
class DynInterpBench {
	static function main() {
		var args = Sys.args();
		var rounds = args.length > 0 ? Std.parseInt(args[0]) : 2000000;
		var kinds = args.length > 1 ? [args[1]] : ["dispatch", "interp"];
		// ((x * 3 + 1.25) - x / 2) * 0.5 + i, the operands pushed as they come
		var prog:Array<Dynamic> = ["x", 3, "*", 1.25, "+", "x", 2, "/", "-", 0.5, "*", "i", "+", true, "-", 7, "%", 1, "+"];
		for (k in kinds) {
			var t0 = Sys.time();
			var r:Dynamic = switch k {
				case "dispatch": dispatch(prog, rounds);
				case "interp": interp(prog, rounds);
				case _: throw "kind: dispatch, interp";
			}
			var dt = Sys.time() - t0;
			Sys.println(k + ": " + Math.round(dt * 1e9 / (rounds * prog.length) * 100) / 100 + " ns/instruction (" + r + ")");
		}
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
