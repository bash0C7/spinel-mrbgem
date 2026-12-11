module Lively
  module Format
    def self.pad(text, width)
      text.ljust(width, ".")
    end
  end
end
