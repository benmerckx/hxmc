import hxmc.NativeGc;

// The parallel collections' races (docs/hxmc.md, "The collector"): copying
// threads that reach the same object at once. Four threads share one graph
// of hubs (every node refers to a few of them, so the copying threads race
// for each hub) and each keeps its own graph of nodes, arrays of them (of
// more than Gc.SMALL_SLOTS elements: scanned in slices), strings and
// numbers' arrays, rewired at random (a deterministic generator per thread)
// while all of them allocate garbage, with a major collection every few
// rounds. Each node's fields are checked against a copy kept as indices.
// With a nursery of a megabyte or more (Tiers' lane "ParGcStress adaptive",
// RT_MINOR_KB unset) its minor and major collections copy in parallel; the
// corpus' small nursery collects serially.
class Hub {
	public var id:Int;
	public var next:Hub;
	public var name:String;

	public function new(id:Int) {
		this.id = id;
		name = "h" + id;
	}
}

class Item {
	public var id:Int;
	public var a:Item;
	public var b:Item;
	public var hub:Hub;
	public var hub2:Hub;
	public var many:Array<Item>;
	public var nums:Array<Float>;
	public var tag:String;

	public function new(id:Int, hub:Hub, hub2:Hub) {
		this.id = id;
		this.hub = hub;
		this.hub2 = hub2;
		tag = "i" + id;
		nums = [id, id + 0.5];
	}
}

class ParGcStress {
	static inline var HUBS = 64;
	static inline var N = 81920;
	static inline var GROUPS = 1280; // (of 64 items)
	static inline var WIDE = 48;
	static var hubs:Array<Hub>;

	static function work(t:Int):String {
		var seed = 4242 + 97 * t;
		inline function rnd(n:Int):Int {
			seed = (seed * 1103515245 + 12345) & 0x7FFFFFFF;
			return (seed >> 8) % n;
		}
		var items = [for (i in 0...N) new Item(i, hubs[i % HUBS], hubs[(i * 7) % HUBS])];
		var ea = [for (_ in 0...N) -1], eb = [for (_ in 0...N) -1];
		var wides = [for (_ in 0...GROUPS) [for (_ in 0...WIDE) -1]];
		var bad = 0, keep = [];
		for (round in 0...6) {
			for (step in 0...40000) {
				var i = rnd(N), j = rnd(N);
				switch rnd(8) {
					case 0 if (rnd(64) == 0):
						// a young item in i's place, its old neighbours kept
						var w = new Item(i, hubs[rnd(HUBS)], hubs[rnd(HUBS)]);
						w.a = items[i].a;
						w.b = items[i].b;
						w.many = items[i].many;
						items[i] = w;
						for (x in 0...N) {
							if (ea[x] == i) items[x].a = w;
							if (eb[x] == i) items[x].b = w;
						}
						for (g in 0...GROUPS) {
							var m = items[g << 6].many;
							if (m != null)
								for (k in 0...WIDE)
									if (wides[g][k] == i) m[k] = w;
						}
					case 1:
						items[i].a = null;
						ea[i] = -1;
					case 2 | 3:
						items[i].a = items[j];
						ea[i] = j;
					case 4 | 5:
						items[i].b = items[j];
						eb[i] = j;
					case 6:
						// an array wider than a small object's slots, shared by
						// the items of its group of 64
						var g = i >> 6, k = rnd(WIDE);
						wides[g][k] = j;
						var m = items[g << 6].many;
						if (m == null) {
							m = [for (_ in 0...WIDE) null];
							for (x in 0...64)
								items[(g << 6) + x].many = m;
						}
						m[k] = items[j];
					case _:
						items[i].hub = hubs[rnd(HUBS)];
				}
				// garbage, some of it kept a while and referring to the graph
				var g = new Item(-1, hubs[rnd(HUBS)], null);
				g.a = items[j];
				g.tag = "g" + step;
				if (step & 255 == 0) keep.push(g);
				if (keep.length > 1024) keep.shift();
			}
			for (i in 0...N) {
				var w = items[i];
				if (w.tag != "i" + w.id || w.id != i) bad++;
				if (w.nums.length != 2 || w.nums[1] != i + 0.5) bad++;
				if (ea[i] < 0 ? w.a != null : w.a != items[ea[i]]) bad++;
				if (eb[i] >= 0 && w.b != items[eb[i]]) bad++;
				if (w.hub.name != "h" + w.hub.id || w.hub.next.id != (w.hub.id + 1) % HUBS) bad++;
				if (w.hub2 != null && w.hub2.name != "h" + w.hub2.id) bad++;
			}
			for (g in 0...wides.length) {
				var m = items[g << 6].many;
				for (k in 0...WIDE) {
					var e = wides[g][k];
					if (e >= 0 && (m == null || m[k] != items[e] || m[k].id != e)) bad++;
				}
			}
			if (round % 2 == 1) NativeGc.collect(true);
		}
		var kept = 0;
		for (g in keep)
			if (g.a != null && g.tag.charAt(0) == "g") kept++;
		return 'thread $t: bad=$bad kept=$kept';
	}

	static function main() {
		hubs = [for (i in 0...HUBS) new Hub(i)];
		for (i in 0...HUBS)
			hubs[i].next = hubs[(i + 1) % HUBS];
		var lock = new sys.thread.Lock();
		var results = [for (_ in 0...4) ""];
		for (t in 0...4)
			sys.thread.Thread.create(() -> {
				results[t] = try work(t) catch (e) 'thread $t: $e';
				lock.release();
			});
		for (_ in 0...4)
			lock.wait();
		for (r in results)
			trace(r);
	}
}
