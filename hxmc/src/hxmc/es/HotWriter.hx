package hxmc.es;

import haxe.io.Path;
import core.TType;
import core.Globals.*;
import core.TFunctions.*;
import core.Error;
import generators.Gctx;
import hxmc.es.Es;
import hxmc.es.Generator;

using StringTools;

// The writer for -D js.mode=hot. It compares each build with the running program and, when it can,
// writes a patch file that updates the running code in place. See docs/js.md.
class HotWriter extends ModuleWriter {
	final hot:Hot;
	// Every declaration as assembled, kept for comparison in hotPatch.
	final hotItems:Array<{
		file:OutFile,
		item:Item,
		pieces:Array<St>,
		decl:Null<ClassDecl>,
		object:Null<Array<Prop>>,
		enumArgs:Null<Array<Ex>>
	}> = [];
	var hotFile:Null<OutFile> = null;

	public function new(com:Gctx, options:hxmc.es.Options) {
		super(com, options);
		hot = new Hot(Path.directory(this.com.file));
	}

	// The patch must be added before file names are settled.
	override function assemble():Array<Array<St>> {
		var docs = super.assemble();
		hotPatch(docs);
		return docs;
	}

	// Bound methods go through js.Hot so they reach patched code.
	static final BIND = "function (o, name) {\n\treturn {js.Hot}.bind(o, name);\n}";

	override function runtimeValues():Map<String, String> return ["bind" => BIND];

	override function writeOutput(dir:String, decls:Array<String>) {
		super.writeOutput(dir, decls);
		hot.runtime([for (k in runtime.closure(rtUsed).keys()) k]);
		hot.compare(hotFile != null);
		var patch = hotFile != null && hot.reload == null ? hotFile.path : null;
		if (patch != null) {
			sys.FileSystem.createDirectory(Path.join([dir, Hot.DIR]));
			var b = new StringBuf();
			b.add(header());
			b.add(imports(hotFile, patch));
			b.add("\n");
			b.add(decls[hotFile.id]);
			save(Path.join([dir, patch]), b.toString(), hotFile.smap);
		}
		hot.save(patch);
	}

	override function preparePrinter(p:Printer, f:OutFile, part:Bool):Null<Void->Void> {
		p.hot = true;
		return super.preparePrinter(p, f, part);
	}

	override function declared(file:OutFile, item:Item, pieces:Array<St>, decl:Null<ClassDecl>, object:Null<Array<Prop>>, enumArgs:Null<Array<Ex>>)
		hotItems.push({
			file: file,
			item: item,
			pieces: pieces,
			decl: decl,
			object: object,
			enumArgs: enumArgs
		});

	override function writtenClass(item:Item, cls:ClassDecl):ClassDecl
		return item.path == "js.Hot" ? cls : {name: cls.name, superClass: cls.superClass, members: hotConstructor(cls, cls.members)};

	override function beforeModuleFields(item:Item, c:TClass, deferredStatics:Array<St>) {
		var setter = moduleSetter(item, c);
		if (setter != null) deferredStatics.push(setter);
	}

	// Compares each declaration with the running program. If every change can be patched, adds a patch file
	// that imports the running declarations and updates them in one call:
	//   Hot.apply([Hot.cls(C, class C$hot extends S { ... }, {...}), Hot.enumeration(E, {...}), ...])
	// Otherwise records why the program must restart.
	function hotPatch(docs:Array<Array<St>>) {
		var owner = new Map<Sym, Int>();
		for (f in files) for (item in f.items) owner.set(item.sym, f.id);
		for (k => s in moduleFields) {
			var o = moduleFieldOwner.get(k);
			if (o != null) owner.set(s, o.file);
		}
		for (a => x in abstractTypes) owner.set(x.sym, x.file);
		for (r in requires) owner.set(r.sym, -1);
		for (f in files) if (f.path != null) hot.file(f.path, [for (s => file in owner) if (file == f.id) s.name]);
		// The patch is in `files` while its code is built so Generator.use records what it needs.
		var patch = new OutFile(files.length, null);
		files.push(patch);
		var changes:Array<Ex> = [];
		var used = new Map<Sym, Bool>();
		var from = new Map<Int, Bool>();
		var was = current;
		current = patch.id;
		for (h in hotItems) {
			var p = printer(h.file);
			var names = new Map<Sym, Bool>();
			p.bind = s -> {
				names.set(s, true);
				s.name;
			};
			function print(f:() -> String):{text:String, names:Map<Sym, Bool>} {
				names = new Map();
				return {text: f(), names: names};
			}
			function take(x:{names:Map<Sym, Bool>}) {
				for (s in x.names.keys()) used.set(s, true);
				from.set(h.file.id, true);
			}
			var self = ex(EId(h.item.sym));
			var path = h.item.path;
			var change = if (h.decl != null) hotClass(h.item.cls, h.decl, p, print, take, path, self)
				else if (h.object != null) hotObject(h.object, p, print, take, path, self)
				else if (h.enumArgs != null) hotEnum(h.enumArgs, p, print, take, path, self)
				else switch h.item.t {
					case TClassDecl(c) if (fieldsModule(c) != null): hotFunctions(h.item, c, p, print, take, path);
					case _:
						var code = print(() -> {
							for (s in h.pieces) if (!s.def.match(SBlank)) p.statement(s);
							p.toString();
						});
						if (hot.unit(path, ["code" => Hot.hash(code.text)]) != null) hot.restart(path + ": changed (a patch changes classes, enums, abstracts' implementations and modules' functions)");
						null;
				}
			if (change == null) continue;
			changes.push(change);
			// Module functions are reached by the module's path, not a binding.
			if (h.decl != null || h.object != null || h.enumArgs != null) used.set(h.item.sym, true);
		}
		current = was;
		if (changes.length == 0 || hot.first) {
			files.pop();
			return;
		}
		current = patch.id;
		var code = st(SExpr(ex(ECall(hotStatic("apply"), [ex(EArray(changes))]))));
		current = was;
		rtFiles.set(patch.id, true);
		patch.path = hot.patchPath();
		for (s in used.keys()) {
			var f = owner.get(s);
			if (f == null) continue;
			patch.needs.set(s, f);
			if (f >= 0 && !patch.deps.contains(f)) patch.deps.push(f);
		}
		patch.deps.sort(Reflect.compare);
		for (f in from.keys()) for (n in localsOf(f).keys()) localsOf(patch.id).set(n, true);
		docs.push([code]);
		hotFile = patch;
	}

	// Other modules cannot assign an ES module's bindings, so each module registers a setter for its functions:
	// `Hot.module(path, (n, v) => { switch (n) { case "f": f = v; ...} })`
	function moduleSetter(item:Item, c:TClass):Null<St> {
		var n = new Sym(SLocal, "name"), v = new Sym(SLocal, "value");
		var cases:Array<Case> = [
			for (f in c.clStatics)
				if (item.fns.exists(f))
					{tests: [ex(EStr(f.cfName))], body: [st(SExpr(ex(EAssign("=", ex(EId(item.fns.get(f).name)), ex(EId(v)))))), st(SBreak(null))]}
		];
		if (cases.length == 0) return null;
		return st(SExpr(ex(ECall(hotStatic("module"), [
			ex(EStr(item.path)),
			ex(EFn({params: [n, v], rest: false, arrow: true, body: [st(SSwitch(ex(EId(n)), cases))]}))
		]))));
	}

	function hotStatic(name:String):Ex {
		var c = byPath.get("js.Hot").cls;
		return Lower.field(type(TClassDecl(c), c.clPos), name, sns(c));
	}

	static function hotKey(p:Printer, k:Key):String return switch k {
		case KName(n) | KField(n, _): n;
		case KString(n): Printer.quote(n);
		case KPrivate(n): "#" + n;
		case KComputed(e): "[" + p.expr(e, 0) + "]";
	}

	// Null for computed and private keys, which js.Hot cannot delete.
	static function hotRemoved(key:String):Null<String> return switch key.charAt(0) {
		case "[" | "#": null;
		case "\"": haxe.Json.parse(key);
		case _: key;
	}

	// Part names: `m:<s|i><m|g|s>:<key>` for methods, getters and setters; `f:` for variables; `s:` for statics
	// (only added ones are patched, existing values stay); `ctor` for the constructor and field inits; `super`.
	// A changed accessor is sent with its pair because a property is defined with both.
	function hotClass(c:TClass, d:ClassDecl, p:Printer, print:(() -> String) -> {text:String, names:Map<Sym, Bool>}, take:{names:Map<Sym, Bool>}->Void,
			path:String, self:Ex):Null<Ex> {
		var parts = new Map<String, String>();
		var members = new Map<String, {m:Member, names:Map<Sym, Bool>}>();
		var ctor:Array<{m:Member, names:Map<Sym, Bool>}> = [];
		var ctorText = new StringBuf();
		inline function one(m:Member) return print(() -> p.classDecl({name: d.name, superClass: null, members: [m]}));
		// `bare` drops TypeScript-only modifiers so they do not count as changes.
		for (m in d.members.map(bare)) switch m {
			case MMethod(_, _, _, MkConstructor):
				var x = one(m);
				ctor.push({m: m, names: x.names});
				ctorText.add(x.text);
			case MMethod(k, _, isStatic, kind):
				var x = one(m);
				var slot = (isStatic ? "s" : "i") + (switch kind {
					case MkGet: "g";
					case MkSet: "s";
					case _: "m";
				}) + ":" + hotKey(p, k);
				parts.set("m:" + slot, Hot.hash(x.text));
				members.set("m:" + slot, {m: m, names: x.names});
			case MField(_, _, false, _):
				var x = one(m);
				ctor.push({m: m, names: x.names});
				ctorText.add(x.text);
			case MField(k, _, true, _):
				parts.set("s:" + hotKey(p, k), "");
				var x = one(m);
				members.set("s:" + hotKey(p, k), {m: m, names: x.names});
			case _:
		}
		parts.set("ctor", Hot.hash(ctorText.toString()));
		var vars = new Map<String, TClassField>();
		for (f in c.clFields) if (isPhysicalVarField(f) && !hasClassFieldFlag(f, CfExtern) && !accessors.isBacked(f)) {
			parts.set("f:" + f.cfName, "");
			vars.set("f:" + f.cfName, f);
		}
		var superClass = d.superClass == null ? null : print(() -> p.expr(d.superClass, 0));
		parts.set("super", superClass == null ? "" : Hot.hash(superClass.text));
		var diff = hot.unit(path, parts);
		if (diff == null) return null;
		var fresh:Array<Member> = [];
		function add(part:String) {
			var x = members.get(part);
			if (x == null || fresh.contains(x.m)) return;
			fresh.push(x.m);
			take(x);
		}
		var removed:Array<Ex> = [];
		for (part in diff.added.concat(diff.changed)) switch part.substr(0, 2) {
			case "m:":
				add(part);
				var kind = part.charAt(3);
				if (kind == "g" || kind == "s") add(part.substr(0, 3) + (kind == "g" ? "s" : "g") + part.substr(4));
			case "s:" if (diff.added.contains(part)):
				add(part);
			case _:
		}
		for (part in diff.removed) if (part.startsWith("m:")) {
			var key = part.substr(5);
			// Skip keys still used by another member, e.g. a method that became a getter.
			if (Lambda.exists(fresh, m -> switch m {
				case MMethod(k, _, s, _): (s ? "s" : "i") == part.charAt(2) && hotKey(p, k) == key;
				case _: false;
			})) continue;
			var r = hotRemoved(key);
			if (r != null) removed.push(ex(EStr(part.charAt(2) + ":" + r)));
		}
		var o:Array<Prop> = [];
		if (removed.length > 0) o.push({key: KName("removed"), value: ex(EArray(removed))});
		if (diff.changed.contains("super")) {
			o.push({key: KName("superClass"), value: d.superClass ?? ex(ENull)});
		}
		if (diff.changed.contains("ctor")) {
			o.push({key: KName("ctor"), value: ex(EBool(true))});
			for (x in ctor) {
				fresh.push(x.m);
				take(x);
			}
		}
		// New fields get an initializer function so existing instances can be filled in. The values are found as
		// `this.x = <value>` in the constructor (or `_hx_constructor`), where AddFieldInits puts them. Values that
		// use constructor locals are skipped.
		var fields:Array<Prop> = [];
		var ctorBody = [];
		for (m in d.members) switch m {
			case MMethod(_, fn, false, MkConstructor): ctorBody = ctorBody.concat(fn.body);
			case MMethod(KName("_hx_constructor") | KField("_hx_constructor", _), fn, false, _): ctorBody = ctorBody.concat(fn.body);
			case _:
		}
		for (part in diff.added) if (part.startsWith("f:")) {
			var f = vars.get(part);
			for (s in ctorBody) switch s.def {
				case SExpr({def: EAssign("=", {def: EField({def: EThis}, n, _)}, v)}) if (n == f.cfName):
					var x = print(() -> p.expr(v, 0));
					if (!Lambda.exists([for (s in x.names.keys()) s], s -> s.kind.match(SLocal))) {
						take(x);
						fields.push({key: fieldKey(f.cfName, ins(c)), value: ex(EFn({params: [], rest: false, arrow: false, body: [st(SReturn(v))]}))});
					}
					break;
				case _:
			}
		}
		if (fields.length > 0) o.push({key: KName("fields"), value: ex(EObject(fields))});
		if (superClass != null) take(superClass);
		return ex(ECall(hotStatic("cls"), [
			self,
			ex(EClass({name: new Sym(SLocal, d.name.name + "$hot"), superClass: d.superClass, members: fresh})),
			ex(EObject(o))
		]));
	}

	// An abstract's implementation object: `m:` for functions as in hotClass, `v:` for values (only added ones are patched).
	function hotObject(props:Array<Prop>, p:Printer, print:(() -> String) -> {text:String, names:Map<Sym, Bool>}, take:{names:Map<Sym, Bool>}->Void,
			path:String, self:Ex):Null<Ex> {
		var parts = new Map<String, String>();
		var byPart = new Map<String, {prop:Prop, names:Map<Sym, Bool>}>();
		for (x in props) {
			var key = hotKey(p, x.key);
			var part = switch [x.kind, x.value.def] {
				case [MkGet, _]: "m:g:" + key;
				case [MkSet, _]: "m:s:" + key;
				case [_, EFn(_)]: "m:m:" + key;
				case _: "v:" + key;
			}
			var printed = print(() -> p.expr(ex(EObject([x])), 0));
			parts.set(part, part.startsWith("v:") ? "" : Hot.hash(printed.text));
			byPart.set(part, {prop: x, names: printed.names});
		}
		var diff = hot.unit(path, parts);
		if (diff == null) return null;
		var fresh:Array<Prop> = [];
		function add(part:String) {
			var x = byPart.get(part);
			if (x == null || fresh.contains(x.prop)) return;
			fresh.push(x.prop);
			take(x);
		}
		for (part in diff.added.concat(diff.changed)) {
			if (part.startsWith("v:") && !diff.added.contains(part)) continue;
			add(part);
			if (part.startsWith("m:g:") || part.startsWith("m:s:")) add("m:" + (part.charAt(2) == "g" ? "s" : "g") + part.substr(3));
		}
		var removed:Array<Ex> = [];
		for (part in diff.removed) if (part.startsWith("m:") && !Lambda.exists(fresh, x -> hotKey(p, x.key) == part.substr(4))) {
			var r = hotRemoved(part.substr(4));
			if (r != null) removed.push(ex(EStr(r)));
		}
		return ex(ECall(hotStatic("object"), [self, ex(EObject(fresh)), ex(EArray(removed))]));
	}

	// Part names are `c:<index>:<name>:<f|n>`. Removing or moving a constructor needs a restart because
	// existing values hold their index.
	function hotEnum(args:Array<Ex>, p:Printer, print:(() -> String) -> {text:String, names:Map<Sym, Bool>}, take:{names:Map<Sym, Bool>}->Void,
			path:String, self:Ex):Null<Ex> {
		var parts = new Map<String, String>();
		var spec = switch args[0].def {
			case EObject(l): l;
			case _: throw "assert";
		}
		var i = 0;
		for (x in spec) switch x.key {
			case KComputed(_):
			case k:
				var printed = print(() -> p.expr(x.value, 0));
				parts.set("c:" + (i++) + ":" + hotKey(p, k) + ":" + (x.value.def.match(ENull) ? "n" : "f"), Hot.hash(printed.text));
		}
		var diff = hot.unit(path, parts);
		if (diff == null) return null;
		if (diff.removed.length > 0) {
			hot.restart(path + ": constructors removed or moved");
			return null;
		}
		for (a in args) take(print(() -> p.expr(a, 0)));
		return ex(ECall(hotStatic("enumeration"), [self].concat(args)));
	}

	// Module-level functions (`fn:`) and variables (`v:`). Adding or removing either changes the exports, which
	// Hot.compare treats as a restart. Changed functions are set through the module's setter.
	function hotFunctions(item:Item, c:TClass, p:Printer, print:(() -> String) -> {text:String, names:Map<Sym, Bool>},
			take:{names:Map<Sym, Bool>}->Void, path:String):Null<Ex> {
		var parts = new Map<String, String>();
		var fns = new Map<String, {fn:Fn, names:Map<Sym, Bool>}>();
		for (f in c.clStatics) {
			var fn = item.fns.get(f);
			if (fn != null) {
				var printed = print(() -> p.expr(ex(EFn(fn)), 0));
				parts.set("fn:" + f.cfName, Hot.hash(printed.text));
				fns.set(f.cfName, {fn: fn, names: printed.names});
			} else if (item.values.exists(f)) parts.set("v:" + f.cfName, "");
		}
		var diff = hot.unit(path, parts);
		if (diff == null) return null;
		var o:Array<Prop> = [];
		for (part in diff.changed) if (part.startsWith("fn:")) {
			var x = fns.get(part.substr(3));
			take(x);
			// Unnamed, so it does not shadow the module binding the setter assigns.
			var fn:Fn = {params: x.fn.params, rest: x.fn.rest, body: x.fn.body, arrow: false, pos: x.fn.pos};
			o.push({key: KString(part.substr(3)), value: ex(EFn(fn))});
		}
		return o.length == 0 ? null : ex(ECall(hotStatic("functions"), [ex(EStr(path)), ex(EObject(o))]));
	}

	// Prepends `if (Hot.patched(C)) return Hot.construct(C, arguments, new.target);` to the constructor,
	// adding a constructor if there is none.
	function hotConstructor(d:ClassDecl, members:Array<Member>):Array<Member> {
		var self = ex(EId(d.name));
		var check = st(SIf(ex(ECall(hotStatic("patched"), [self])), [
			st(SReturn(ex(ECall(hotStatic("construct"), [self, ex(ERaw([RText("arguments")])), ex(ERaw([RText("new.target")]))]))))
		], null));
		var found = false;
		var out = [
			for (m in members) switch m {
				case MMethod(k, f, false, MkConstructor):
					found = true;
					MMethod(k, ({
						params: f.params,
						rest: f.rest,
						body: [check].concat(f.body),
						arrow: f.arrow,
						name: f.name,
						ret: f.ret,
						tparams: f.tparams,
						optFrom: f.optFrom,
						thisAny: f.thisAny,
						ctor: f.ctor,
						pos: f.pos,
						contextual: f.contextual
					} : Fn), false, MkConstructor);
				case _: m;
			}
		];
		if (!found) {
			var args = new Sym(SLocal, "args");
			out.unshift(MMethod(KName("constructor"), {
				params: d.superClass == null ? [] : [args],
				rest: d.superClass != null,
				arrow: false,
				body: d.superClass == null ? [check] : [check, st(SExpr(ex(ECall(ex(ESuper), [ex(ESpread(ex(EId(args))))]))))]
			}, false, MkConstructor));
		}
		return out;
	}

}
