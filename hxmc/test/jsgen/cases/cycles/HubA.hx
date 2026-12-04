package cycles;

class HubA extends Hub {
	override public function name() return "a of " + super.name();

	public static function first():Hub return Hub.both()[0];
}
