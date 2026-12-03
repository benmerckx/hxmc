// hxmc.unsafe.Utf16: Haxe strings to UTF-16 units outside the heap and back,
// unit for unit (one-byte, two-byte, a lone surrogate, empty), and Latin-1
import hxmc.I64;
import hxmc.unsafe.*;

class Utf16Units {
	@:hxmc.unsafe(gc) static function roundTrip(s:String):String {
		var p = LibC.malloc((2 * s.length + 2 : I64));
		Utf16.copyUnits(s, p);
		var back = Utf16.ofUnits(p, s.length);
		LibC.free(p);
		return back;
	}

	@:hxmc.unsafe(gc) static function latin1(s:String):String {
		var p = LibC.malloc((s.length + 1 : I64));
		Utf16.copyLatin1(s, p);
		var back = Utf16.ofLatin1(p, s.length);
		LibC.free(p);
		return back;
	}

	@:hxmc.unsafe(gc) static function units(s:String):String {
		var p = LibC.malloc((2 * s.length + 2 : I64));
		Utf16.copyUnits(s, p);
		var out = [for (i in 0...s.length) StringTools.hex(Mem.getU16(p, 2 * i), 4)].join(" ");
		LibC.free(p);
		return out;
	}

	static function main() {
		var cases = ["", "plain", "café", "€uro", "😀 emoji", "lone " + String.fromCharCode(0xDC80) + " surrogate", [for (i in 0...300) String.fromCharCode(i)].join("")];
		for (s in cases) {
			var back = roundTrip(s);
			trace(s.length + " " + Utf16.isLatin1(s) + " " + (back == s) + " " + back.length);
		}
		trace(units("aé€😀"));
		trace(latin1("café") == "café", latin1("") == "");
		// (ofUnits narrows: units that all fit come back a byte each)
		trace(Utf16.isLatin1(roundTrip("café")));
	}
}
