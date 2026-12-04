package cycles;

// (its module imports both its subclasses' modules, which import it back: no order of the imports runs Hub's first,
// whichever of the three starts first; they import each other through a file of their own)
class Hub {
	public function new() {}

	public function name() return "hub";

	public static function both():Array<Hub> return [new HubA(), new HubB()];
}
