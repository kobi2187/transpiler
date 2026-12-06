using System;
using System.Collections.Generic;
using System.Text;

namespace Demo
{
    public interface IShape
    {
        double Area();
        string Name { get; }
    }

    public class Circle : IShape
    {
        private readonly double radius;
        public Circle(double r) { radius = r; }
        public double Area() => Math.PI * radius * radius;
        public string Name => "circle";
    }

    public class Rect : IShape
    {
        public double W { get; set; }
        public double H { get; set; }
        public Rect(double w, double h) { W = w; H = h; }
        public double Area() { return W * H; }
        public string Name { get { return "rect"; } }
    }

    public enum Color { Red, Green, Blue }

    public static class Util
    {
        public const int Limit = 10;

        public static int Fib(int n)
        {
            if (n < 2) return n;
            int a = 0, b = 1;
            for (int i = 2; i <= n; i++)
            {
                int t = a + b;
                a = b;
                b = t;
            }
            return b;
        }

        public static string Join(List<int> xs, string sep)
        {
            var sb = new StringBuilder();
            for (int i = 0; i < xs.Count; i++)
            {
                if (i > 0) sb.Append(sep);
                sb.Append(xs[i]);
            }
            return sb.ToString();
        }

        public static string Describe(Color c)
        {
            switch (c)
            {
                case Color.Red: return "warm";
                case Color.Blue: return "cool";
                default: return "plain";
            }
        }
    }

    public class Program
    {
        public static void Main(string[] args)
        {
            var shapes = new List<IShape> { new Circle(1.0), new Rect(2.0, 3.5) };
            double total = 0;
            foreach (var s in shapes)
            {
                Console.WriteLine(s.Name + " " + s.Area());
                total += s.Area();
            }
            Console.WriteLine("total " + total);
            var fibs = new List<int>();
            for (int i = 0; i < Util.Limit; i++) fibs.Add(Util.Fib(i));
            Console.WriteLine(Util.Join(fibs, ","));
            var counts = new Dictionary<string, int>();
            foreach (var w in "a b a c b a".Split(' '))
            {
                if (counts.ContainsKey(w)) counts[w]++;
                else counts[w] = 1;
            }
            Console.WriteLine(counts["a"] + " " + counts["b"] + " " + counts.Count);
            Console.WriteLine(Util.Describe(Color.Red) + Util.Describe(Color.Green));
            string s2 = $"fib10={Util.Fib(10)} ok={total > 5}";
            Console.WriteLine(s2);
            int x = 7;
            x %= 4;
            Console.WriteLine(x == 3 ? "three" : "other");
        }
    }
}
