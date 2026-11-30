package hxmc;

// The compiler's side of a program run on the Mir interpreter
// (-D hxmc.run=mir: hxmc/src/hxmc/interp/MirRun.hx exports these from the
// compiler that runs the program)
@:keep @:hxmc.rt extern class RunHost {
	// Sys.programPath as Eval's --run gives it: the full path of the compilation's main file, or null
	@:native("hxmc_mir_run_program_path") static function programPath():Null<String>;
}
