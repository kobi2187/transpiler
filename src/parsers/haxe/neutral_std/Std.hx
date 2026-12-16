// The Haxe-to-XLang converter's Std: the target-neutral API, every function
// an extern call rather than the js target's inlined js.Boot code.
extern class Std {
	@:deprecated('Std.is is deprecated. Use Std.isOfType instead.')
	static function is(v:Dynamic, t:Dynamic):Bool;
	static function isOfType(v:Dynamic, t:Dynamic):Bool;
	static function downcast<T:{}, S:T>(value:T, c:Class<S>):S;
	@:deprecated('Std.instance() is deprecated. Use Std.downcast() instead.')
	static function instance<T:{}, S:T>(value:T, c:Class<S>):S;
	static function string(s:Dynamic):String;
	static function int(x:Float):Int;
	static function parseInt(x:String):Null<Int>;
	static function parseFloat(x:String):Float;
	static function random(x:Int):Int;
}
