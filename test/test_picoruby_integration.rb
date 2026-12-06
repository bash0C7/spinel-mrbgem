require "test_helper"

class TestPicoRubyIntegration < Test::Unit::TestCase
  ROOT = ENV.fetch("PICORUBY_ROOT", "")
  NATIVE = File.expand_path("fixtures/native.rb", __dir__)
  HW = File.expand_path("fixtures/hw", __dir__)

  CALC_PROGRAM = <<~RUBY
    print Calc.add(2, 3), " ", Calc.half(5.0), " ", Calc.half(3), " ", Calc.greet("world"), " "
    print Calc.even?(4), " ", Calc.even?(3), " ", Calc.nully.bytesize, " ", Calc.blen("a\\0bc"), " "
    print Calc.ignore(1).inspect, " ", Calc.slot(1), " ", Calc.count(0), " "
    begin; Calc.count(5); rescue TypeError => e; print "TypeError:", e.message, " "; end
    begin; Calc.check(-1); rescue ArgumentError => e; print "ArgumentError:", e.message, " "; end
    begin; Calc.add("2", 3); rescue TypeError; print "TypeError "; end
    begin; Calc.add(2.7, 1); rescue TypeError; print "TypeError "; end
    puts Calc.check(7)
  RUBY

  CALC_EXPECTED = "5 2.5 1.5 hi, world true false 3 4 nil 0.5 7 TypeError:no implicit conversion of nil into Integer " \
                  "ArgumentError:negative TypeError TypeError 7\n"

  TALLY_PROGRAM = <<~RUBY
    c = Tally::Counter.new("c", start: 5)
    p c.class, c.is_a?(Tally::Counter), c.bump(2).n, c.bump.n, c.label(":")
    s = "hey"
    c.stamp(s)
    t = c.twin
    p s, t.name, t.n, Tally::Counter.zero.name
    l = Tally::Loud.new("l")
    p l.shout, l.bump(1).n, l.is_a?(Tally::Counter), Tally::Util.pairs({ "a" => 1, b: 1.5 }), Tally::Util.split("x,y")
    begin
      c.bump(-1)
    rescue Tally::Error => e
      p [e.class, e.message]
    end
  RUBY

  TALLY_EXPECTED = <<~OUT
    Tally::Counter
    true
    7
    8
    "c:8"
    "hey!"
    "c2"
    8
    "zero"
    "L"
    1
    true
    ["a=1", "b=1.5"]
    ["x", "y"]
    [Tally::Error, "negative step"]
  OUT

  TALLY_BLOCKS = {
    mruby: [<<~RUBY, %([90, 100, 110]\n[ArgumentError, "from block"]\n)],
      p c.steps(3) { |x| x * 10 }
      begin
        c.steps(1) { raise ArgumentError, "from block" }
      rescue ArgumentError => e
        p [e.class, e.message]
      end
    RUBY
    mrubyc: [<<~RUBY, "NotImplementedError\n"],
      begin
        c.steps(1) { |x| x }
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
      conf.femtoruby
      conf.gembox "minimum"
      conf.gem core: "picoruby-require"
    RB
  }.freeze

  VMS.each do |vm, (bin, config)|
    define_method("test_the_gem_builds_into_#{vm}_and_runs") do
      run_gem(vm, bin, config, "calc", CALC_PROGRAM) { |dir| Fixtures.calc_gem(dir) }
    end

    define_method("test_a_rubygem_builds_into_#{vm}_and_runs") do
      program = %(print TinyText.shout("hi"), " ", TinyText.vowels("banana"), " ", TinyText.ratio(1.0, 4.0), " ", TinyText.ratio(3, 4), "\n")
      run_gem(vm, bin, config, "tiny_text", program, expected: "HI! 3 0.25 0.75\n") { |dir| Fixtures.tiny_text_gem(dir) }
    end

    define_method("test_a_rubygem_s_classes_build_into_#{vm}_and_run") do
      blocks, out = TALLY_BLOCKS.fetch(vm)
      run_gem(vm, bin, config, "tally", TALLY_PROGRAM + blocks, expected: TALLY_EXPECTED + out) { |dir| Fixtures.tally_gem(dir) }
    end

    define_method("test_a_kernel_s_c_dependencies_reach_the_#{vm}_build") do
      run_gem(vm, bin, config, "native", %(print Native.mag(4), " ", Native.mag(-2), " ", Native.b64("hi"), "\n"), expected: "43 -17 aGk=\n") do |dir|
        system("cc", "-DHW_BOARD=3", "-I#{HW}", "-c", "#{HW}/hw.c", "-o", "#{dir}/hw.o", exception: true)
        system("ar", "rcs", "#{dir}/libhw.a", "#{dir}/hw.o", exception: true)
        SpinelMrbgem::CLI.run([NATIVE, "Native.mag", "Native.b64", "-d", dir], spinel: SpinelMrbgem::Spinel.new(bin: Fixtures.spinel))
        File.join(dir, "picoruby-native")
      end
    end
  end

  def test_a_second_spinel_mrbgem_gem_stops_the_build_by_name
    omit("spinel and PICORUBY_ROOT are required") if Fixtures.spinel.empty? || !File.exist?(File.join(ROOT, "Rakefile"))
    Dir.mktmpdir do |dir|
      capture_output do
        Fixtures.calc_gem(dir)
        SpinelMrbgem::CLI.run([NATIVE, "Native.mag", "Native.b64", "-d", dir], spinel: SpinelMrbgem::Spinel.new(bin: Fixtures.spinel))
      end
      File.write("#{dir}/build.rb", <<~RB)
        MRuby::Build.new do |conf|
          conf.toolchain
          conf.cc.defines << "PICORB_PLATFORM_POSIX"
        #{VMS[:mruby][1].gsub(/^/, '  ')}  conf.gem gemdir: "#{dir}/picoruby-calc"
          conf.gem gemdir: "#{dir}/picoruby-native"
        end
      RB
      out, status = Open3.capture2e({ "MRUBY_CONFIG" => "#{dir}/build.rb", "MRUBY_BUILD_DIR" => "#{dir}/build" },
                                    RbConfig.ruby, Gem.bin_path("rake", "rake"), chdir: ROOT)
      assert_false status.success?
      assert_include out, "picoruby-calc and picoruby-native are both spinel-mrbgem gems in build host"
    end
  end

  # Builds PicoRuby for +vm+ with the gem the block writes into a temporary directory,
  # then runs +program+ on it (after `require "<name>"` on mruby/c).
  #: (Symbol, String, String, String, String, ?expected: String) { (String) -> String } -> void
  def test_the_tally_program_answers_as_in_cruby
    program = TALLY_PROGRAM + TALLY_BLOCKS[:mruby][0]
    out, status = Open3.capture2e(RbConfig.ruby, "-I", File.join(Fixtures::TALLY, "lib"), "-rtally", "-e", program)
    assert_equal [true, TALLY_EXPECTED + TALLY_BLOCKS[:mruby][1]], [status.success?, out]
  end

  def run_gem(vm, bin, config, name, program, expected: CALC_EXPECTED)
    omit("spinel, cc and PICORUBY_ROOT are required") if Fixtures.spinel.empty? || Fixtures.which("cc").empty? || !File.exist?(File.join(ROOT, "Rakefile"))
    Dir.mktmpdir do |dir|
      gem = nil
      capture_output { gem = yield(dir) }
      File.write("#{dir}/build.rb", <<~RB)
        MRuby::Build.new do |conf|
          conf.toolchain
          conf.cc.defines << "PICORB_PLATFORM_POSIX"
        #{config.gsub(/^/, '  ')}  conf.linker.library_paths << #{dir.inspect}
          conf.gem gemdir: #{gem.inspect}
        end
      RB
      out, status = Open3.capture2e({ "MRUBY_CONFIG" => "#{dir}/build.rb", "MRUBY_BUILD_DIR" => "#{dir}/build" },
                                    RbConfig.ruby, Gem.bin_path("rake", "rake"), "-j8", chdir: ROOT)
      assert status.success?, out.lines.last(30).join
      File.write("#{dir}/prog.rb", (vm == :mrubyc ? %(require "#{name}"\n) : "") + program)
      out, = Open3.capture2e("#{dir}/build/host/bin/#{bin}", "#{dir}/prog.rb")
      assert_equal expected, out
    end
  end
end
