module Tally
  module Util
    def self.pairs(h)
      h.map { |k, v| "#{k}=#{v}" }.sort
    end

    def self.split(s)
      s.split(",")
    end
  end
end
