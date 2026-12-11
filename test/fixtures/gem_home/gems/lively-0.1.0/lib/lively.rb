module Lively
  autoload :Format, "lively/format"

  class Error < StandardError; end

  WORDS = File.read(File.expand_path("../config/words.txt", __dir__)).split

  class Greeter
    WORDS.each do |word|
      define_method("say_#{word}") { |name = "you"| "#{word} #{name}" }
    end

    attr_reader :name

    def initialize(name, loud: false)
      @name = name
      @loud = loud
    end

    def method_missing(method, *args, &block)
      return super unless method.to_s.start_with?("shout_")
      text = "#{method.to_s.delete_prefix('shout_')}#{args.join}".upcase
      block ? block.call(text) : text
    end

    def respond_to_missing?(method, include_private = false)
      method.to_s.start_with?("shout_") || super
    end

    def label(width)
      Format.pad(@loud ? name.upcase : name, width)
    end

    def each_char_of(text)
      text.each_char { |c| yield c, @loud }
      self
    end

    def fail!
      raise Error, "failed for #{name}"
    end

    def table
      { name => WORDS.map { |w| w.length } }
    end

    def twin
      self.class.new(name + "2", loud: @loud)
    end
  end

  def self.method_missing(method, *args)
    return super unless method.to_s.start_with?("twice_")
    method.to_s.delete_prefix("twice_") * 2
  end

  def self.respond_to_missing?(method, include_private = false)
    method.to_s.start_with?("twice_") || super
  end
end
