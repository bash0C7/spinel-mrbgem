require "tally/util"

module Tally
  class Error < StandardError; end

  class Counter
    attr_reader :name, :n

    def initialize(name, start: 0)
      @name = name
      @n = start
    end

    def bump(k = 1)
      raise Error, "negative step" if k < 0
      @n += k
      self
    end

    def label(sep)
      name + sep + n.to_s
    end

    def steps(k)
      (1..k).map { |i| yield(@n + i) }
    end

    def stamp(s)
      s << "!"
      s
    end

    def twin
      Counter.new(name + "2", start: n)
    end

    def self.zero
      Counter.new("zero")
    end
  end

  class Loud < Counter
    def shout
      name.upcase
    end
  end
end
