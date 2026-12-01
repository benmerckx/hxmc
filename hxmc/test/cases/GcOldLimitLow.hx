// define: hxmc.gc=low-latency
// GcOldLimit with the low-latency collector (docs/plans/low-latency-gc.md)
class GcOldLimitLow {
	@:access(GcOldLimit) static function main() GcOldLimit.main();
}
