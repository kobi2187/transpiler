using System;
using System.Collections.Generic;
using System.Text;

public static class Words
{
    public static string Shout(string s)
    {
        return s.Trim().ToUpper() + "!";
    }

    public static List<string> LongWords(string text, int min)
    {
        var result = new List<string>();
        foreach (var w in text.Split(' '))
        {
            if (w.Length >= min && !result.Contains(w)) result.Add(w);
        }
        return result;
    }

    public static Dictionary<string, int> Histogram(List<string> words)
    {
        var h = new Dictionary<string, int>();
        foreach (var w in words)
        {
            if (h.ContainsKey(w)) h[w] = h[w] + 1;
            else h.Add(w, 1);
        }
        return h;
    }
}

public class Program
{
    public static void Main(string[] args)
    {
        string s = "  Hello, World  ";
        Console.WriteLine(Words.Shout(s));
        string t = s.Trim();
        Console.WriteLine(t.Contains("World") + " " + t.StartsWith("Hell") + " " + t.EndsWith("x"));
        Console.WriteLine(t.IndexOf("o") + " " + t.LastIndexOf("o") + " " + t.IndexOf("z"));
        Console.WriteLine(t.Substring(7) + "|" + t.Substring(0, 5) + "|" + t.ToLower());
        Console.WriteLine(t.Replace("l", "L"));
        Console.WriteLine(string.Join("-", new List<string> { "a", "b", "c" }));
        Console.WriteLine(string.IsNullOrEmpty("") + " " + string.IsNullOrEmpty(t));

        var words = Words.LongWords("the quick brown fox jumps over the lazy brown dog", 4);
        Console.WriteLine(words.Count + ": " + string.Join(",", words));
        words.Insert(1, "INSERTED");
        words.RemoveAt(0);
        words.Remove("jumps");
        Console.WriteLine(string.Join(",", words) + " idx=" + words.IndexOf("lazy"));
        words.Reverse();
        Console.WriteLine(string.Join(",", words));
        var nums = new List<int> { 5, 3, 9, 1 };
        nums.Sort();
        nums.AddRange(new List<int> { 7, 7 });
        Console.WriteLine(string.Join(" ", nums) + " has9=" + nums.Contains(9));
        nums.Clear();
        Console.WriteLine("cleared " + nums.Count);

        var h = Words.Histogram(new List<string> { "x", "y", "x", "z", "x", "y" });
        Console.WriteLine(h["x"] + " " + h["y"] + " " + h["z"] + " n=" + h.Count);
        h.Remove("y");
        Console.WriteLine(h.ContainsKey("y") + " " + h.ContainsKey("z") + " n=" + h.Count);
        foreach (var k in h.Keys) Console.WriteLine("key " + k);

        var sb = new StringBuilder();
        for (int i = 0; i < 3; i++)
        {
            sb.Append(i);
            sb.Append(',');
        }
        sb.AppendLine("end");
        sb.Append("tail");
        Console.Write(sb.ToString());
        Console.WriteLine();
        var sb2 = new StringBuilder("start:");
        sb2.Append(2.5);
        sb2.Append(true);
        Console.WriteLine(sb2.ToString() + " len=" + sb2.Length);
    }
}
