import hxmc.LinkCore;
import hxmc.Obj;

// arm64 code past b's and bl's reach (LinkCore.islands): a call across 128 MB
// goes through a veneer in the island after its span, whose adrp and add
// reach the target; a call within reach and small code are as before.
class A64IslandCheck extends LinkCore {
	static function check(ok:Bool, what:String) {
		if (!ok) throw "AArch64 islands: " + what;
	}

	// a section with one function: bl `callee` (then ret)
	static function caller(o:Obj, name:String, callee:Symbol):Section {
		var s = o.section(name, Text, 4);
		var f = o.sym(name + "_f");
		f.section = s;
		s.relocs.push(new Reloc(0, RA64Call26, callee, 0));
		s.buf.u32(0x94000000);
		s.buf.u32(0xD65F03C0);
		return s;
	}

	// where the bl at `at` in `s` goes
	function blTarget(s:Section, at:Int):Int {
		var imm = s.buf.get32(at) & 0x3ffffff;
		if (imm >= 1 << 25) imm -= 1 << 26;
		return addr.get(s) + at + imm * 4;
	}

	// what the veneer at `p` (adrp x16; add x16, x16; br x16) branches to
	function veneerTarget(s:Section, at:Int):Int {
		var adrp = s.buf.get32(at), add = s.buf.get32(at + 4);
		check(adrp & 0x9f00001f == 0x90000010 && add & 0xffc003ff == 0x91000210 && s.buf.get32(at + 8) == 0xD61F0200, "not a veneer");
		var pages = ((adrp >> 29) & 3) | (((adrp >> 5) & 0x7ffff) << 2);
		if (pages >= 1 << 20) pages -= 1 << 21;
		var page = ((addr.get(s) + at) & ~0xfff) + pages * 4096;
		return page + ((add >> 10) & 0xfff);
	}

	function new(o:Obj) {
		super([o], true);
		resolve();
		symAddr = s -> {
			var t = target(s);
			addr.get(t.section) + t.offset;
		};
	}

	public static function run() {
		// small code: no islands
		var o = new Obj();
		var near = o.sym("near_f");
		var small = [caller(o, "near", near)];
		var l = new A64IslandCheck(o);
		check(l.islands(small) == small, "small code got islands");
		// a call over 128 MB and one back
		o = new Obj();
		var far = o.sym("far_f");
		var first = caller(o, "first", far);
		var pad = o.section("pad", Text, 4);
		pad.buf.zeros((1 << 27) + (1 << 20));
		var last = caller(o, "far", o.sym("first_f"));
		l = new A64IslandCheck(o);
		var text = l.islands([first, pad, last]);
		check(text.length == 5 && text[1] != pad && text[4] != last, "islands not after the spans of the far calls");
		l.place(text, 0);
		for (s in text)
			l.applyRelocs(s);
		var v = l.blTarget(first, 0);
		check(v == l.addr.get(text[1]), "the call does not go to its island");
		check(l.veneerTarget(text[1], 0) == l.addr.get(last), "the veneer does not reach the target");
		v = l.blTarget(last, 0);
		check(v == l.addr.get(text[4]), "the call back does not go to its island");
		check(l.veneerTarget(text[4], 0) == l.addr.get(first), "the veneer back does not reach the target");
		Sys.println("AArch64 islands: ok");
	}
}
