package codec;

import haxe.io.BytesInput;
import haxe.io.BytesOutput;

/** A record written to bytes and read back, through haxe.io. */
class Record {
    public var id:Int;
    public var weight:Float;
    public var name:String;

    public function new(id:Int, weight:Float, name:String) {
        this.id = id;
        this.weight = weight;
        this.name = name;
    }

    public function write(o:BytesOutput):Void {
        o.writeInt32(id);
        o.writeDouble(weight);
        o.writeByte(name.length);
        o.writeString(name);
    }

    public static function read(i:BytesInput):Record {
        var id = i.readInt32();
        var w = i.readDouble();
        var n = i.readByte();
        return new Record(id, w, i.readString(n));
    }
}
