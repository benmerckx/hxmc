package hxmc.unsafe;

import hxmc.rt.Repr;
import hxmc.rt.Str;

// Haxe strings as UTF-16 units outside the GC heap, for the APIs that speak
// UTF-16 (CFString, COM's wide strings and BSTRs, JNI's jstring): a string
// copied out to memory the caller owns, or made of the units there. Unit for
// unit, never through UTF-8, so a lone surrogate survives. A string keeps a
// byte per unit where every unit fits (Latin-1, hxmc.rt.Str), so either side
// may come in that width too: isLatin1 / copyLatin1, ofLatin1. Every
// function copies: no address in the GC heap reaches the caller.
@:access(hxmc.rt.Str)
class Utf16 {
	// whether every unit of s is below 0x100 (copyLatin1 takes it); a string
	// may also have such units only and still be false (wider than it needs)
	public static inline function isLatin1(s:String):Bool
		return Str.isOne(s);

	// the s.length units of s at p, two bytes each, without a terminator
	@:hxmc.unsafe public static function copyUnits(s:String, p:Ptr):Void {
		var n = Str.len(s);
		if (n == 0) return;
		if (Str.isOne(s)) {
			var c:Ptr = Str.chars1(s);
			for (i in 0...n)
				Mem.setI16(p, 2 * i, Mem.getU8(c, i));
		} else LibC.memcpy(p, Str.chars2(s), (2 * n : I64));
	}

	// the s.length units of s at p, a byte each, without a terminator (s isLatin1)
	@:hxmc.unsafe(gc) public static function copyLatin1(s:String, p:Ptr):Void {
		if (!Str.isOne(s)) throw "Utf16.copyLatin1: a string with a unit above 0xFF";
		var n = Str.len(s);
		if (n > 0) LibC.memcpy(p, Str.chars1(s), (n : I64));
	}

	// the string of the n units at p (two bytes each)
	@:hxmc.unsafe(gc) public static function ofUnits(p:Ptr, n:Int):String {
		var r = Str.make2(n);
		if (n > 0) LibC.memcpy(Str.chars2(r), p, (2 * n : I64));
		return Repr.fitsOne(Str.chars2(r), 0, n) ? Str.range(r, 0, n) : r;
	}

	// the string of the n Latin-1 units at p (a byte each)
	@:hxmc.unsafe(gc) public static function ofLatin1(p:Ptr, n:Int):String {
		var r = Str.make1(n);
		if (n > 0) LibC.memcpy(Str.chars1(r), p, (n : I64));
		return r;
	}
}
