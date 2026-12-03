// A selector is no raw memory: an interned name, over a Ptr no code reads
// through. Making, passing and comparing one needs no @:hxmc.unsafe: main's
// first raw use is its Ptr (the selector made before it, the warning would
// name it), its other one passing that to free.
// target: macos-arm64
// warns: RawSelector.main: the local p of the raw type hxmc.unsafe.Ptr<Void> and 1 more (raw memory needs @:hxmc.unsafe)
import hxmc.objc.Selector;
import hxmc.unsafe.*;

class RawSelector {
	static final MOVE = Selector.of("moveDown:");

	static function same(a:Selector, b:Selector):Bool
		return a == b;

	static function main() {
		var s = Selector.of("moveDown:");
		var p = LibC.malloc(8);
		LibC.free(p);
		trace(same(s, MOVE));
	}
}
