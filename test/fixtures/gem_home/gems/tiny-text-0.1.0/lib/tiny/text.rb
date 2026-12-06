require "tiny/text/count"

module TinyText
  module_function

  def shout(s) = s.upcase + "!"

  def vowels(s) = Count.vowels(s)

  def ratio(a, b) = a / b

  def squeeze(s)
    s.squeeze!
    s
  end

  def pad(s, width: 4) = s.ljust(width)

  def secret(n) = n * 2
  private_class_method :secret

  def plain(x) = x
end
