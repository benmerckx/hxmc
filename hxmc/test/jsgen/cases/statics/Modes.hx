package statics;

// (a static whose value calls a function naming an enum abstract's value, the abstract declared after the class: in
// TypeScript, where the function names it by the abstract's object, that object first)
class Modes {
	public static final current:Int = pick();

	static function pick():Mode return On;
}

enum abstract Mode(Int) to Int {
	var Off = 0;
	var On = 1;
}

// (and one with functions, whose object is its implementation's class)
class Levels {
	public static final start:Int = pick();

	static function pick():Level return High;
}

enum abstract Level(Int) to Int {
	var Low = 0;
	var High = 1;

	public function down():Level return this == High ? Low : Low;
}
