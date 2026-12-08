# The Crystal probe: a class, loops, an array, string building.
# expected/crprobe.out is what Crystal's build prints.

class Counter
  property n : Int32

  def initialize(@n : Int32)
  end

  def inc(by : Int32)
    @n += by
  end
end

def fib(n : Int32) : Int32
  a = 0
  b = 1
  n.times do
    t = a + b
    a = b
    b = t
  end
  a
end

def classify(x : Int32) : String
  if x < 0
    return "neg"
  elsif x == 0
    return "zero"
  end
  "pos"
end

def main
  c = Counter.new(3)
  c.inc(4)
  puts "counter " + c.n.to_s
  xs = [5, 3, 8]
  xs << 1
  total = 0
  xs.each do |x|
    total += x
  end
  puts "fib " + fib(10).to_s + " total " + total.to_s + " " + xs.size.to_s
  puts classify(-2) + " " + classify(0) + " " + classify(7)
end

main
