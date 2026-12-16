// haxe.io.Bytes, through the converter's extern Bytes (neutral_std) and
// haxecompat's Bytes_*: a Seq[u8] in Tuck. expected: what `haxe --interp` prints.
import haxe.io.Bytes;

class HxBytes {
    static function main():Void {
        var b = Bytes.alloc(12);
        b.set(0, 300);   // stored modulo 256
        b.set(1, 7);
        Sys.println(b.get(0) + " " + b.get(1) + " " + b.length);
        var c = b.sub(1, 2);
        Sys.println(c.get(0) + " " + c.length);
        b.setInt32(4, -2);
        b.setFloat(8, 1.5);
        Sys.println(b.getInt32(4) + " " + b.getUInt16(4) + " " + b.getFloat(8) + " " + b.toHex());
        var d = Bytes.alloc(8);
        d.setDouble(0, -0.25);
        Sys.println(d.getDouble(0) + " " + d.toHex());
        var s = Bytes.ofString("héllo");
        // only the sign of compare is Haxe's contract: js gives the difference
        Sys.println(s.length + " " + s.getString(1, 2) + " " + (s.compare(b) > 0) + " " + (b.compare(b) == 0));
        var e = Bytes.alloc(3);
        e.blit(0, s, 0, 3);
        e.fill(1, 2, 65);
        Sys.println(e.toString());
    }
}
