require "test/unit"
require "tmpdir"
require "open3"
require "fileutils"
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
  GEM_HOME = File.expand_path("fixtures/gem_home", __dir__)
  TINY_TEXT = File.join(GEM_HOME, "gems/tiny-text-0.1.0")
  Gems = Struct.new(:specs) do
    def find_by_name(name) = specs.find { _1.name == name } || raise(Gem::MissingSpecError.new(name, nil))
  end

  def entry(name, ret, *params, mod: "Calc", cname: "sp_#{mod}_s_#{name}") = SpinelMrbgem::Entry.new(mod:, name:, cname:, ret:, params:)

  def library(entries, runtime_dir: "/rt", cflags: [], libs: ["m", "crypt"], ldflags: [], sources: [], newlib: false, classes: []) =
    SpinelMrbgem::Library.new(name: "calc", kernel_c: "/* kernel */\n", kernel_h: "/* header */\n", entries:,
                         runtime_dir:, defines: ["SP_INT_OVERFLOW_MODE_RAISE"], cflags:, libs:, ldflags:, sources:, newlib:, classes:)

  TALLY = File.join(GEM_HOME, "gems/tally-0.1.0")

  def tally_spec = Gem::Specification.load(File.join(GEM_HOME, "specifications/tally-0.1.0.gemspec"))

  def tally_classes = [
    SpinelMrbgem::Klass.new(path: "Tally", kind: "module", superclass: nil),
    SpinelMrbgem::Klass.new(path: "Tally::Counter", kind: "class", superclass: nil),
    SpinelMrbgem::Klass.new(path: "Tally::Error", kind: "exception", superclass: "StandardError"),
    SpinelMrbgem::Klass.new(path: "Tally::Loud", kind: "class", superclass: "Tally::Counter"),
    SpinelMrbgem::Klass.new(path: "Tally::Util", kind: "module", superclass: nil),
  ]

  def tally_gem(dir)
    SpinelMrbgem::CLI.run(["--gem", "tally", "-d", dir], spinel: SpinelMrbgem::Spinel.new(bin: spinel), gems: Gems.new([tally_spec]))
    File.join(dir, "picoruby-tally")
  end

LIVELY = File.join(GEM_HOME, "gems/lively-0.1.0")

def lively_spec = Gem::Specification.load(File.join(GEM_HOME, "specifications/lively-0.1.0.gemspec"))

def fluxpinel_spinel = ENV.fetch("FLUXPINEL_SPINEL", "")

def fluxpinel? = !fluxpinel_spinel.empty? && File.file?(File.join(SpinelMrbgem::Spinel.new(bin: fluxpinel_spinel).root, "fluxpinel", "src", "fluxpinel_embed.h"))

def lively_dynamic_gem(dir, spinel: SpinelMrbgem::Spinel.new(bin: fluxpinel_spinel))
  SpinelMrbgem::CLI.run(["--gem", "lively", "--dynamic", "-d", dir], spinel:, gems: Gems.new([lively_spec]))
  File.join(dir, "picoruby-lively")
end

def spinel_root(dir)
  FileUtils.mkdir_p([File.join(dir, "lib"), File.join(dir, "packages", "logger"), File.join(dir, "fluxpinel", "src")])
  FileUtils.touch([File.join(dir, "spinel"), File.join(dir, "lib", "spinel_rt.h")])
  SpinelMrbgem::Spinel.new(bin: File.join(dir, "spinel"))
end

  def relay_spec = Gem::Specification.load(File.join(GEM_HOME, "specifications/relay-0.1.0.gemspec"))

  def relay_gem(dir)
    SpinelMrbgem::CLI.run(["--gem", "relay", "-d", dir], spinel: SpinelMrbgem::Spinel.new(bin: spinel), gems: Gems.new([relay_spec]))
    File.join(dir, "picoruby-relay")
  end

  def which(cmd) = ENV["PATH"].split(File::PATH_SEPARATOR).map { File.join(_1, cmd) }.find { File.executable?(_1) }.to_s

  def spinel = ENV.fetch("SPINEL") { which("spinel") }

  def calc_gem(dir, *flags)
    SpinelMrbgem::CLI.run([CALC, *CALC_ENTRIES, "-d", dir, *flags], spinel: SpinelMrbgem::Spinel.new(bin: spinel))
    File.join(dir, "picoruby-calc")
  end

  def tiny_text_spec = Gem::Specification.load(File.join(GEM_HOME, "specifications/tiny-text-0.1.0.gemspec"))

  def gems = Gems.new([tiny_text_spec])

  def tiny_text_gem(dir, *flags)
    SpinelMrbgem::CLI.run(["--gem", "tiny-text", "-d", dir, *flags], spinel: SpinelMrbgem::Spinel.new(bin: spinel), gems:)
    File.join(dir, "picoruby-tiny_text")
  end

  def calc_tree(dir, cc: nil)
    lib = SpinelMrbgem::Spinel.new(bin: spinel).compile(CALC, CALC_ENTRIES, name: "calc", cc:)
    SpinelMrbgem::Mrbgem.generate(lib, File.join(dir, "gen"))
    [File.join(dir, "gen"), lib]
  end

  def runtime_sources(gen) = Dir[File.join(gen, "src", "*.c")].reject { File.basename(_1) == "binding.c" }
end
