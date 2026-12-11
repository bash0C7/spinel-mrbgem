require "test_helper"

class TestDynamicIntegration < Test::Unit::TestCase
  ROOT = ENV.fetch("PICORUBY_ROOT", "")

  PROGRAM = <<~RUBY
    g = Lively::Greeter.new("ann", loud: true)
    p g.say_hello("bob"), g.say_bye
    p g.shout_now, g.shout_a("b", "c")
    p Lively.twice_ab
    p g.label(8), g.table.keys, g.table.values, g.twin.name
    begin
      g.fail!
    rescue Lively::Error => e
      p [e.class, e.message]
    end
    begin
      g.nothing
    rescue NoMethodError
      p :no_method
    end
  RUBY

  EXPECTED = <<~OUT
    "hello bob"
    "bye you"
    "NOW"
    "ABC"
    "abab"
    "ANN....."
    ["ann"]
    [[5, 3]]
    "ann2"
    [Lively::Error, "failed for ann"]
    :no_method
  OUT

  EXTRAS = {
    mruby: [<<~RUBY, %("IT!"\ntrue\nfalse\ntrue\nhtrue itrue \n)],
      p g.shout_it { |t| t + "!" }
      p g.respond_to?(:shout_x), g.respond_to?(:other), Lively.respond_to?(:twice_x)
      g.each_char_of("hi") { |c, loud| print c, loud, " " }
      puts
    RUBY
    mrubyc: [<<~RUBY, "NotImplementedError\n"],
      begin
        g.shout_it { |t| t }
      rescue NotImplementedError => e
        p e.class
      end
    RUBY
  }.freeze

  VMS = {
    mruby: ["picoruby", <<~RB],
      conf.cc.defines << "MRB_INT64"
      conf.cc.defines << "MRB_NO_BOXING"
      conf.cc.defines << "MRB_UTF8_STRING"
      conf.picoruby(alloc_estalloc: false)
      conf.gembox "minimum"
      conf.gem core: "picoruby-bin-picoruby"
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

  def test_the_lively_program_answers_as_in_cruby
    program = PROGRAM + EXTRAS[:mruby][0]
    out, status = Open3.capture2e(RbConfig.ruby, "-I", File.join(Fixtures::LIVELY, "lib"), "-rlively", "-e", program)
    assert_equal [true, EXPECTED + EXTRAS[:mruby][1]], [status.success?, out]
  end

  VMS.each do |vm, (bin, config)|
    define_method("test_a_gem_that_fluxpinel_runs_builds_into_#{vm}_and_runs") do
      omit("FLUXPINEL_SPINEL (a built spinel whose fluxpinel has src/fluxpinel_embed.h), cc and PICORUBY_ROOT are required") if !Fixtures.fluxpinel? || Fixtures.which("cc").empty? || !File.exist?(File.join(ROOT, "Rakefile"))
      Dir.mktmpdir do |dir|
        gem = nil
        capture_output { gem = Fixtures.lively_dynamic_gem(dir) }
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
        extra, extra_out = EXTRAS.fetch(vm)
        File.write("#{dir}/prog.rb", (vm == :mrubyc ? %(require "lively"\n) : "") + PROGRAM + extra)
        out, = Open3.capture2e("#{dir}/build/host/bin/#{bin}", "#{dir}/prog.rb")
        assert_equal EXPECTED + extra_out, out
      end
    end
  end
end
