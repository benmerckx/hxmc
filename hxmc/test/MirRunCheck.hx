import Harness.*;
import sys.FileSystem;
import sys.io.File;

using StringTools;

// --interp and --run on the Mir interpreter (-D hxmc.run=mir, HXMC_RUN;
// hxmc/src/hxmc/interp/MirRun.hx): a program that prints which engine runs
// it and what Sys tells it, run each way the engine is chosen: the define on
// the command line, before an hxml file with --run, in that hxml file, after
// an hxml file with --interp; HXMC_RUN=mir (as a compiler a build runs
// inherits it), which -D hxmc.run=eval overrides. Each run must print what
// the reference's Eval prints but the engine (Sys.programPath: the main
// file's full path, as Eval's). In bin/hxmc-t/mir-run (removed when every
// check passes):
//   HXMC_HAXE=<haxe> HAXE_REFERENCE=<haxe> HXMC_STD=<hxmc std> bin/hxmc/hxmc -cp hxmc/test -cp haxe/test --run MirRunCheck
class MirRunCheck {
	static var failures = 0;

	static function check(what:String, ok:Bool, ?got:String) {
		Sys.println((ok ? "ok    " : "FAIL  ") + what);
		if (!ok) {
			failures++;
			if (got != null) Sys.println(tail(got, 2000));
		}
	}

	static final FILES = [
		"Probe.hx" => [
			"class Probe {",
			"\tstatic function main() {",
			"\t\tSys.println(\"engine \" + #if eval \"eval\" #elseif (hxmc.run == \"mir\" && hxmc.interp) \"mir\" #else \"other\" #end);",
			"\t\tSys.println(\"args \" + Sys.args().join(\",\"));",
			"\t\tSys.println(\"programPath \" + Sys.programPath());",
			"\t\tSys.println(\"cwd \" + Sys.getCwd());",
			"\t\tSys.println(\"env \" + Sys.getEnv(\"MIR_RUN_CHECK\"));",
			"\t}",
			"}"
		].join("\n") + "\n",
		"run.hxml" => "--run Probe\n",
		"runmir.hxml" => "-D hxmc.run=mir\n--run Probe\n",
		"interp.hxml" => "--main Probe\n--interp\n"
	];

	static function main() {
		var haxe = Sys.getEnv("HXMC_HAXE"), ref = Sys.getEnv("HAXE_REFERENCE");
		if (haxe == null || ref == null) fail("usage: HXMC_HAXE=<haxe> HAXE_REFERENCE=<haxe> MirRunCheck");
		var dir = FileSystem.fullPath(".") + "/bin/hxmc-t/mir-run";
		rmrf(dir);
		mkdirs(dir);
		for (name => text in FILES)
			File.saveContent('$dir/$name', text);
		function run(compiler:String, args:Array<String>, ?hxmcRun:String):{code:Int, out:String} {
			var r = exec([compiler].concat(args), {cwd: dir, env: ["HXMC_RUN" => hxmcRun, "MIR_RUN_CHECK" => "set"]});
			return {code: r.code, out: r.code == 0 ? r.out : r.out + r.err};
		}
		var withArgs = run(ref, ["--run", "Probe", "a", "b"]);
		var noArgs = run(ref, ["--main", "Probe", "--interp"]);
		if (withArgs.code != 0 || noArgs.code != 0) fail("MirRunCheck: the reference fails:\n" + withArgs.out + noArgs.out);
		check("the reference's Eval: programPath is the main file", withArgs.out.indexOf("programPath " + dir + "/Probe.hx") >= 0, withArgs.out);
		function onMir(what:String, expected:String, args:Array<String>, ?hxmcRun:String) {
			var r = run(haxe, args, hxmcRun);
			check(what + ": on Mir, Sys as Eval's", r.code == 0 && r.out == expected.replace("engine eval", "engine mir"), r.out);
		}
		onMir("-D hxmc.run=mir --run", withArgs.out, ["-D", "hxmc.run=mir", "--run", "Probe", "a", "b"]);
		onMir("-D hxmc.run=mir before an hxml file with --run", withArgs.out, ["-D", "hxmc.run=mir", "run.hxml", "a", "b"]);
		onMir("-D hxmc.run=mir in the hxml file", withArgs.out, ["runmir.hxml", "a", "b"]);
		onMir("-D hxmc.run=mir after an hxml file with --interp", noArgs.out, ["interp.hxml", "-D", "hxmc.run=mir"]);
		onMir("HXMC_RUN=mir", withArgs.out, ["run.hxml", "a", "b"], "mir");
		var r = run(haxe, ["-D", "hxmc.run=eval", "run.hxml", "a", "b"], "mir");
		check("-D hxmc.run=eval over HXMC_RUN=mir: Eval", r.code == 0 && r.out == withArgs.out, r.out);
		r = run(haxe, ["run.hxml", "a", "b"]);
		check("neither: Eval", r.code == 0 && r.out == withArgs.out, r.out);
		r = run(haxe, ["-D", "hxmc.run=nope", "run.hxml"]);
		check("an unknown engine: an error", r.code != 0 && r.out.indexOf("hxmc.run=nope") >= 0, r.out);
		if (failures > 0) fail('MirRunCheck: $failures failed (in $dir)');
		rmrf(dir);
		Sys.println("MirRunCheck: all passed");
	}
}
