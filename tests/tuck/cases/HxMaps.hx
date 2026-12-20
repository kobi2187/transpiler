// Haxe's Map (a StringMap or IntMap underneath), through the converter's extern
// map classes and haxecompat's HxMap_*. expected: what `haxe --interp` prints.
class HxMaps {
    static function main():Void {
        var ages = new Map<String, Int>();
        ages.set("ann", 31);
        ages["bob"] = 27;
        Sys.println(ages.get("ann") + " " + ages["bob"] + " " + ages.exists("cy"));
        ages.remove("ann");
        Sys.println(ages.exists("ann"));
        var names = [1 => "one", 2 => "two"];
        names.set(3, "three");
        var total = 0;
        for (k in names.keys()) total += k;
        var text = 0;
        for (v in names) text += v.length;
        Sys.println(total + " " + text);
        var n = 0;
        for (k => v in names) if (v.length == 3) n += k;
        Sys.println(n);
        var c = names.copy();
        c.set(1, "uno");
        Sys.println(names.get(1) + " " + c.get(1));
        var v = ages.get("bob");
        if (v != null) Sys.println("bob " + v);
    }
}
