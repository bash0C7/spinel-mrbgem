require "test_helper"
require "fileutils"

class TestMrbgem < Test::Unit::TestCase
  Compiler = Struct.new(:command, :defines, :include_paths, :flags, :runs) do
    def run(*args) = runs << args
    def define_rules(*args) = runs << [:rules, *args]
  end
  Linker = Struct.new(:libraries, :flags)
  Archiver = Struct.new(:runs) do
    def run(*args) = runs << args
  end
  Build = Struct.new(:name, :cc, :linker, :products, :archiver, :build_dir)
  Spec = Struct.new(:name, :build, :cc, :objs, :export_include_paths, :build_dir) do
    def objfile(path) = "#{path}.o"
    def libfile(path) = "#{path}.a"
  end

  class FakeSpinel
    attr_reader :compiled, :roots, :classes

    def initialize(lib, files = [])
      @lib = lib
      @files = files
    end

    def compile(kernel, entries, name:, cc: nil, includes: [], rbs: nil, classes: [])
      @compiled = [kernel, entries, name, cc]
      @roots = [includes, rbs]
      @classes = classes
      @lib
    end

    def load_files(_kernel, includes: [])
      @roots = [includes, nil]
      @files
    end
  end

  def setup
    @tmp = File.realpath(Dir.mktmpdir)
    @rt = File.join(@tmp, "rt")
    {
      "spinel_rt.h" => "rt", "sp_gc.c" => "gc", "sp_unicase_map.inc" => "map",
      "regexp/re_compile.c" => "#include <mruby.h>\n#include <mruby/string.h>\n#include <string.h>\n",
      "regexp/shim/mruby.h" => "shim", "regexp/shim/mruby/string.h" => %(#include "../mruby.h"\n),
      "newlib/sp_newlib_config.h" => "config", "newlib/sys/mman.h" => "mman", "newlib/sp_newlib.c" => "stubs",
      "spinel/runtime.h" => %(#include "sp_gc.h"\n#include <stdint.h>\n),
      "../packages/base64/sp_base64.c" => %(#include "spinel/runtime.h"\n),
    }.each do |f, body|
      FileUtils.mkdir_p(File.dirname(File.join(@rt, f)))
      File.write(File.join(@rt, f), body)
    end
    @lib = Fixtures.library([Fixtures.entry("add", "sp_int", "sp_int", "sp_int")], runtime_dir: @rt,
                            cflags: ["-I/opt/sdk/include", "-DBOARD=1", "-ffp-contract=off"], libs: ["m", "esp_timer"],
                            ldflags: ["-L/opt/sdk/lib"], sources: [File.join(@tmp, "packages/base64/sp_base64.c")])
  end

  def teardown
    Rake::Task.clear
    FileUtils.remove_entry(@tmp)
  end

  def files(dir) = Dir.chdir(dir) { Dir["**/*"].select { File.file?(_1) }.sort }

  def generate(lib = @lib, dir = File.join(@tmp, "gen"))
    SpinelMrbgem::Mrbgem.generate(lib, dir)
    dir
  end

  def test_generates_the_c_tree_a_build_compiles
    dir = generate
    assert_equal %w[include/spinel_mrbgem/calc.h src/binding.c src/calc_glue.c src/calc_spinel.c src/calc_spinel.h
                    src/mruby.h src/mruby/string.h src/re_compile.c src/sp_base64.c src/sp_gc.c src/sp_unicase_map.inc src/spinel/runtime.h
                    src/spinel_rt.h], files(dir)
  end

  def test_the_regexp_engine_reads_its_own_mruby_shim
    dir = generate
    assert_equal %(#include "mruby.h"\n#include "mruby/string.h"\n#include <string.h>\n), File.read(File.join(dir, "src/re_compile.c"))
    assert_equal %(#include "../mruby.h"\n), File.read(File.join(dir, "src/mruby/string.h"))
  end

  def test_spin_packages_read_spinel_runtime_h_beside_the_flat_runtime
    dir = generate
    assert_equal %(#include "spinel/runtime.h"\n), File.read(File.join(dir, "src/sp_base64.c"))
    assert_equal %(#include "../sp_gc.h"\n#include <stdint.h>\n), File.read(File.join(dir, "src/spinel/runtime.h"))
  end

  def test_a_newlib_library_gets_spinel_s_newlib_layer
    dir = generate(@lib.with(newlib: true))
    assert_equal %w[src/newlib/sp_newlib.c src/newlib/sp_newlib_config.h src/newlib/sys/mman.h], files(dir).grep(/newlib/)
  end

  def test_a_second_generation_rewrites_only_what_changed
    dir = generate
    File.write(File.join(dir, "src/stale.c"), "")
    kernel = File.join(dir, "src/calc_spinel.c")
    old = Time.at(1_000_000_000)
    files(dir).each { File.utime(old, old, File.join(dir, _1)) }
    generate(@lib.with(kernel_c: "/* other */\n"), dir)
    assert_equal "/* other */\n", File.read(kernel)
    assert_not_equal old, File.mtime(kernel)
    assert_equal old, File.mtime(File.join(dir, "src/calc_glue.c"))
    assert_equal old, File.mtime(File.join(dir, "src/sp_gc.c"))
    assert_false File.exist?(File.join(dir, "src/stale.c"))
  end

  def test_refuses_a_runtime_dir_without_spinel_rt_h
    File.delete(File.join(@rt, "spinel_rt.h"))
    assert_raise(SpinelMrbgem::Error) { generate }
  end

  def kernel_files
    kernel = File.join(@tmp, "k/calc.rb")
    helper = File.join(@tmp, "k/lib/helper.rb")
    package = File.join(@tmp, "sp/packages/base64/base64.rb")
    [kernel, helper, package, File.join(@tmp, "k/hw/hw.h"), File.join(@tmp, "k/hw/sub/regs.h")].each do |f|
      FileUtils.mkdir_p(File.dirname(f))
      File.write(f, "# #{File.basename(f)}\n")
    end
    File.write(File.join(@tmp, "k/unused.rb"), "")
    lib = @lib.with(entries: [Fixtures.entry("add", "sp_int", "sp_int"), Fixtures.entry("half", "sp_int", "sp_int"), Fixtures.entry("x", "sp_int", mod: "Other")],
                    runtime_dir: File.join(@tmp, "sp/lib"), cflags: [*@lib.cflags, "-I#{@tmp}/k/hw"])
    [kernel, lib, FakeSpinel.new(lib, [kernel, helper, package])]
  end

  def test_writes_the_thin_gem_that_generates_at_build_time
    kernel, lib, spinel = kernel_files
    dir = SpinelMrbgem::Mrbgem.write(lib, kernel, @tmp, license: "Apache-2.0", spinel:)
    assert_equal File.join(@tmp, "picoruby-calc"), dir
    assert_equal %w[kernel/calc.rb kernel/hw/hw.h kernel/hw/sub/regs.h kernel/lib/helper.rb mrbgem.rake mrblib/calc.rb spinel_mrbgem/spinel_mrbgem.rb],
                 files(dir).grep_v(%r{\Aspinel_mrbgem/spinel_mrbgem/})
    assert_equal Dir[File.expand_path("../lib/spinel_mrbgem/*.rb", __dir__)].map { File.basename(_1) }.sort,
                 files(dir).grep(%r{\Aspinel_mrbgem/spinel_mrbgem/}).map { File.basename(_1) }
    assert_equal "module Calc\nend\nmodule Other\nend\n", File.read(File.join(dir, "mrblib/calc.rb"))
    assert_equal "", File.read(File.join(dir, "src/.keep"))
    rake = File.read(File.join(dir, "mrbgem.rake"))
    assert_include rake, %(MRuby::Gem::Specification.new("picoruby-calc"))
    assert_include rake, %(spec.license = "Apache-2.0")
    assert_include rake, %(SpinelMrbgem::Mrbgem.setup(spec, kernel: File.join(__dir__, "kernel/calc.rb"), entries: ["Calc.add", "Calc.half", "Other.x"], name: "calc"))
    assert_nothing_raised { RubyVM::InstructionSequence.compile(rake) }
    out, status = Open3.capture2e(RbConfig.ruby, "-I#{dir}/spinel_mrbgem", "-e", 'require "spinel_mrbgem"; print SpinelMrbgem::Mrbgem.respond_to?(:setup)')
    assert_equal [true, "true"], [status.success?, out]
  end

  def test_a_gem_holds_the_files_of_its_include_directories_and_its_signatures
    kernel, lib, = kernel_files
    lib_dir = File.join(@tmp, "gems/tiny-text/lib")
    text = File.join(lib_dir, "tiny/text.rb")
    sig = File.join(@tmp, "sig")
    [text, File.join(lib_dir, "tiny/unused.rb"), File.join(sig, "0/tiny_text.rbs")].each do |f|
      FileUtils.mkdir_p(File.dirname(f))
      File.write(f, "# #{File.basename(f)}\n")
    end
    spinel = FakeSpinel.new(lib, [kernel, text])
    dir = SpinelMrbgem::Mrbgem.write(lib, kernel, @tmp, spinel:, includes: [lib_dir, File.join(@tmp, "k/hw")], rbs: sig)
    assert_equal [[lib_dir, File.join(@tmp, "k/hw")], nil], spinel.roots
    assert_equal %w[kernel/calc.rb kernel/hw/hw.h kernel/hw/sub/regs.h kernel/load_path/0/tiny/text.rb kernel/sig/0/tiny_text.rbs],
                 files(dir).grep(%r{\Akernel/})
    assert File.directory?(File.join(dir, "kernel/load_path/1"))
    rake = File.read(File.join(dir, "mrbgem.rake"))
    assert_include rake, %(name: "calc", includes: [File.join(__dir__, "kernel/load_path/0"), File.join(__dir__, "kernel/load_path/1")], rbs: File.join(__dir__, "kernel/sig"))
  end

  def test_a_gem_of_classes_hands_them_to_setup_and_declares_no_module_the_proxy_defines
    kernel, lib, spinel = kernel_files
    lib = lib.with(classes: [SpinelMrbgem::Klass.new(path: "Calc", kind: "module", superclass: nil),
                             SpinelMrbgem::Klass.new(path: "Calc::Box", kind: "class", superclass: nil)])
    dir = SpinelMrbgem::Mrbgem.write(lib, kernel, @tmp, spinel:)
    assert_equal "module Other\nend\n", File.read(File.join(dir, "mrblib/calc.rb"))
    rake = File.read(File.join(dir, "mrbgem.rake"))
    assert_include rake, %(name: "calc", classes: [["Calc", "module", nil], ["Calc::Box", "class", nil]])
    assert_nothing_raised { RubyVM::InstructionSequence.compile(rake) }
  end

  def test_refuses_a_loaded_file_outside_the_kernel_and_spinel
    kernel, lib, = kernel_files
    stray = File.join(@tmp, "other/stray.rb")
    spinel = FakeSpinel.new(lib, [kernel, stray])
    error = assert_raise(SpinelMrbgem::Error) { SpinelMrbgem::Mrbgem.write(lib, kernel, @tmp, spinel:) }
    assert_include error.message, stray
  end

  def build(name: "host", command: "cc")
    Build.new(name, Compiler.new(command, [], [], [], []), Linker.new([], []), [], Archiver.new([]), File.join(@tmp, "build", name))
  end

  def spec(build, name: "picoruby-calc")
    Spec.new(name, build, Compiler.new(build.cc.command, [], [], [], []), [], [], File.join(build.build_dir, "mrbgems", name))
  end

  def setup_gem(spec, lib = @lib, **roots)
    spinel = FakeSpinel.new(lib)
    SpinelMrbgem::Mrbgem.setup(spec, kernel: "k/calc.rb", entries: %w[Calc.add], name: "calc", spinel:, **roots)
    spinel
  end

  def test_setup_gives_spinel_the_classes_of_the_rake
    spinel = setup_gem(spec(build), classes: [["Tally", "module", nil], ["Tally::Error", "exception", "StandardError"]])
    assert_equal [SpinelMrbgem::Klass.new(path: "Tally", kind: "module", superclass: nil),
                  SpinelMrbgem::Klass.new(path: "Tally::Error", kind: "exception", superclass: "StandardError")], spinel.classes
  end

  def test_setup_gives_spinel_the_gem_s_include_directories_and_signatures
    assert_equal [[], nil], setup_gem(spec(build)).roots
    assert_equal [["/g/kernel/load_path/0"], "/g/kernel/sig"], setup_gem(spec(build(name: "board")), includes: ["/g/kernel/load_path/0"], rbs: "/g/kernel/sig").roots
  end

  def test_setup_compiles_the_kernel_for_the_build_s_compiler_and_carries_spinel_build_settings
    spec = spec(build(command: "arm-none-eabi-gcc"))
    spinel = setup_gem(spec)
    gen = File.join(spec.build_dir, "gen")
    assert_equal ["k/calc.rb", %w[Calc.add], "calc", "arm-none-eabi-gcc"], spinel.compiled
    assert File.file?(File.join(gen, "src/calc_glue.c"))
    assert_equal ["SP_INT_OVERFLOW_MODE_RAISE", "BOARD=1"], spec.cc.defines
    assert_equal ["/opt/sdk/include", "#{gen}/src", "#{gen}/include"], spec.cc.include_paths
    assert_equal ["-ffp-contract=off", "-fno-common"], spec.cc.flags
    assert_equal ["-L/opt/sdk/lib"], spec.build.linker.flags
    assert_equal RUBY_PLATFORM.include?("linux") ? %w[m esp_timer crypt] : %w[m esp_timer], spec.build.linker.libraries
    assert_equal ["#{gen}/include"], spec.export_include_paths
    objs = Dir[File.join(gen, "src/*.c")].map { |c| File.join(spec.build_dir, "obj", File.basename(c, ".c")) + ".o" }
    sealed = File.join(spec.build_dir, "calc_sealed.o")
    assert_equal [sealed], spec.objs
    assert_equal objs.sort, Rake::Task[sealed].prerequisites
    assert_false objs.any? { Rake::Task.task_defined?(_1) }
    assert_equal [[:rules, File.join(spec.build_dir, "obj"), "#{gen}/src"]], spec.cc.runs
  end

  def test_setup_gives_spinel_the_machine_flags_of_the_build
    host = build
    host.cc.flags.concat([["-O2 -m32"], "-Wall", "-march=i686", "-mllvm -inline-threshold=0", "--target=i686-linux-gnu"])
    spinel = setup_gem(spec(host))
    assert_equal "cc -m32 -march=i686 --target=i686-linux-gnu", spinel.compiled.last
  end

  def test_setup_gives_spinel_an_apple_build_s_target_arch_and_sdk
    ios = build(name: "ios")
    ios.cc.flags.concat(["-target", "arm64-apple-ios17.0-macabi", "-isysroot", "/sdk", "-arch", "arm64", "-O2", "-mios-simulator-version-min=17.0"])
    spinel = setup_gem(spec(ios))
    assert_equal "cc -target arm64-apple-ios17.0-macabi -isysroot /sdk -arch arm64 -mios-simulator-version-min=17.0", spinel.compiled.last
  end

  def test_a_sealed_gem_keeps_the_vm_s_entry_points_and_the_c_contract_global
    lib = @lib.with(entries: [Fixtures.entry("add", "sp_int", "sp_int"), Fixtures.entry("half", "sp_int", "sp_int")])
    assert_equal %w[mrb_picoruby_calc_gem_init mrb_picoruby_calc_gem_final calc_init calc_error_class calc_error_message calc_Calc_add calc_Calc_half],
                 SpinelMrbgem::Mrbgem.exports(lib, mrubyc: false)
    assert_equal %w[mrbc_calc_init calc_init calc_error_class calc_error_message calc_Calc_add calc_Calc_half],
                 SpinelMrbgem::Mrbgem.exports(lib, mrubyc: true)
  end

  def test_two_gems_in_one_build_each_get_their_own_sealed_object
    host = build
    calc = spec(host)
    setup_gem(calc)
    other = spec(host, name: "picoruby-other")
    SpinelMrbgem::Mrbgem.setup(other, kernel: "k/other.rb", entries: %w[Other.add], name: "other", spinel: FakeSpinel.new(@lib.with(name: "other")))
    assert_equal [[File.join(calc.build_dir, "calc_sealed.o")], [File.join(other.build_dir, "other_sealed.o")]], [calc.objs, other.objs]
  end

  def test_setup_gives_a_newlib_build_the_layer_and_its_stub_archive
    spec = spec(build)
    spec.cc.include_paths << "/own/include"
    setup_gem(spec, @lib.with(newlib: true, defines: ["SP_INT_OVERFLOW_MODE_RAISE", "SP_NO_DIRENT"]))
    gen = File.join(spec.build_dir, "gen")
    assert_equal ["SP_INT_OVERFLOW_MODE_RAISE", "SP_NO_DIRENT", "BOARD=1"], spec.cc.defines
    assert_equal ["#{gen}/src/newlib", "/own/include", "/opt/sdk/include", "#{gen}/src", "#{gen}/include"], spec.cc.include_paths
    assert_equal ["-ffp-contract=off", "-include #{gen}/src/newlib/sp_newlib_config.h", "-fno-common"], spec.cc.flags
    stub = File.join(spec.build_dir, "obj/newlib/sp_newlib.o")
    stubs = File.join(spec.build.build_dir, "lib/libspinel_newlib.a")
    assert_equal [stub], Rake::Task[stubs].prerequisites
    assert_false Rake::Task.task_defined?(stub)
    assert_equal [stubs], spec.build.products
    assert_not_include spec.build.linker.libraries, "crypt"
    assert_not_include spec.objs, stub
    Rake::Task[stubs].actions.each { _1.call(Rake::Task[stubs]) }
    assert_equal [[stubs, [stub]]], spec.build.archiver.runs
  end

  def test_a_gem_that_compiles_the_c_itself_takes_the_flags_and_links_the_stubs_once
    lib = @lib.with(newlib: true)
    gen = File.join(@tmp, "gen")
    flags = SpinelMrbgem::Mrbgem.compile_flags(lib, gen)
    assert_equal [%w[SP_INT_OVERFLOW_MODE_RAISE BOARD=1], ["#{gen}/src/newlib", "/opt/sdk/include", "#{gen}/src", "#{gen}/include"],
                  ["-ffp-contract=off", "-include #{gen}/src/newlib/sp_newlib_config.h"]], flags
    cc = Compiler.new("cc", [], ["/own/include"], ["-O2"], [])
    assert_same cc, SpinelMrbgem::Mrbgem.add_flags(cc, lib, gen)
    assert_equal [%w[SP_INT_OVERFLOW_MODE_RAISE BOARD=1], ["#{gen}/src/newlib", "/own/include", "/opt/sdk/include", "#{gen}/src", "#{gen}/include"],
                  ["-O2", "-ffp-contract=off", "-include #{gen}/src/newlib/sp_newlib_config.h"]], [cc.defines, cc.include_paths, cc.flags]
    host = build
    other = spec(host, name: "picoruby-other")
    SpinelMrbgem::Mrbgem.link(other, lib, "/other/sp_newlib.o")
    assert_empty [other.cc.defines, other.cc.include_paths, other.cc.flags].flatten
    SpinelMrbgem::Mrbgem.link(spec(host), lib, "/calc/sp_newlib.o")
    stubs = File.join(host.build_dir, "lib/libspinel_newlib.a")
    assert_equal [stubs], host.products
    assert_equal ["/other/sp_newlib.o"], Rake::Task[stubs].prerequisites
    assert_equal ["-L/opt/sdk/lib"], host.linker.flags
  end
end
