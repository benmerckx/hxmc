import haxe.ds.Vector;

// The low-latency collector's incremental marking (docs/plans/low-latency-gc.md)
// against what a program does while it marks: references dropped by field
// stores (null among them), by an array's remove, pop, shift, splice and
// resize, a Vector's blit, a map's remove and an AtomicObject's exchange,
// by a store of a static string (no generational barrier) and by
// Reflect.setField into a compressed field,
// each value often held elsewhere only by a local or a young object at that
// moment. Two threads at once; no explicit collection, so that each major
// collection's marking runs in slices across minor collections. Under
// RT_VERIFY the end of each marking checks that everything reachable was
// marked (Mark.check). Every value is checked against a model kept as ids.
class Item {
	public var id:Int;
	public var next:Item;
	public var tag:String;

	public function new(id:Int) {
		this.id = id;
		tag = "t" + id;
	}
}

@:hxmc.compact
class Slot {
	public var item:Item;

	public function new(item:Item)
		this.item = item;
}

class IncrementalGc {
	static inline var N = 20000;

	static function ok(x:Item, id:Int):Bool
		return x != null && x.id == id && x.tag == "t" + id;

	static function work(t:Int):String {
		var seed = 99 + 7 * t;
		inline function rnd(n:Int):Int {
			seed = (seed * 1103515245 + 12345) & 0x7FFFFFFF;
			return (seed >> 8) % n;
		}
		var fresh = 0;
		function item():Item
			return new Item(fresh++);
		var arr = [for (_ in 0...N) item()];
		var vec = new Vector<Item>(N);
		for (i in 0...N)
			vec[i] = item();
		var map = new Map<Int, Item>();
		for (i in 0...N)
			map.set(i, item());
		var cell = new haxe.atomic.AtomicObject<Item>(item());
		var holders = [for (_ in 0...N) item()];
		var slots = [for (_ in 0...N) new Slot(item())];
		var bad = 0, held:Array<Item> = [];
		for (step in 0...400000) {
			var i = rnd(N), j = rnd(N);
			switch rnd(12) {
				case 0: // a field's value moved to a young holder, the field nulled
					var h = item();
					h.next = holders[i].next;
					holders[i].next = null;
					held.push(h);
				case 1: // and back into an old one
					if (held.length > 0) holders[j].next = held.pop().next;
				case 2:
					var x = arr[i];
					arr.remove(x);
					arr.push(x);
				case 3:
					var x = arr.pop();
					arr.insert(j % arr.length, x);
				case 4:
					var x = arr.shift();
					arr.push(x);
				case 5:
					var s = arr.splice(i % (N - 10), 5);
					for (x in s)
						arr.insert(rnd(arr.length), x);
				case 6:
					var k = i % (N - 100);
					var tmp = [for (q in 0...50) vec[k + q]];
					Vector.blit(vec, k + 50, vec, k, 50);
					for (q in 0...50)
						vec[k + 50 + q] = tmp[q];
				case 7:
					var x = map.get(i);
					map.remove(i);
					map.set(i, x);
				case 8:
					var x = cell.exchange(holders[i]);
					holders[i] = x;
				case 9: // a tag held by a local alone while its field holds a static string
					var h = holders[i];
					var tag = h.tag;
					h.tag = "";
					for (_ in 0...8)
						new Item(-1);
					h.tag = tag;
				case 10: // a compressed field's value dropped by Reflect, put back
					var s = slots[i];
					var x = s.item;
					Reflect.setField(s, "item", null);
					for (_ in 0...8)
						new Item(-1);
					Reflect.setField(s, "item", x);
				case _:
					holders[i].next = item();
			}
			if (held.length > 64) held.splice(0, 32);
			// garbage
			if (step & 3 == 0) new Item(-1).next = arr[j];
		}
		var seen = new Map<Int, Bool>();
		for (x in arr) {
			if (x == null || x.tag != "t" + x.id || seen.exists(x.id)) bad++;
			seen.set(x.id, true);
		}
		if (arr.length != N) bad++;
		for (i in 0...N)
			if (vec[i] == null || vec[i].tag != "t" + vec[i].id) bad++;
		for (i in 0...N) {
			var x = map.get(i);
			if (x == null || x.tag != "t" + x.id) bad++;
		}
		for (h in holders) {
			if (h == null || h.tag != "t" + h.id) bad++;
			if (h != null && h.next != null && h.next.tag != "t" + h.next.id) bad++;
		}
		for (s in slots)
			if (s.item == null || s.item.tag != "t" + s.item.id) bad++;
		var c = cell.load();
		if (c == null || c.tag != "t" + c.id) bad++;
		return 'thread $t: bad=$bad';
	}

	static function main() {
		var lock = new sys.thread.Lock();
		var results = ["", ""];
		for (t in 0...2)
			sys.thread.Thread.create(() -> {
				results[t] = try work(t) catch (e) 'thread $t: $e';
				lock.release();
			});
		for (_ in 0...2)
			lock.wait();
		for (r in results)
			trace(r);
	}
}
