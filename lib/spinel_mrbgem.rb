# Packs a spinel-compiled Ruby kernel as a PicoRuby mrbgem, for the mruby and mruby/c VMs.
module SpinelMrbgem
  class Error < StandardError; end
end

require "spinel_mrbgem/spinel"
require "spinel_mrbgem/glue"
require "spinel_mrbgem/binding"
require "spinel_mrbgem/dynamic"
require "spinel_mrbgem/proxy"
require "spinel_mrbgem/mrbgem"
require "spinel_mrbgem/rubygem"
require "spinel_mrbgem/cli"
