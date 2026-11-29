// Function types that differ only in which struct they take or return: each
// its own signature, called as closures and through a structure's fields.
// A signature's key was a letter per type, 's' for every struct, so
// (Owner, Size) -> Void and (Owner, Range) -> Void were one signature, made
// with the first's struct ("the struct Range used as the struct Size"
// lowering the second's call), as Cocoa's delegate methods are when they
// become closures (mtkView:drawableSizeWillChange:,
// scrubber:didChangeVisibleRange:).
@:hxmc.struct @:publicFields class Size {
	var width:Float;
	var height:Float;

	function new(w:Float, h:Float) {
		width = w;
		height = h;
	}
}

// (another layout than Size's)
@:hxmc.struct @:publicFields class Range {
	var location:Int;
	var length:Int;
	var step:Float;

	function new(l:Int, n:Int) {
		location = l;
		length = n;
		step = 1;
	}
}

@:hxmc.struct @:publicFields class Rect {
	var origin:Size;
	var size:Size;

	function new(o:Size, s:Size) {
		origin = o;
		size = s;
	}
}

class Owner {
	public var name:String;

	public function new(n)
		name = n;
}

typedef Delegate = {
	@:optional var sizeChanged:(o:Owner, s:Size) -> Void;
	@:optional var rangeChanged:(o:Owner, r:Range) -> Void;
	@:optional var rectFor:(o:Owner, i:Int) -> Rect;
	@:optional var sizeFor:(o:Owner, i:Int) -> Size;
}

class StructSignatures {
	static function show(s:Size)
		return '${s.width}x${s.height}';

	static function main() {
		var o = new Owner("view");
		// closures: same letters, different structs
		var fs = (o:Owner, s:Size) -> trace('${o.name} size ${show(s)}');
		var fr = (o:Owner, r:Range) -> trace('${o.name} range ${r.location}+${r.length}');
		fs(o, new Size(1, 2));
		fr(o, new Range(3, 4));
		// results
		var gs = () -> new Size(5, 6);
		var gr = () -> new Range(7, 8);
		trace(show(gs()), gr().length);
		var gq = (o:Owner, i:Int) -> new Rect(new Size(i, i), new Size(i * 2, i * 2));
		var gz = (o:Owner, i:Int) -> new Size(i, -i);
		trace(show(gq(o, 3).size), show(gz(o, 3)));

		// through a structure's fields (read into a local, and called on it)
		var d:Delegate = {
			sizeChanged: fs,
			rangeChanged: fr,
			rectFor: gq,
			sizeFor: gz
		};
		var f1 = d.sizeChanged;
		if (f1 != null) f1(o, new Size(9, 10));
		var f2 = d.rangeChanged;
		if (f2 != null) f2(o, new Range(11, 12));
		d.sizeChanged(o, new Size(13, 14));
		d.rangeChanged(o, new Range(15, 16));
		trace(show(d.rectFor(o, 4).origin), show(d.sizeFor(o, 5)));
	}
}
