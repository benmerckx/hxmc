package hxmc.es;


// Source maps (v3) for the printed files. The printer embeds a marker in its text (`mark`) where an expression or
// statement starts, and before a renamed name. `finish` strips the markers and maps each one to the next non-space
// character. A renamed name maps to its original in `names`, per place, so names minified alike still map apart.
class SourceMap {
	static inline final START = 0xE000;
	static inline final END = 0xE001;

	final marks:Array<{pos:Pos, name:Null<String>}> = [];
	// cache for syntax.Lexer.findPos
	final lines = new Map<String, {line:Int, col:Int}>();
	// maps of text parts printed separately, in parallel; their markers read `<child>.<mark>`
	final children:Array<SourceMap> = [];
	final prefix:String;

	public function new(prefix = "") {
		this.prefix = prefix;
	}

	// must be made before the parts are printed
	public function child():SourceMap {
		var c = new SourceMap(children.length + ".");
		children.push(c);
		return c;
	}

	// user text with the marker characters escaped, so they cannot be taken for a marker
	public static function escape(s:String):String
		return StringTools.replace(StringTools.replace(s, String.fromCharCode(START), "\\uE000"), String.fromCharCode(END), "\\uE001");

	public function mark(pos:Null<Pos>, ?name:String):String {
		if (pos == null || pos.pmin < 0) return "";
		marks.push({pos: pos, name: name});
		return String.fromCharCode(START) + prefix + (marks.length - 1) + String.fromCharCode(END);
	}

	function markOf(id:String):{pos:Pos, name:Null<String>} {
		var dot = id.indexOf(".");
		return dot < 0 ? marks[Std.parseInt(id)] : children[Std.parseInt(id.substr(0, dot))].marks[Std.parseInt(id.substr(dot + 1))];
	}
	// the first and last characters and the width of the printer's text, ignoring markers
	public static function first(s:String):String {
		var i = 0;
		while (i < s.length && StringTools.fastCodeAt(s, i) == START) i = s.indexOf(String.fromCharCode(END), i) + 1;
		return i < s.length ? s.charAt(i) : "";
	}

	public static function last(s:String):String {
		var i = s.length - 1;
		while (i >= 0 && StringTools.fastCodeAt(s, i) == END) i = s.lastIndexOf(String.fromCharCode(START), i) - 1;
		return i >= 0 ? s.charAt(i) : "";
	}

	public static function width(s:String):Int {
		var n = s.length, i = s.indexOf(String.fromCharCode(START));
		while (i >= 0) {
			var j = s.indexOf(String.fromCharCode(END), i);
			n -= j - i + 1;
			i = s.indexOf(String.fromCharCode(START), j);
		}
		return n;
	}

	// a file's text without markers, and its map as `json(fileName)`
	public function finish(text:String, withContent = false):{code:String, json:String->String} {
		var out = new StringBuf();
		var sources:Array<String> = [], sourceIds = new Map<String, Int>();
		var names:Array<String> = [], nameIds = new Map<String, Int>();
		var mappings = new StringBuf();
		var line = 0, col = 0, pending:Null<{pos:Pos, name:Null<String>}> = null;
		// VLQ fields are relative to the previous segment; the column is relative to the line
		var lastCol = 0, lastSrc = 0, lastLine = 0, lastSrcCol = 0, lastName = 0, lineSegments = 0;
		function segment(m:{pos:Pos, name:Null<String>}) {
			var src = sourceIds.get(m.pos.pfile);
			if (src == null) {
				src = sources.length;
				sources.push(m.pos.pfile);
				sourceIds.set(m.pos.pfile, src);
			}
			var at = where(m.pos);
			if (lineSegments++ > 0) mappings.addChar(",".code);
			vlq(mappings, col - lastCol);
			vlq(mappings, src - lastSrc);
			vlq(mappings, at.line - lastLine);
			vlq(mappings, at.col - lastSrcCol);
			lastCol = col;
			lastSrc = src;
			lastLine = at.line;
			lastSrcCol = at.col;
			if (m.name != null) {
				var n = nameIds.get(m.name);
				if (n == null) {
					n = names.length;
					names.push(m.name);
					nameIds.set(m.name, n);
				}
				vlq(mappings, n - lastName);
				lastName = n;
			}
		}
		var i = 0, n = text.length;
		while (i < n) {
			var c = StringTools.fastCodeAt(text, i);
			if (c == START) {
				var j = text.indexOf(String.fromCharCode(END), i);
				// of several marks before a character the last wins: the innermost, or a name's
				pending = markOf(text.substring(i + 1, j));
				i = j + 1;
				continue;
			}
			if (c == "\n".code) {
				mappings.addChar(";".code);
				line++;
				col = 0;
				lastCol = 0;
				lineSegments = 0;
			} else if (c == " ".code || c == "\t".code) {
				col++;
			} else {
				if (pending != null) {
					segment(pending);
					pending = null;
				}
				// columns count UTF-16 units, so a character past U+FFFF is two on a host that counts code points
				col += core.StringHelper.codePointHost && c >= 0x10000 ? 2 : 1;
			}
			out.addChar(c);
			i++;
		}
		var code = out.toString();
		return {
			code: code,
			json: (file:String) -> {
				var b = new StringBuf();
				b.add("{\"version\":3,\"file\":" + Printer.quote(file) + ",\"sourceRoot\":\"\",\"sources\":[");
				b.add([for (s in sources) Printer.quote(url(s))].join(","));
				b.add("],");
				if (withContent) b.add(content(sources));
				b.add("\"names\":[" + [for (s in names) Printer.quote(s)].join(",") + "],");
				b.add("\"mappings\":\"" + mappings.toString() + "\"}");
				b.toString();
			}
		};
	}

	// the `sourcesContent` field
	public static function content(sources:Array<String>):String
		return "\"sourcesContent\":[" + [
			for (s in sources) try Printer.quote(sys.io.File.getBytes(s).toString()) catch (_:Dynamic) "null"
		].join(",") + "],";

	static function url(file:String):String {
		var p = core.Path.getFullPath(file).split("\\").join("/");
		return StringTools.startsWith(p, "/") ? "file://" + p : "file:///" + p;
	}

	function where(p:Pos):{line:Int, col:Int} {
		var k = p.pfile + ":" + p.pmin;
		var r = lines.get(k);
		if (r == null) {
			var lc = syntax.Lexer.findPos(p);
			r = {line: lc.line - 1, col: lc.column};
			lines.set(k, r);
		}
		return r;
	}

	static final DIGITS = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";

	static function vlq(b:StringBuf, n:Int) {
		var v = n < 0 ? ((-n) << 1) | 1 : n << 1;
		do {
			var d = v & 31;
			v >>>= 5;
			if (v > 0) d |= 32;
			b.addChar(StringTools.fastCodeAt(DIGITS, d));
		} while (v > 0);
	}
}
