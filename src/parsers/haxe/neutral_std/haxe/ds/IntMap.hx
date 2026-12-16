
package haxe.ds;
extern class IntMap<T> implements haxe.Constraints.IMap<Int, T> {
	function new():Void;
	function set(key:Int, value:T):Void;
	function get(key:Int):Null<T>;
	function exists(key:Int):Bool;
	function remove(key:Int):Bool;
	function keys():Iterator<Int>;
	function iterator():Iterator<T>;
	function keyValueIterator():KeyValueIterator<Int, T>;
	function copy():IntMap<T>;
	function toString():String;
	function clear():Void;
}
