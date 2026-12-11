require "test_helper"

class TestCLI < Test::Unit::TestCase
  def parse(*argv) = SpinelMrbgem::CLI.parse(argv)

  def test_defaults
    assert_equal({ kernels: ["k/calc.rb"], gem: nil, entries: ["Calc.add", "Calc.even?"], name: "calc", out_dir: ".", license: nil, rbs: [] },
                 parse("k/calc.rb", "Calc.add", "Calc.even?"))
  end

  def test_several_kernels_name_the_gem_after_the_first
    opts = parse("k/calc.rb", "lib/tick.rb", "Calc.add", "Tick.run")
    assert_equal [["k/calc.rb", "lib/tick.rb"], ["Calc.add", "Tick.run"], "calc"], opts.values_at(:kernels, :entries, :name)
  end

  def test_rejects_kernels_that_share_a_file_name
    error = assert_raise(SpinelMrbgem::Error) { parse("a/calc.rb", "b/calc.rb", "Calc.add") }
    assert_equal "kernels share a file name, which a require cannot tell apart: calc.rb", error.message
  end

  class StopSpinel
    attr_reader :kernel, :source, :includes

    def compile(kernel, _entries, includes: [], **)
      @kernel, @source, @includes = kernel, File.read(kernel), includes
      raise SpinelMrbgem::Error, "stop"
    end
  end

  def test_several_kernels_compile_as_one_program_that_requires_each
    spinel = StopSpinel.new
    Dir.mktmpdir do |dir|
      a = File.join(dir, "k", "calc.rb")
      b = File.join(dir, "lib", "tick.rb")
      assert_raise(SpinelMrbgem::Error) { SpinelMrbgem::CLI.run([a, b, "Calc.add", "Tick.run"], spinel:) }
      assert_equal ["spinel_mrbgem_kernels.rb", %(require "calc"\nrequire "tick"\n), [File.join(dir, "k"), File.join(dir, "lib")]],
                   [File.basename(spinel.kernel), spinel.source, spinel.includes]
    end
  end

  def test_flags
    opts = parse("calc.rb", "-o", "fast", "Calc.add", "-d", "out", "--license", "BSD-2-Clause", "--rbs", "sig", "--rbs", "more")
    assert_equal ["fast", "out", "BSD-2-Clause", %w[sig more]], opts.values_at(:name, :out_dir, :license, :rbs)
  end

  def test_a_rubygem_takes_no_kernel_and_entries_are_optional
    assert_equal({ kernels: [], gem: "tiny-text", entries: [], name: "tiny_text", out_dir: ".", license: nil, rbs: [] }, parse("--gem", "tiny-text"))
    assert_equal ["TinyText.shout"], parse("--gem", "tiny-text", "TinyText.shout")[:entries]
    assert_equal "entries must be Module.method: k.rb", assert_raise(SpinelMrbgem::Error) { parse("--gem", "tiny-text", "k.rb") }.message
  end

  class BoxedSpinel
    attr_reader :entries

    def threads?(_kernel, **) = false

    def compile(_kernel, entries, **)
      @entries = entries
      Fixtures.library(entries.map { Fixtures.entry(_1.split(".").last, "sp_RbVal", "sp_RbVal", mod: "TinyText") })
    end
  end

  def test_a_rubygem_whose_methods_all_take_boxed_values_is_refused
    spinel = BoxedSpinel.new
    error = nil
    _, err = capture_output { error = assert_raise(SpinelMrbgem::Error) { SpinelMrbgem::CLI.run(["--gem", "tiny-text"], spinel:, gems: Fixtures.gems) } }
    assert_equal %w[TinyText.plain TinyText.ratio TinyText.shout TinyText.squeeze TinyText.vowels], spinel.entries
    assert_equal "no module method of tiny-text-0.1.0 crosses the contract; give their RBS signatures with --rbs DIR", error.message
    assert_equal 5, err.lines.grep(/\Aleft out TinyText\.\w+: spinel types it \(sp_RbVal\) -> sp_RbVal/).length
  end

  def test_a_rubygem_that_is_not_installed_is_named
    error = assert_raise(SpinelMrbgem::Error) { SpinelMrbgem::CLI.run(["--gem", "nope"], gems: Fixtures.gems) }
    assert_equal "gem nope is not installed", error.message
  end

  def test_dynamic_takes_a_gem_and_no_entries_or_signatures
    assert_equal true, parse("--gem", "lively", "--dynamic")[:dynamic]
    assert_match(/\A--dynamic takes --gem NAME and no entries or --rbs\n/, assert_raise(SpinelMrbgem::Error) { parse("--dynamic", "k.rb", "Calc.add") }.message)
    assert_match(/\A--dynamic takes --gem NAME/, assert_raise(SpinelMrbgem::Error) { parse("--gem", "lively", "Lively.x", "--dynamic") }.message)
    assert_match(/\A--dynamic takes --gem NAME/, assert_raise(SpinelMrbgem::Error) { parse("--gem", "lively", "--rbs", "sig", "--dynamic") }.message)
  end

  def test_dynamic_writes_the_gem_and_names_its_classes
    Dir.mktmpdir do |dir|
      spinel = Fixtures.spinel_root(File.join(dir, "spinel"))
      out, = capture_output { SpinelMrbgem::CLI.run(["--gem", "lively", "--dynamic", "-d", dir], spinel:, gems: Fixtures::Gems.new([Fixtures.lively_spec])) }
      assert_equal "classes: Lively Lively::Error Lively::Greeter\nwrote #{dir}/picoruby-lively\n", out
      assert File.file?(File.join(dir, "picoruby-lively", "mrbgem.rake"))
    end
  end

  def test_rejects_missing_entries_and_values
    assert_raise(SpinelMrbgem::Error) { parse("calc.rb") }
    assert_raise(SpinelMrbgem::Error) { parse("calc.rb", "Calc.add", "-o") }
  end

  def test_rejects_entries_that_are_not_module_methods
    error = assert_raise(SpinelMrbgem::Error) { parse("calc.rb", "add", "Calc#add") }
    assert_equal "entries must be Module.method: add, Calc#add", error.message
  end

  def test_rejects_an_entry_listed_twice_and_an_unknown_option
    assert_equal "entries listed more than once: Calc.add", assert_raise(SpinelMrbgem::Error) { parse("calc.rb", "Calc.add", "Calc.add") }.message
    assert_match(/\Aunknown option --newlb\n/, assert_raise(SpinelMrbgem::Error) { parse("calc.rb", "Calc.add", "--newlb") }.message)
    assert_match(/\Aunknown option --cc\n/, assert_raise(SpinelMrbgem::Error) { parse("calc.rb", "Calc.add", "--cc", "arm-none-eabi-gcc") }.message)
  end

  def test_rejects_a_name_that_is_not_a_c_identifier
    assert_raise(SpinelMrbgem::Error) { parse("my-calc.rb", "Calc.add") }
  end
end
