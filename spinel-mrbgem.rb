$LOAD_PATH.unshift(File.expand_path("lib", __dir__))
require "spinel_mrbgem"

begin
  exit SpinelMrbgem::CLI.run(ARGV)
rescue SpinelMrbgem::Error => e
  warn e.message
  exit 1
end
