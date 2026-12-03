package jsimport;

import JsImport;

class Deep {
	public static function hello():String return new Hello().hi();

	// (Point as a type only)
	public static function x(p:Point):Int return p.x;

	public static function show(p:Null<Point>):String return p == null ? "none" : "" + p.x;
}
