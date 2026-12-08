# Crystal's language constructs, as the Crystal front end reads them:
# classes, properties and inheritance, super, enums and case/when (values,
# ranges, else), the implicit return, unless/until, the iteration blocks,
# floored // and %, true /, string interpolation, puts of several values,
# begin/rescue. Few library calls: those are the compat layer's.
# expected/crconstructs.out is what Crystal's build prints.
#
# Known gap (expected/crconstructs.gap is what the translation prints):
# Tuck has no exceptions, so `raise` ends the program (stderr, exit 1)
# instead of reaching the `rescue`.

enum Color
  Red
  Green
  Blue
end

class Shape
  property name : String

  def initialize(@name : String)
  end

  def area : Float64
    0.0
  end

  def label : String
    "#{@name}:#{area}"
  end
end

class Rect < Shape
  def initialize(@w : Float64, @h : Float64)
    super("rect")
  end

  def area : Float64
    @w * @h
  end
end

def describe(c : Color) : String
  case c
  when Color::Red
    "red"
  when Color::Green, Color::Blue
    "cool"
  else
    "?"
  end
end

def grade(n : Int32) : String
  case n
  when 90..100 then "A"
  when 80...90 then "B"
  else "C"
  end
end

def sum_to(n : Int32) : Int32
  total = 0
  1.upto(n) do |i|
    total += i
  end
  total
end

def first_above(xs : Array(Int32), limit : Int32) : Int32
  xs.each_with_index do |x, i|
    return i if x > limit
  end
  -1
end

def safe_div(a : Int32, b : Int32) : String
  begin
    raise "zero" if b == 0
    (a // b).to_s
  rescue ex
    "error: #{ex.message}"
  end
end

r = Rect.new(2.0, 3.5)
puts r.label
puts describe(Color::Red), describe(Color::Blue)
puts grade(95) + grade(85) + grade(10)
puts sum_to(10)
puts 17 // 5, -17 // 5, 17 % 5, -17 % 5, 7 / 2
sq = [] of Int32
5.times do |i|
  sq << i * i
end
puts "#{sq.size} #{sq[4]} #{first_above(sq, 5)}"
t = 0
until t >= 10
  t += 3
end
puts "t=#{t}" unless t < 0
puts safe_div(7, 2), safe_div(1, 0)
