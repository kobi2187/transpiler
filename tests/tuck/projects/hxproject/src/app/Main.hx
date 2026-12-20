package app;

import codec.Record;
import haxe.io.Bytes;
import haxe.io.BytesBuffer;
import haxe.io.BytesInput;
import haxe.io.BytesOutput;
import haxe.io.FPHelper;

class Main {
    static function main():Void {
        var o = new BytesOutput();
        o.writeByte(7);
        o.writeInt32(-5);
        o.writeFloat(1.5);
        o.writeUInt16(513);
        new Record(42, -2.25, "box").write(o);
        var b = o.getBytes();
        Sys.println(b.length + " " + b.toHex());
        var i = new BytesInput(b);
        Sys.println(i.readByte() + " " + i.readInt32() + " " + i.readFloat() + " " + i.readUInt16());
        var r = Record.read(i);
        Sys.println(r.id + " " + r.weight + " " + r.name + " " + i.position + "/" + i.length);
        var bb = new BytesBuffer();
        bb.addByte(1);
        bb.addInt32(258);
        bb.addString("ok");
        bb.addDouble(0.5);
        Sys.println(bb.getBytes().toHex());
        Sys.println(FPHelper.floatToI32(1.0) + " " + FPHelper.i32ToFloat(1069547520) + " " + FPHelper.i64ToDouble(0, 1072693248));
        var big = new BytesInput(Bytes.ofString("\x01\x02"));
        big.bigEndian = true;
        Sys.println(big.readUInt16());
    }
}
