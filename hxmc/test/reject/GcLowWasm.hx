// The low-latency collector is native only: wasm32-wasi keeps its copying
// collector (docs/hxmc.md, "Low latency"), and the define is an error there
// rather than ignored.
// target: wasm32-wasi
// define: hxmc.gc=low-latency
// expect: -D hxmc.gc=low-latency: the low-latency collector is native only; wasm32-wasi keeps its copying collector
class GcLowWasm {
	static function main()
		trace(hxmc.NativeGc.majorSlice(1000));
}
