// The Haxe-to-XLang converter's haxe.io.BytesInput: Haxe's own (std/haxe/io/BytesInput.hx)
// with its target branches resolved to the portable one, and every read
// or write of the bytes through haxe.io.Bytes' API (neutral_std's extern),
// so that a program typed for any target converts the same.
package haxe.io;

class BytesInput extends Input {
	var b:Bytes;
	
	var pos:Int;
	var len:Int;
	var totlen:Int;

	public var position(get, set):Int;

	public var length(get, never):Int;

	public function new(b:Bytes, ?pos:Int, ?len:Int) {
		if (pos == null)
			pos = 0;
		if (len == null)
			len = b.length - pos;
		if (pos < 0 || len < 0 || pos + len > b.length)
			throw Error.OutsideBounds;
		
		this.b = b;
		this.pos = pos;
		this.len = len;
		this.totlen = len;
	}

	inline function get_position():Int {
		return pos;
	}

	inline function get_length():Int {
		return totlen;
	}

	function set_position(p:Int):Int {
		if (p < 0)
			p = 0;
		else if (p > length)
			p = length;
		
		len = totlen - p;
		return pos = p;
	}

	public override function readByte():Int {
		if (this.len == 0)
			throw new Eof();
		len--;
		
		return b.get(pos++);
	}

	public override function readBytes(buf:Bytes, pos:Int, len:Int):Int {
		if (pos < 0 || len < 0 || pos + len > buf.length)
			throw Error.OutsideBounds;

		if (this.len == 0 && len > 0)
			throw new Eof();
		if (this.len < len)
			len = this.len;
		
		buf.blit(pos, b, this.pos, len);
		
		this.pos += len;
		this.len -= len;
		
		return len;
	}
}
