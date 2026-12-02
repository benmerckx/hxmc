// define: hxmc.gc=low-latency
import hxmc.NativeGc;
import hxmc.foreign.ForeignKind;
import hxmc.unsafe.*;
import ForeignKinds.FO;
import ForeignKinds.Peer;

// Foreign peers the native side takes back while a major collection marks,
// with the low-latency collector (docs/plans/low-latency-gc.md): whether a
// peer is a root is decided at the cycle's end too, not only at its start
// (ForeignKinds.c's objects, ForeignKinds' kind C: toggle notifications)
class ForeignPeersLow {
	static var live:Array<Array<Int>>;
	static var junk:haxe.io.Bytes;

	static function pair(k:ForeignKind, id:Int):Int {
		var o = FO.fo_new(id);
		var i = k.pair(new Peer("p" + id), o);
		FO.fo_set_peer(o, i);
		return i;
	}

	// a cycle on, started by majorSlice once the old space has grown
	static function startCycle():Bool {
		for (_ in 0...100) {
			junk = haxe.io.Bytes.alloc(4 << 20);
			if (NativeGc.majorSlice(1) != 0) return true;
		}
		return false;
	}

	static function main() {
		var c = @:privateAccess ForeignKinds.kind(Mem.cstr("c"), ForeignKind.TOGGLE_NOTIFY, true, false);
		// (old objects enough that a slice of a microsecond leaves the cycle on)
		live = [for (i in 0...100000) [i]];
		var ids = [for (i in 0...20) pair(c, 500 + i)];
		for (i in ids)
			ForeignKind.toggle(i, true);
		NativeGc.collect(true);
		var started = 0, kept = 0;
		for (round in 0...5) {
			// not roots as the cycle starts, then taken back by the native side
			for (i in ids)
				ForeignKind.toggle(i, false);
			if (startCycle()) started++;
			for (i in ids)
				ForeignKind.toggle(i, true);
			while (NativeGc.majorSlice(100000) != 0) {}
			for (i in ids)
				if (c.peer(i) != null) kept++;
		}
		Sys.println('cycles started: $started, peers kept: $kept of ${5 * ids.length}');
		Sys.println('a peer: ${(c.peer(ids[0]) : Peer).name}, live natively ${FO.fo_live()}');
		for (i in ids)
			ForeignKind.toggle(i, false);
		NativeGc.collect(true);
		var gone = [for (i in ids) if (c.peer(i) == null) i].length;
		Sys.println('let go: $gone gone, live natively ${FO.fo_live()}, ${live.length} arrays');
	}
}
