// hxmc.NativeGc.setMinorKb, natively and on wasm32: from the next
// collection the nursery has the size asked for (32 MB here, fewer minor
// collections for as much allocated), and after setMinorKb(0) it follows
// what survives again; RT_MINOR_KB wins over it.
class GcMinorKb {
	static var sink:Array<Int>;

	// minor collections over about 170 MB of short-lived arrays
	static function churn():Int {
		var c0 = hxmc.GcStats.minorCollections();
		for (i in 0...200000)
			sink = [for (j in 0...100) j + i];
		return hxmc.GcStats.minorCollections() - c0;
	}

	static function main() {
		var fixed = Sys.getEnv("RT_MINOR_KB") != null;
		var small = churn();
		hxmc.NativeGc.setMinorKb(32 << 10);
		churn();
		var big = churn();
		Sys.println("fewer: " + (fixed || big * 3 < small));
		hxmc.NativeGc.setMinorKb(0);
		churn();
		var back = churn();
		Sys.println("back: " + (fixed || back > big));
		Sys.println("kept: " + sink[99]);
	}
}
