package hxmc.es;

import haxe.io.Path;
import core.TType;
import core.Globals.*;
import core.TFunctions.*;
import core.Error;
import generators.Gctx;
import hxmc.es.Es;
import hxmc.es.Es.EsTools.*;
import hxmc.es.Generator;

using StringTools;

// -D hxmc.js.hot (es-modules): the build compared with the program running (Hot), and a patch of it where it can be one:
// the declarations as the files assembled them (itemDecl), compared part by part (hotPatch); the classes' constructors
// ask js.Hot first (classStatement), modules' functions get a setter (moduleFieldsDecl)
class HotGenerator extends Generator {
	final hot:Hot;
	// the files' declarations as they were assembled: what each wrote, its class, object or enum
	final hotItems:Array<{
		file:OutFile,
		item:Item,
		pieces:Array<St>,
		decl:Null<ClassDecl>,
		object:Null<Array<Prop>>,
		enumArgs:Null<Array<Ex>>
	}> = [];
	// the patch's file
	var hotFile:Null<OutFile> = null;

	public function new(com:Gctx) {
		super(com);
		if (!modules) Error.abort("hxmc.js.hot: es-modules's (-D hxmc.js=es-modules)", core.Globals.nullPos);
		// (a patch is JavaScript the running program imports, which TypeScript's output is not until compiled)
		if (tsOut) Error.abort("hxmc.js.hot: not with TypeScript's output (an output named .ts)", core.Globals.nullPos);
		if (Gctx.definedValueSafe(com, "hxmc.js.minify") != "")
			Error.abort("hxmc.js.hot: not minified (a patch names what the running program has by its names)", core.Globals.nullPos);
		hot = new Hot(Path.directory(com.file));
	}

	// (the patch's file, before the files' names are settled)
	override function assembleModules():Array<Array<St>> {
		var docs = super.assembleModules();
		hotPatch(docs);
		return docs;
	}

	// (-D hxmc.js.hot) `bind`: js.Hot's, which a patch's methods reach (hxmc-es/js/Hot.hx)
	static final BIND = "function (o, name) {\n\treturn {js.Hot}.bind(o, name);\n}";

	override function runtimeValues():Null<Map<String, String>> return ["bind" => BIND];

	// the files written, the runtime's parts and the patch compared with the program running's; the patch's file, where
	// it can be one; the record of the build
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

	override function printer(f:OutFile, ?smap:SourceMap, ?names:TypeNames):Printer {
		var p = super.printer(f, smap, names);
		p.hot = true;
		return p;
	}

	override function itemDecl(body:Array<St>, file:OutFile, item:Item, after:Array<St>, deferredStatics:Array<St>,
			exposed:Array<St>):Null<{decl:Null<ClassDecl>, object:Null<Array<Prop>>, enumArgs:Null<Array<Ex>>}> {
		var from = body.length;
		var r = super.itemDecl(body, file, item, after, deferredStatics, exposed);
		if (r != null) hotItems.push({
			file: file,
			item: item,
			pieces: body.slice(from),
			decl: r.decl,
			object: r.object,
			enumArgs: r.enumArgs
		});
		return r;
	}

	// (its constructor asks js.Hot first; but js.Hot's)
	override function classStatement(item:Item, cls:ClassDecl):St
		return super.classStatement(item, item.path == "js.Hot" ? cls : {name: cls.name, superClass: cls.superClass, members: hotConstructor(cls, cls.members)});

	override function moduleFieldsDecl(body:Array<St>, item:Item, c:TClass, deferredStatics:Array<St>, exposed:Array<St>) {
		var setter = moduleSetter(item, c);
		if (setter != null) deferredStatics.push(setter);
		super.moduleFieldsDecl(body, item, c, deferredStatics, exposed);
	}

	// (-D hxmc.js.hot) the build's declarations compared with those of the program running (Hot), part by part: where
	// what changed is what a patch can change, a patch's file, which imports the running declarations and changes them
	// with js.Hot's functions, at once:
	//   Hot.apply([Hot.cls(C, class C$hot extends S { ... }, {...}), Hot.enumeration(E, {...}), ...])
	// else the reasons to start again (Hot.restart)
	function hotPatch(docs:Array<Array<St>>) {
		// (the bindings the files export, by their files)
		var owner = new Map<Sym, Int>();
		for (f in files) for (item in f.items) owner.set(item.sym, f.id);
		for (k => s in moduleFields) {
			var o = moduleFieldOwner.get(k);
			if (o != null) owner.set(s, o.file);
		}
		for (a => x in abstractTypes) owner.set(x.sym, x.file);
		for (r in requires) owner.set(r.sym, -1);
		for (f in files) if (f.path != null) hot.file(f.path, [for (s => file in owner) if (file == f.id) s.name]);
		// (in the files while its code is built, which notes what it uses: Generator.use)
		var patch = new OutFile(files.length, null);
		files.push(patch);
		var changes:Array<Ex> = [];
		// (the bindings the patch's code names, the files it is of)
		var used = new Map<Sym, Bool>();
		var from = new Map<Int, Bool>();
		var was = current;
		current = patch.id;
		for (h in hotItems) {
			// (what is printed apart, of the declaration's file, and the bindings it names)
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
			// (what the patch takes, the bindings it names)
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
					case TClassDecl(c) if (Generator.fieldsModule(c) != null): hotFunctions(h.item, c, p, print, take, path);
					case _:
						// (anything else: as it is printed)
						var code = print(() -> {
							for (s in h.pieces) if (!s.def.match(SBlank)) p.statement(s);
							p.toString();
						});
						if (hot.unit(path, ["code" => Hot.hash(code.text)]) != null) hot.restart(path + ": changed (a patch changes classes, enums, abstracts' implementations and modules' functions)");
						null;
				}
			if (change == null) continue;
			changes.push(change);
			// (a declaration's, but a module's functions', which the patch names by the module's path)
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
		// (its locals' names: those of the files its code is of)
		for (f in from.keys()) for (n in localsOf(f).keys()) localsOf(patch.id).set(n, true);
		docs.push([code]);
		hotFile = patch;
	}

	// (modules) a module's functions, which other modules cannot assign (an ES module's binding): the setter a patch sets
	// them by, `Hot.module(path, (n, v) => { switch (n) { case "f": f = v; ...} })`; null where it has none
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

	// (hot) js.Hot, which the program has with -D hxmc.js.hot (Generator.install), and its function `name`, used by the file being
	// assembled
	function hotStatic(name:String):Ex {
		var c = byPath.get("js.Hot").cls;
		return Lower.field(type(TClassDecl(c), c.clPos), name, Generator.sns(c));
	}

	// (hot) a member's key as a part's name has it
	static function hotKey(p:Printer, k:Key):String return switch k {
		case KName(n) | KField(n, _): n;
		case KString(n): Printer.quote(n);
		case KPrivate(n): "#" + n;
		case KComputed(e): "[" + p.expr(e, 0) + "]";
	}

	// (hot) the key of a member removed, as js.Hot deletes it (null: a computed key's, a symbol's)
	static function hotRemoved(key:String):Null<String> return switch key.charAt(0) {
		case "[" | "#": null;
		case "\"": haxe.Json.parse(key);
		case _: key;
	}

	// (hot) a class's change. Its parts: each method (`m:` its slot: `s`/`i` static or not, `m`/`g`/`s` a method, a getter,
	// a setter, `:`, its key), each variable's name (`f:`), each static's name (`s:`, its value the running class's), its
	// constructor with its fields (`ctor`: what a new instance gets), its super class (`super`). The patch's class has the methods changed (an
	// accessor with the other of its pair: a property is defined with both), the statics added, and where its
	// constructor changed, its constructor and fields, which construct the class's instances from then on; the
	// instances it has get the fields added from the prototype, as they read them (Hot.cls)
	function hotClass(c:TClass, d:ClassDecl, p:Printer, print:(() -> String) -> {text:String, names:Map<Sym, Bool>}, take:{names:Map<Sym, Bool>}->Void,
			path:String, self:Ex):Null<Ex> {
		var parts = new Map<String, String>();
		var members = new Map<String, {m:Member, names:Map<Sym, Bool>}>();
		var ctor:Array<{m:Member, names:Map<Sym, Bool>}> = [];
		var ctorText = new StringBuf();
		inline function one(m:Member) return print(() -> p.classDecl({name: d.name, superClass: null, members: [m]}));
		// (a private member's TypeScript `protected`, `readonly`: not JavaScript's, the member as it is)
		for (m in d.members.map(Generator.bare)) switch m {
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
		// (the variables, as Haxe has them: their values are set in the constructor)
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
				// (`m:ig:x` with `m:is:x`)
				var kind = part.charAt(3);
				if (kind == "g" || kind == "s") add(part.substr(0, 3) + (kind == "g" ? "s" : "g") + part.substr(4));
			case "s:" if (diff.added.contains(part)):
				add(part);
			case _:
		}
		for (part in diff.removed) if (part.startsWith("m:")) {
			var key = part.substr(5);
			// (not where the key has a member still: a method now a getter)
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
		// (the variables added with a value: a function of it each, for the instances the class has. Their values are where
		// filters.AddFieldInits put them, the constructor's first statements (`_hx_constructor`'s, where filters.ES6Ctors
		// made one), `this.x = <value>`: not where the value names the constructor's locals)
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
						fields.push({key: Generator.fieldKey(f.cfName, Generator.ins(c)), value: ex(EFn({params: [], rest: false, arrow: false, body: [st(SReturn(v))]}))});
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

	// (hot) an abstract's implementation's change: its functions (`m:`, as a class's methods), its values' names (`v:`,
	// added only)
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

	// (hot) an enum's change: its constructors, each by its index, its name and whether it has parameters
	// (`c:<index>:<name>:<f|n>`); one removed or moved: a reason to start again (the program's values have their
	// indexes); else, its constructors as `declareEnum` takes them (Hot.enumeration)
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

	// (hot) a module's functions' change (`fn:`), its variables' names (`v:`): those added or removed change what it
	// exports (Hot.compare); the functions changed set by the setter the module registered (moduleFieldsDecl)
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
			// (unnamed: its name is the module's binding, which the setter sets)
			var fn:Fn = {params: x.fn.params, rest: x.fn.rest, body: x.fn.body, arrow: false, pos: x.fn.pos};
			o.push({key: KString(part.substr(3)), value: ex(EFn(fn))});
		}
		return o.length == 0 ? null : ex(ECall(hotStatic("functions"), [ex(EStr(path)), ex(EObject(o))]));
	}

	// (hot) a class's members with its constructor first asking js.Hot whether a patch replaced it (one with only that,
	// where the class has none):
	//   if (Hot.patched(C)) return Hot.construct(C, arguments, new.target);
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
