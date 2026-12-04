package statics;

// (a static constructing a class whose constructor names Holder, which it has once Holder's body has run: assigned
// after the file's classes, from outside the class (TypeScript: past `protected`, `make`'s))
class Holder {
	public static final NULL:Named = make();

	static function make():Named return new NullNamed();

	public static function label() return "null";
}

private class NullNamed implements Named {
	final n:String;

	public function new() n = Holder.label();

	public function name() return n;
}
