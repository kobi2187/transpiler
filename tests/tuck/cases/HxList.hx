// haxe.ds.List through neutral_std's extern: a Tuck Seq (HxList_*), its first,
// last and pop the emitter's. expected: what `haxe --interp` prints.
class HxList {
    static function main():Void {
        var l = new List<Int>();
        l.add(2);
        l.add(3);
        l.push(1);
        Sys.println(l.length + " " + l.first() + " " + l.last() + " " + l.isEmpty());
        var total = 0;
        for (x in l) total += x;
        Sys.println(total + " " + l.join(","));
        var p = l.pop();
        l.remove(3);
        Sys.println(p + " " + l.length + " " + l.first());
        l.clear();
        Sys.println(l.isEmpty() + " " + l.length);
    }
}
