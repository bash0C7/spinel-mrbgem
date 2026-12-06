require "test_helper"

class TestSpinelIntegration < Test::Unit::TestCase
  def setup
    omit("spinel is not on PATH and SPINEL is unset") if Fixtures.spinel.empty?
    @spinel = SpinelMrbgem::Spinel.new(bin: Fixtures.spinel)
  end

  def test_reads_each_entry_signature_from_the_library_header
    lib = @spinel.compile(Fixtures::CALC, Fixtures::CALC_ENTRIES, name: "calc")
    signatures = lib.entries.to_h { |e| ["#{e.mod}.#{e.name}", [e.func, e.ret, e.params]] }
    assert_equal({
      "Calc.add" => ["Calc_add", "sp_int", %w[sp_int sp_int]],
      "Calc.half" => ["Calc_half", "sp_float", %w[sp_float]],
      "Calc.greet" => ["Calc_greet", "sp_String *", ["sp_String *"]],
      "Calc.even?" => ["Calc_even_p", "sp_bool", %w[sp_int]],
      "Calc.check" => ["Calc_check", "sp_int", %w[sp_int]],
      "Calc.nully" => ["Calc_nully", "sp_String *", []],
      "Calc.blen" => ["Calc_blen", "sp_int", ["sp_String *"]],
      "Calc.ignore" => ["Calc_ignore", "void", %w[sp_int]],
      "Calc.slot" => ["Calc_slot", "sp_ofloat", %w[sp_int]],
      "Calc.count" => ["Calc_count", "sp_oint", %w[sp_int]],
    }, signatures)
    assert_include lib.kernel_h, "void calc_spinel(void);"
    assert_not_include lib.kernel_c, "int main("
    assert File.exist?(File.join(lib.runtime_dir, "spinel_rt.h"))
    assert_include lib.defines, "SP_INT_OVERFLOW_MODE_RAISE"
  end

  def test_carries_a_kernel_s_c_dependencies
    lib = @spinel.compile(File.expand_path("fixtures/native.rb", __dir__), %w[Native.mag Native.b64], name: "native")
    assert_include lib.libs, "hw"
    assert_include lib.cflags, "-DHW_BOARD=3"
    assert_include lib.cflags, "-I#{File.expand_path('fixtures/hw', __dir__)}"
    assert_include lib.cflags, "-ffp-contract=off"
    assert_equal ["sp_base64.c"], lib.sources.map { File.basename(_1) }
  end

  def test_a_board_compiler_makes_a_newlib_library
    omit("arm-none-eabi-gcc is required") if Fixtures.which("arm-none-eabi-gcc").empty?
    host = @spinel.compile(Fixtures::CALC, Fixtures::CALC_ENTRIES, name: "calc")
    board = @spinel.compile(Fixtures::CALC, Fixtures::CALC_ENTRIES, name: "calc", cc: "arm-none-eabi-gcc")
    assert_equal [false, true], [host.newlib, board.newlib]
    assert File.directory?(File.join(board.runtime_dir, "newlib"))
    assert File.file?(File.join(board.runtime_dir, "newlib", "sp_newlib.c"))
    assert_include board.defines, "SP_NO_DIRENT"
    assert_not_include host.defines, "SP_NO_DIRENT"
    assert_equal ["-ffp-contract=off"], board.cflags
    assert_equal ["m"], board.libs
  end

  def test_an_entry_the_kernel_does_not_define_fails
    assert_raise(SpinelMrbgem::Error) { @spinel.compile(Fixtures::CALC, %w[Calc.nope], name: "calc") }
  end

  def test_lists_the_files_a_kernel_loads
    native = File.expand_path("fixtures/native.rb", __dir__)
    files = @spinel.load_files(native)
    assert_equal native, files.first
    assert_equal ["base64.rb"], files.drop(1).map { File.basename(_1) }
  end

  def test_cli_writes_a_gem_that_holds_the_kernel_and_generates_at_build_time
    Dir.mktmpdir do |dir|
      out, = capture_output { Fixtures.calc_gem(dir) }
      assert_equal "wrote #{dir}/picoruby-calc (10 entries)\n", out
      gem = File.join(dir, "picoruby-calc")
      assert_equal File.read(Fixtures::CALC), File.read(File.join(gem, "kernel/calc.rb"))
      assert File.file?(File.join(gem, "spinel_mrbgem/spinel_mrbgem.rb"))
      assert_empty Dir[File.join(gem, "src", "*")]
    end
  end

  def test_cli_writes_a_rubygem_s_module_methods_that_cross_the_contract
    Dir.mktmpdir do |dir|
      out, err = capture_output { Fixtures.tiny_text_gem(dir) }
      assert_equal "entries: TinyText.ratio TinyText.shout TinyText.vowels\nclasses: TinyText TinyText::Count\nwrote #{dir}/picoruby-tiny_text (3 entries)\n", out
      assert_equal "", err
      gem = File.join(dir, "picoruby-tiny_text")
      assert_equal File.read(File.join(Fixtures::TINY_TEXT, "lib/tiny/text/count.rb")), File.read(File.join(gem, "kernel/load_path/0/tiny/text/count.rb"))
      assert_equal File.read(File.join(Fixtures::TINY_TEXT, "sig/tiny_text.rbs")), File.read(File.join(gem, "kernel/sig/0/tiny_text.rbs"))
      kernel = File.read(File.join(gem, "kernel/tiny_text.rb"))
      assert_equal %(require "tiny/text"\n\nclass SpinelMrbgemBridge\n), kernel.lines.first(3).join
      assert_include kernel, "  def self.classes = [TinyText, TinyText::Count]\n"
      assert_include File.read(File.join(gem, "mrbgem.rake")), %(spec.license = "MIT")
    end
  end

  def test_a_rubygem_without_signatures_keeps_what_spinel_infers_and_takes_rbs
    Dir.mktmpdir do |dir|
      FileUtils.cp_r(Fixtures::GEM_HOME, dir)
      home = File.join(dir, "gem_home")
      FileUtils.rm_rf(File.join(home, "gems/tiny-text-0.1.0/sig"))
      gems = Fixtures::Gems.new([Gem::Specification.load(File.join(home, "specifications/tiny-text-0.1.0.gemspec"))])
      out, err = capture_output { SpinelMrbgem::CLI.run(["--gem", "tiny-text", "-d", dir], spinel: @spinel, gems:) }
      assert_include out, "entries: TinyText.shout\n"
      assert_equal "", err
      out, = capture_output { SpinelMrbgem::CLI.run(["--gem", "tiny-text", "-d", dir, "--rbs", File.join(Fixtures::TINY_TEXT, "sig")], spinel: @spinel, gems:) }
      assert_include out, "entries: TinyText.ratio TinyText.shout TinyText.vowels\n"
    end
  end

  def test_cli_writes_a_rubygem_of_classes
    Dir.mktmpdir do |dir|
      out, err = capture_output { Fixtures.tally_gem(dir) }
      assert_equal "classes: Tally Tally::Counter Tally::Error Tally::Loud Tally::Util\nwrote #{dir}/picoruby-tally (0 entries)\n", out
      assert_equal "", err
      rake = File.read(File.join(dir, "picoruby-tally/mrbgem.rake"))
      assert_include rake, %(classes: [["Tally", "module", nil], ["Tally::Counter", "class", nil], ["Tally::Error", "exception", "StandardError"], ["Tally::Loud", "class", "Tally::Counter"], ["Tally::Util", "module", nil]])
      Dir.mktmpdir do |gen|
        lib = @spinel.compile(File.join(dir, "picoruby-tally/kernel/tally.rb"), [], name: "tally", includes: [File.join(dir, "picoruby-tally/kernel/load_path/0")], classes: Fixtures.tally_classes)
        SpinelMrbgem::Mrbgem.generate(lib, gen)
        assert_include File.read(File.join(gen, "src/tally_spinel.h")), "sp_Class sp_SpinelMrbgemBridge_s_it(void);"
        assert File.file?(File.join(gen, "src/proxy.c"))
      end
    end
  end

  def test_generates_a_binding_with_every_entry_registered
    Dir.mktmpdir do |dir|
      _, lib = Fixtures.calc_tree(dir)
      binding_c = File.read(File.join(dir, "gen/src/binding.c"))
      assert_equal 10, lib.entries.length
      assert_include binding_c, %(mrb_define_class_method(mrb, m0, "even?", sx_Calc_even_p, MRB_ARGS_REQ(1));)
      assert_include binding_c, %(mrbc_define_method(vm, m0, "even?", sx_Calc_even_p);)
    end
  end
end
