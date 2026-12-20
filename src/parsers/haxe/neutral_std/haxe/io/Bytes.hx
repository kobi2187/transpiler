// The Haxe-to-XLang converter's Bytes: the eval target's extern API, so a
// program typed for js calls Bytes methods instead of inlining ArrayBuffer views.

package haxe.io;
// @:coreApi
extern class Bytes {
	function new(length:Int, b:BytesData):Void;
	var length(default, null):Int;
	#if js
	// what a js program reads under @:privateAccess: its bytes as a Uint8Array,
	// which the converter reads as the Bytes themselves
	var b:js.lib.Uint8Array;
	#end
	function get(pos:Int):Int;
	function set(pos:Int, v:Int):Void;
	function blit(pos:Int, src:Bytes, srcpos:Int, len:Int):Void;
	function fill(pos:Int, len:Int, value:Int):Void;
	function sub(pos:Int, len:Int):Bytes;
	function compare(other:Bytes):Int;
	function getDouble(pos:Int):Float;
	function getFloat(pos:Int):Float;
	function setDouble(pos:Int, v:Float):Void;
	function setFloat(pos:Int, v:Float):Void;
	function getUInt16(pos:Int):Int;
	function setUInt16(pos:Int, v:Int):Void;
	function getInt32(pos:Int):Int;
	function getInt64(pos:Int):haxe.Int64;
	function setInt32(pos:Int, v:Int):Void;
	function setInt64(pos:Int, v:haxe.Int64):Void;
	function getString(pos:Int, len:Int, ?encoding:Encoding):String;
	function toString():String;
	function toHex():String;
	function getData():BytesData;
	static function alloc(length:Int):Bytes;
	@:pure
	static function ofString(s:String, ?encoding:Encoding):Bytes;
	static function ofData(b:BytesData):Bytes;
	static function ofHex(s:String):Bytes;
	static function fastGet(b:BytesData, pos:Int):Int;
}
