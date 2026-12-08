// GAPS.md, "Text: UTF-16 units against UTF-8 bytes". A Java String is UTF-16:
// length() counts 16-bit units and charAt indexes them. Tuck's str is UTF-8,
// so offsets and lengths differ outside ASCII. expected/gap_utf16.out is
// Java's output.

class Utf16 {
    public static void main(String[] args) {
        String s = "héllo";
        System.out.println(s.length());          // 5 (6 UTF-8 bytes)
        System.out.println((int) s.charAt(1));   // 233, the é
        System.out.println(s.indexOf("l"));      // 2 (3 in bytes)
        System.out.println(s.substring(0, 2).equals("h\u00e9"));   // true
        String e = "a😀b";
        System.out.println(e.length());          // 4: the emoji is two units
    }
}
