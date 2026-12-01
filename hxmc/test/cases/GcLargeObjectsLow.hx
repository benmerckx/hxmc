// define: hxmc.gc=low-latency
// GcLargeObjects with the low-latency collector (docs/plans/low-latency-gc.md)
class GcLargeObjectsLow {
	@:access(GcLargeObjects) static function main() GcLargeObjects.main();
}
