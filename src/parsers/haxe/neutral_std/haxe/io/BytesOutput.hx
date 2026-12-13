// The Haxe-to-XLang converter's haxe.io.BytesOutput: Haxe's own (std/haxe/io/BytesOutput.hx)
// with its target branches resolved to the portable one, and every read
// or write of the bytes through haxe.io.Bytes' API (neutral_std's extern),
// so that a program typed for any target converts the same.
package haxe.io;

class BytesOutput extends Output {
	var b:BytesBuffer;

	public var length(get, never):Int;

	public function new() {
		b = new BytesBuffer();
	}

	inline function get_length():Int {
		return b.length;
	}

	override function writeByte(c) {
		b.addByte(c);
	}

	override function writeBytes(buf:Bytes, pos, len):Int {
		b.addBytes(buf, pos, len);
		
		return len;
	}

	public function getBytes():Bytes {
		return b.getBytes();
	}
}
