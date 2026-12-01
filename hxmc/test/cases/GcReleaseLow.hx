// define: hxmc.gc=low-latency
// GcRelease with the low-latency collector (docs/plans/low-latency-gc.md)
class GcReleaseLow {
	@:access(GcRelease) static function main() GcRelease.main();
}
