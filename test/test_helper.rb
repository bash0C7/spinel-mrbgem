require "test/unit"
require "tmpdir"
require "open3"
require "spinel_mrbgem"
require "rake"

module MRuby
  class CrossBuild; end
end

module Fixtures
  module_function

  CALC = File.expand_path("fixtures/calc.rb", __dir__)
  CALC_ENTRIES = %w[Calc.add Calc.half Calc.greet Calc.even? Calc.check Calc.nully Calc.blen Calc.ignore Calc.slot Calc.count].freeze
  CALL_HOST = File.expand_path("fixtures/call_host.c", __dir__)

  def entry(name, ret, *params, mod: "Calc", cname: "sp_#{mod}_s_#{name}") = SpinelMrbgem::Entry.new(mod:, name:, cname:, ret:, params:)

  def library(entries, runtime_dir: "/rt", cflags: [], libs: ["m", "crypt"], ldflags: [], sources: [], newlib: false) =
    SpinelMrbgem::Library.new(name: "calc", kernel_c: "/* kernel */\n", kernel_h: "/* header */\n", entries:,
                         runtime_dir:, defines: ["SP_INT_OVERFLOW_MODE_RAISE"], cflags:, libs:, ldflags:, sources:, newlib:)

  def which(cmd) = ENV["PATH"].split(File::PATH_SEPARATOR).map { File.join(_1, cmd) }.find { File.executable?(_1) }.to_s

  def spinel = ENV.fetch("SPINEL") { which("spinel") }

  def calc_gem(dir, *flags)
    SpinelMrbgem::CLI.run([CALC, *CALC_ENTRIES, "-d", dir, *flags], spinel: SpinelMrbgem::Spinel.new(bin: spinel))
    File.join(dir, "picoruby-calc")
  end

  def calc_tree(dir, cc: nil)
    lib = SpinelMrbgem::Spinel.new(bin: spinel).compile(CALC, CALC_ENTRIES, name: "calc", cc:)
    SpinelMrbgem::Mrbgem.generate(lib, File.join(dir, "gen"), vm: true, workers: 0)
    [File.join(dir, "gen"), lib]
  end

  def runtime_sources(gen) = Dir[File.join(gen, "src", "*.c")].reject { File.basename(_1) == "binding.c" }
end
