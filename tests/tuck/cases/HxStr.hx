// Haxe's String methods and StringTools, typed without a target: haxecompat's
// String_* and StringTools_* (neutral_std's extern StringTools). expected: `haxe --interp`.
class HxStr {
    static function main():Void {
        var s = "Hello, World";
        Sys.println(s.length + " " + s.charAt(1) + " " + s.charCodeAt(1));
        Sys.println(s.indexOf("o") + " " + s.indexOf("o", 5) + " " + s.lastIndexOf("o") + " " + s.lastIndexOf("o", 5) + " " + s.indexOf("zz"));
        Sys.println(s.substr(7) + "|" + s.substr(7, 3) + "|" + s.substr(-5) + "|" + s.substr(-5, 2));
        Sys.println(s.substring(7) + "|" + s.substring(7, 9) + "|" + s.substring(9, 7) + "|" + s.substring(-3, 2));
        Sys.println(s.toUpperCase() + " " + s.toLowerCase() + " " + s.split(", ").length + " " + s.split("").length);
        Sys.println(String.fromCharCode(65) + s.toString() + StringTools.trim("  x  ") + StringTools.startsWith(s, "He") + StringTools.replace(s, "l", "L") + StringTools.hex(255, 4));
        var code = StringTools.fastCodeAt(s, 0);
        Sys.println(code + " " + StringTools.isEof(StringTools.fastCodeAt(s, 99)) + " " + StringTools.lpad("7", "0", 3) + StringTools.contains(s, "World"));
    }
}
