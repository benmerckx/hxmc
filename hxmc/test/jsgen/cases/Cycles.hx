// modules importing each other, with classes extending the other's (es-modules, ModuleOrder.order, breakCycles): the
// super class's module runs first where an order of the imports does it; where none does (Left and Right), a
// class moves to a file of its own; where a super class's module imports two of its subclasses' (Hub), they import
// each other through a file of their own, which runs Hub's first
import cycles.HubA;
import cycles.Base;
import cycles.Left;
import cycles.Right;

class Cycles {
	static function main() {
		trace([for (h in cycles.Hub.both()) h.name()], HubA.first().name());
		trace(Base.make().name(), new Base().name(), Std.isOfType(Base.make(), cycles.Derived));
		trace(new LeftChild().side(), new Right().side(), Std.isOfType(new LeftChild(), Left), Type.getClassName(Type.getSuperClass(LeftChild)));
	}
}
