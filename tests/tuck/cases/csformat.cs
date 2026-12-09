using System;

public class Program
{
    public static void Main(string[] args)
    {
        double[] xs = { 1e15, 1e20, 0.00001, 0.0001, 1e14, 123456789012345.6, 0.1 + 0.2, 1.0 / 3.0, -2.5, 1e16, 12345678901234567.0, 1e17, 1.5e17, 1.25e-5, 0.000123, 7.0, -0.0, 0.0, 100.0, 1e300, 2.5e-300, 0.5, -0.001 };
        foreach (var x in xs)
        {
            Console.WriteLine(x);
        }
        double zero = 0.0;
        Console.WriteLine(zero / zero);
        Console.WriteLine(1.0 / zero);
        Console.WriteLine(-1.0 / zero);
        bool t = xs.Length > 3;
        Console.WriteLine(t);
        Console.WriteLine("t=" + t + " f=" + !t);
        Console.WriteLine($"{xs[0]} and {xs[7]}");
    }
}
