// The Haxe-to-XLang converter's haxe.io.Output: Haxe's own (std/haxe/io/Output.hx)
// with its target branches resolved to the portable one, and every read
// or write of the bytes through haxe.io.Bytes' API (neutral_std's extern),
// so that a program typed for any target converts the same.
package haxe.io;

class Output {
	public var bigEndian(default, set):Bool;

	public function writeByte(c:Int):Void {
		throw new haxe.exceptions.NotImplementedException();
	}

	public function writeBytes(s:Bytes, pos:Int, len:Int):Int {
		if (pos < 0 || len < 0 || pos + len > s.length)
			throw Error.OutsideBounds;
		
		var k = len;
		while (k > 0) {
			writeByte(s.get(pos));
			
			pos++;
			k--;
		}
		return len;
	}

	public function flush() {}

	public function close() {}

	function set_bigEndian(b) {
		bigEndian = b;
		return b;
	}

	public function write(s:Bytes):Void {
		var l = s.length;
		var p = 0;
		while (l > 0) {
			var k = writeBytes(s, p, l);
			if (k == 0)
				throw Error.Blocked;
			p += k;
			l -= k;
		}
	}

	public function writeFullBytes(s:Bytes, pos:Int, len:Int) {
		while (len > 0) {
			var k = writeBytes(s, pos, len);
			pos += k;
			len -= k;
		}
	}

	public function writeFloat(x:Float) {
		writeInt32(FPHelper.floatToI32(x));
	}

	public function writeDouble(x:Float) {
		var t = Bytes.alloc(8);
		t.setDouble(0, x);
		for (i in 0...8) writeByte(t.get(bigEndian ? 7 - i : i));
	}

	public function writeInt8(x:Int) {
		if (x < -0x80 || x >= 0x80)
			throw Error.Overflow;
		writeByte(x & 0xFF);
	}

	public function writeInt16(x:Int) {
		if (x < -0x8000 || x >= 0x8000)
			throw Error.Overflow;
		writeUInt16(x & 0xFFFF);
	}

	public function writeUInt16(x:Int) {
		if (x < 0 || x >= 0x10000)
			throw Error.Overflow;
		if (bigEndian) {
			writeByte(x >> 8);
			writeByte(x & 0xFF);
		} else {
			writeByte(x & 0xFF);
			writeByte(x >> 8);
		}
	}

	public function writeInt24(x:Int) {
		if (x < -0x800000 || x >= 0x800000)
			throw Error.Overflow;
		writeUInt24(x & 0xFFFFFF);
	}

	public function writeUInt24(x:Int) {
		if (x < 0 || x >= 0x1000000)
			throw Error.Overflow;
		if (bigEndian) {
			writeByte(x >> 16);
			writeByte((x >> 8) & 0xFF);
			writeByte(x & 0xFF);
		} else {
			writeByte(x & 0xFF);
			writeByte((x >> 8) & 0xFF);
			writeByte(x >> 16);
		}
	}

	public function writeInt32(x:Int) {
		if (bigEndian) {
			writeByte((x >>> 24) & 0xFF);
			writeByte((x >> 16) & 0xFF);
			writeByte((x >> 8) & 0xFF);
			writeByte(x & 0xFF);
		} else {
			writeByte(x & 0xFF);
			writeByte((x >> 8) & 0xFF);
			writeByte((x >> 16) & 0xFF);
			writeByte((x >>> 24) & 0xFF);
		}
	}

	public function prepare(nbytes:Int) {}

	public function writeInput(i:Input, ?bufsize:Int) {
		if (bufsize == null)
			bufsize = 4096;
		var buf = Bytes.alloc(bufsize);
		try {
			while (true) {
				var len = i.readBytes(buf, 0, bufsize);
				if (len == 0)
					throw Error.Blocked;
				var p = 0;
				while (len > 0) {
					var k = writeBytes(buf, p, len);
					if (k == 0)
						throw Error.Blocked;
					p += k;
					len -= k;
				}
			}
		} catch (e:Eof) {}
	}

	public function writeString(s:String, ?encoding:Encoding) {
		var b = Bytes.ofString(s); // UTF-8: the one encoding here
		
		writeFullBytes(b, 0, b.length);
	}
}
