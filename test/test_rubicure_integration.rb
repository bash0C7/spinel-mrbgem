require "test_helper"
require "bundler"

class TestRubicureIntegration < Test::Unit::TestCase
  ROOT = ENV.fetch("PICORUBY_ROOT", "")
  EXAMPLE = File.expand_path("../examples/rubicure", __dir__)
  GEM_HOME = File.join(EXAMPLE, "gem_home")
  ENUM_EXT = File.join(ROOT, "mrbgems/picoruby-mruby/lib/mruby/mrbgems/mruby-enum-ext")

  VMS = {
    mruby: ["picoruby", <<~RB],
      conf.cc.defines << "MRB_INT64"
      conf.cc.defines << "MRB_NO_BOXING"
      conf.cc.defines << "MRB_UTF8_STRING"
      conf.picoruby(alloc_estalloc: false)
      conf.gembox "minimum"
      conf.gem core: "picoruby-bin-picoruby"
      conf.gem gemdir: #{ENUM_EXT.inspect}
    RB
    mrubyc: ["femtoruby", <<~RB],
      conf.cc.defines << "PICORB_INT64"
      conf.cc.defines << "MRBC_TICK_UNIT=4"
      conf.cc.defines << "MRBC_TIMESLICE_TICK_COUNT=3"
      conf.cc.defines << "MRBC_USE_STRING_UTF8"
      conf.femtoruby(alloc_libc: false)
      conf.gembox "minimum"
      conf.gem core: "picoruby-require"
    RB
  }.freeze

  def setup
    omit("FLUXPINEL_SPINEL, cc, PICORUBY_ROOT and the gems of examples/rubicure in gem_home are required") if !Fixtures.fluxpinel? || Fixtures.which("cc").empty? ||
                                                                                                         !File.exist?(File.join(ROOT, "Rakefile")) ||
                                                                                                         !File.file?(File.join(GEM_HOME, "specifications/rubicure-4.2.3.gemspec"))
  end

  VMS.each do |vm, (bin, config)|
    define_method("test_rubicure_runs_on_#{vm}") do
      Dir.mktmpdir do |dir|
        gem = generate(dir)
        File.write("#{dir}/build.rb", <<~RB)
          MRuby::Build.new do |conf|
            conf.toolchain
            conf.cc.defines << "PICORB_PLATFORM_POSIX"
          #{config.gsub(/^/, '  ')}  conf.gem gemdir: #{gem.inspect}
          end
        RB
        out, status = Open3.capture2e({ "MRUBY_CONFIG" => "#{dir}/build.rb", "MRUBY_BUILD_DIR" => "#{dir}/build", "SPINEL" => Fixtures.fluxpinel_spinel },
                                      RbConfig.ruby, Gem.bin_path("rake", "rake"), "-j8", chdir: ROOT)
        assert status.success?, out.lines.last(30).join
        File.write("#{dir}/prog.rb", (vm == :mrubyc ? %(require "rubicure"\n) : "") + File.read("#{EXAMPLE}/prog.rb"))
        out, = Open3.capture3("#{dir}/build/host/bin/#{bin}", "#{dir}/prog.rb")
        assert_equal File.read("#{EXAMPLE}/prog.out"), out
      end
    end
  end

  #: (String) -> String
  def generate(dir)
    out, status = Bundler.with_unbundled_env do
      Open3.capture2e({ "GEM_HOME" => GEM_HOME, "GEM_PATH" => GEM_HOME, "SPINEL" => Fixtures.fluxpinel_spinel },
                      RbConfig.ruby, File.expand_path("../spinel-mrbgem.rb", __dir__), "--gem", "rubicure", "--dynamic", "-d", dir)
    end
    assert status.success?, out
    File.join(dir, "picoruby-rubicure")
  end
end
