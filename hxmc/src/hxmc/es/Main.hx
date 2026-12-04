package hxmc.es;

// bin/jsgen/haxe (make jsgen): the port's command line with its target generators, which the tool leaves out
// (-D hih_no_generators), and hxmc's JavaScript generator. Like HaxeMain, it adds the checkout's hxmc/portable to
// the class path and uses the checkout's std unless HAXE_STD_PATH is set.
class Main {
	static function main() {
		Generator.install();
		core.ds.GcPolicy.init();
		var args = Sys.args();
		var exe = try sys.FileSystem.fullPath(Sys.programPath()) catch (_:Dynamic) Sys.programPath();
		var root = haxe.io.Path.directory(haxe.io.Path.directory(haxe.io.Path.directory(exe)));
		if (Sys.getEnv("HAXE_STD_PATH") == null && sys.FileSystem.exists(root + "/haxe/upstream/std"))
			Sys.putEnv("HAXE_STD_PATH", root + "/haxe/upstream/std");
		var server = args.contains("--wait") || args.contains("--server-listen");
		if (!server && sys.FileSystem.exists(root + "/hxmc/portable")) args = ["-cp", root + "/hxmc/portable"].concat(args);
		Sys.exit(haxe.Main.run(args));
	}
}
