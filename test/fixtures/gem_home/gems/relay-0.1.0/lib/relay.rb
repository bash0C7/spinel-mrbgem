module Relay
  class Hub
    def initialize
      @handlers = {}
    end

    def on(name, &blk)
      @handlers[name] = blk
      self
    end

    def fire(name, x)
      Thread.new do
        Thread.current.report_on_exception = false
        @handlers[name].call(x)
      end.value
    end

    def fire_all(name, xs)
      xs.map { |x| handle(name, x) }.map(&:value)
    end

    def handle(name, x)
      Thread.new do
        Thread.current.report_on_exception = false
        @handlers[name].call(x)
      end
    end

    def guard(name, x)
      Thread.new do
        @handlers[name].call(x)
      rescue ArgumentError => e
        "rescued #{e.message}"
      end.value
    end

    def tid
      Thread.current.object_id
    end

    def now(name, x)
      @handlers[name].call(x)
    end

    def twice(x)
      yield(yield(x))
    end

    def start(name, x)
      @t = Thread.new do
        Thread.current.report_on_exception = false
        @handlers[name].call(x)
      end
      self
    end

    def join
      @t.value
    end

    def spawn_yield(x, &b)
      Thread.new do
        Thread.current.report_on_exception = false
        b.call(x)
      end.value
    end
  end

  def self.on_go(&blk)
    @go = blk
    nil
  end

  def self.on_poke(&blk)
    @poke = blk
    nil
  end

  def self.go(s)
    Thread.new do
      Thread.current.report_on_exception = false
      @go.call(s)
    end
    sleep 0.2
    "go-" + s
  end

  def self.label(s)
    "name-" + s
  end

  def self.poke(s)
    @poke.call(s).to_s
  end
end
