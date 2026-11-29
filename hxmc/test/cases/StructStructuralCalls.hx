// A structure's function field called with a struct among its arguments or
// as its result, where the structure's shape is not known: the field read
// (a closure, or a bound method of the object's class), then called; an
// interface's dynamic method too. A structural call's slow path boxes its
// arguments, which a struct is not.
@:hxmc.struct @:publicFields class Size {
	var width:Float;
	var height:Float;

	function new(w:Float, h:Float) {
		width = w;
		height = h;
	}
}

class Owner {
	public var name:String;

	public function new(n)
		name = n;
}

typedef Delegate = {
	@:optional var sizeChanged:(o:Owner, s:Size) -> Void;
	@:optional var sizeFor:(o:Owner, i:Int) -> Size;
	@:optional var scaled:(f:Float, s:Size, by:Int, tag:String) -> Size;
}

typedef Listener = {
	function sizeChanged(o:Owner, s:Size):Void;
	function sizeFor(o:Owner, i:Int):Size;
	function scaled(f:Float, s:Size, by:Int, tag:String):Size;
}

// (a class instance as the structure: methods, no closure fields)
class Impl {
	var factor:Float;

	public function new(f)
		factor = f;

	public function sizeChanged(o:Owner, s:Size)
		trace('${o.name} impl size ${show(s)}');

	public function sizeFor(o:Owner, i:Int)
		return new Size(i * factor, -i * factor);

	public function scaled(f:Float, s:Size, by:Int, tag:String)
		return new Size(s.width * f + by, tag.length * factor);

	public static function show(s:Size)
		return '${s.width}x${s.height}';
}

interface Grower {
	dynamic function grow(s:Size, by:Float):Size;
}

class Plant implements Grower {
	public function new() {}

	public dynamic function grow(s:Size, by:Float)
		return new Size(s.width + by, s.height + by);
}

class Holder {
	public var d:Delegate;
	public var l:Listener;

	public function new(d, l) {
		this.d = d;
		this.l = l;
	}
}

class StructStructuralCalls {
	static var stored:Delegate;

	static function show(s:Size)
		return Impl.show(s);

	static function call(d:Delegate, o:Owner) {
		if (d.sizeChanged != null) d.sizeChanged(o, new Size(1, 2));
		if (d.sizeFor != null) trace(show(d.sizeFor(o, 3)));
		if (d.scaled != null) trace(show(d.scaled(0.5, new Size(4, 8), 2, "x")));
	}

	static function listen(l:Listener, o:Owner) {
		l.sizeChanged(o, new Size(1, 2));
		trace(show(l.sizeFor(o, 3)));
		trace(show(l.scaled(0.5, new Size(4, 8), 2, "xyz")));
	}

	static function grow(g:Grower)
		return show(g.grow(new Size(1, 2), 3));

	static function main() {
		var o = new Owner("view");
		call({
			sizeChanged: (o, s) -> trace('${o.name} size ${show(s)}'),
			sizeFor: (o, i) -> new Size(i, i * 2),
			scaled: (f, s, by, tag) -> new Size(s.width * f * by, s.height * f * by)
		}, o);
		// (optional fields left out)
		call({sizeFor: (o, i) -> new Size(-i, i)}, o);
		call({}, o);
		// a class instance as the structure, and a structure of closures
		listen(new Impl(10), o);
		listen({
			sizeChanged: (o, s) -> trace('${o.name} anon size ${show(s)}'),
			sizeFor: (o, i) -> new Size(i * 3, i),
			scaled: (f, s, by, tag) -> new Size(f, by)
		}, o);
		// through fields
		var h = new Holder({sizeChanged: (o, s) -> trace('${o.name} held ${show(s)}')}, new Impl(2));
		h.d.sizeChanged(o, new Size(5, 6));
		h.l.sizeChanged(o, new Size(7, 8));
		trace(show(h.l.sizeFor(o, 4)));
		stored = {sizeFor: (o, i) -> new Size(i + 0.5, i - 0.5)};
		trace(show(stored.sizeFor(o, 1)));
		// an interface's dynamic method: the method, then a closure assigned
		var p = new Plant();
		trace(grow(p));
		p.grow = (s, by) -> new Size(s.width * by, s.height * by);
		trace(grow(p));
	}
}
