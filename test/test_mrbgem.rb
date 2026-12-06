require "test_helper"
require "fileutils"

class TestMrbgem < Test::Unit::TestCase
  Compiler = Struct.new(:command, :defines, :include_paths, :flags, :runs) do
    def run(*args) = runs << args
  end
  Linker = Struct.new(:libraries, :flags)
  Archiver = Struct.new(:runs)
  Build = Struct.new(:name, :cc, :linker, :products, :archiver, :build_dir)
  Spec = Struct.new(:name, :build, :cc, :objs, :export_include_paths, :build_dir) do
    def objfile(path) = "#{path}.o"
    def libfile(path) = "#{path}.a"
  end

  class FakeSpinel
    attr_reader :compiled

    def initialize(lib, files = [])
      @lib = lib
      @files = files
    end

    def compile(kernel, entries, name:, cc: nil)
      @compiled = [kernel, entries, name, cc]
      @lib
    end

    def load_files(_kernel) = @files
  end

  def setup
    @tmp = Dir.mktmpdir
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
    SpinelMrbgem::Mrbgem::GEMS.clear
    Rake::Task.clear
    FileUtils.remove_entry(@tmp)
  end

  def files(dir) = Dir.chdir(dir) { Dir["**/*"].select { File.file?(_1) }.sort }

  def generate(lib = @lib, dir = File.join(@tmp, "gen"), vm: true, workers: 0, glue: nil) =
    [SpinelMrbgem::Mrbgem.generate(lib, dir, vm:, workers:, glue:), dir]

  def test_generates_the_c_tree_a_build_compiles
    sealed, dir = generate
    assert_empty sealed
    assert_equal %w[include/spinel_mrbgem/calc.h src/binding.c src/calc_glue.c src/calc_spinel.c src/calc_spinel.h
                    src/mruby.h src/mruby/string.h src/re_compile.c src/sp_base64.c src/sp_gc.c src/sp_unicase_map.inc src/spinel/runtime.h
                    src/spinel_rt.h], files(dir)
  end

  def test_each_worker_beyond_the_first_instance_is_sealed_from_the_same_sources
    sealed, dir = generate(workers: 2)
    assert_equal [["calc_w1", 1], ["calc_w2", 2]], sealed.map { [_1.api, _1.worker] }
    assert_equal %w[src/instances/calc_w1.exports src/instances/calc_w1_glue.c src/instances/calc_w2.exports src/instances/calc_w2_glue.c],
                 files(dir).grep(/instances/)
  end

  def test_a_glue_writes_its_c_beside_the_generated_tree
    seen = nil
    glue = lambda do |lib, instances, out|
      seen = [lib.name, instances.map { [_1.api, _1.worker] }]
      File.write(File.join(out, "table.c"), "/* table */\n")
    end
    _, dir = generate(workers: 1, glue:)
    assert_equal ["calc", [["calc", nil], ["calc_w1", 1]]], seen
    assert_equal "/* table */\n", File.read(File.join(dir, "src/glue/table.c"))
    generate(@lib, dir, workers: 1, glue: ->(*) {})
    assert_false File.exist?(File.join(dir, "src/glue/table.c"))
  end

  def test_a_gem_without_the_vm_builds_its_first_worker_from_src
    sealed, dir = generate(vm: false, workers: 1)
    assert_empty sealed
    assert_empty files(dir).grep(/instances/)
    assert_include File.read(File.join(dir, "src/calc_glue.c")), "int calc_w1_Calc_add(intptr_t a0, intptr_t a1, intptr_t *ret) {"
    assert_include File.read(File.join(dir, "src/binding.c")), "void mrb_picoruby_calc_gem_init(mrb_state *mrb) { (void)mrb; }"
    assert_raise(SpinelMrbgem::Error) { generate(vm: false, workers: 0) }
  end

  def test_the_regexp_engine_reads_its_own_mruby_shim
    _, dir = generate
    assert_equal %(#include "mruby.h"\n#include "mruby/string.h"\n#include <string.h>\n), File.read(File.join(dir, "src/re_compile.c"))
    assert_equal %(#include "../mruby.h"\n), File.read(File.join(dir, "src/mruby/string.h"))
  end

  def test_spin_packages_read_spinel_runtime_h_beside_the_flat_runtime
    _, dir = generate
    assert_equal %(#include "spinel/runtime.h"\n), File.read(File.join(dir, "src/sp_base64.c"))
    assert_equal %(#include "../sp_gc.h"\n#include <stdint.h>\n), File.read(File.join(dir, "src/spinel/runtime.h"))
  end

  def test_a_newlib_library_gets_spinel_s_newlib_layer
    _, dir = generate(@lib.with(newlib: true))
    assert_equal %w[src/newlib/sp_newlib.c src/newlib/sp_newlib_config.h src/newlib/sys/mman.h], files(dir).grep(/newlib/)
  end

  def test_a_second_generation_rewrites_only_what_changed
    _, dir = generate(workers: 1)
    kernel = File.join(dir, "src/calc_spinel.c")
    old = Time.at(1_000_000_000)
    files(dir).each { File.utime(old, old, File.join(dir, _1)) }
    generate(@lib.with(kernel_c: "/* other */\n"), dir)
    assert_equal "/* other */\n", File.read(kernel)
    assert_not_equal old, File.mtime(kernel)
    assert_equal old, File.mtime(File.join(dir, "src/calc_glue.c"))
    assert_equal old, File.mtime(File.join(dir, "src/sp_gc.c"))
    assert_false File.exist?(File.join(dir, "src/instances/calc_w1.exports"))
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
    assert_include rake, %(SpinelMrbgem::Mrbgem.setup(spec, kernel: File.join(__dir__, "kernel/calc.rb"), entries: ["Calc.add", "Calc.half", "Other.x"], name: "calc", vm: true, workers: 0, glue: nil))
    assert_nothing_raised { RubyVM::InstructionSequence.compile(rake) }
    out, status = Open3.capture2e(RbConfig.ruby, "-I#{dir}/spinel_mrbgem", "-e", 'require "spinel_mrbgem"; print SpinelMrbgem::Mrbgem.respond_to?(:setup)')
    assert_equal [true, "true"], [status.success?, out]
  end

  def test_a_gem_without_the_vm_has_no_mrblib_and_needs_a_worker
    kernel, lib, spinel = kernel_files
    dir = SpinelMrbgem::Mrbgem.write(lib, kernel, @tmp, vm: false, workers: 1, spinel:)
    assert_empty files(dir).grep(/mrblib/)
    assert_include File.read(File.join(dir, "mrbgem.rake")), %(vm: false, workers: 1, glue: nil)
    assert_raise(SpinelMrbgem::Error) { SpinelMrbgem::Mrbgem.write(lib, kernel, @tmp, vm: false, workers: 0, spinel:) }
  end

  def test_a_gem_carries_its_glue_file
    kernel, lib, spinel = kernel_files
    glue = File.join(@tmp, "multicore/glue.rb")
    FileUtils.mkdir_p(File.dirname(glue))
    File.write(glue, "->(*) {}\n")
    dir = SpinelMrbgem::Mrbgem.write(lib, kernel, @tmp, workers: 1, glue:, spinel:)
    assert_equal "->(*) {}\n", File.read(File.join(dir, "glue/glue.rb"))
    rake = File.read(File.join(dir, "mrbgem.rake"))
    assert_include rake, %[workers: 1, glue: File.join(__dir__, "glue/glue.rb"))]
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

  def setup_gem(spec, lib = @lib, **options)
    spinel = FakeSpinel.new(lib)
    SpinelMrbgem::Mrbgem.setup(spec, kernel: "k/calc.rb", entries: %w[Calc.add], name: "calc", vm: true, workers: 0, glue: nil, spinel:, **options)
    spinel
  end

  def test_setup_compiles_the_kernel_for_the_build_s_compiler_and_carries_spinel_build_settings
    spec = spec(build(command: "arm-none-eabi-gcc"))
    spinel = setup_gem(spec)
    gen = File.join(spec.build_dir, "gen")
    assert_equal ["k/calc.rb", %w[Calc.add], "calc", "arm-none-eabi-gcc"], spinel.compiled
    assert File.file?(File.join(gen, "src/calc_glue.c"))
    assert_equal ["SP_INT_OVERFLOW_MODE_RAISE", "BOARD=1"], spec.cc.defines
    assert_equal ["/opt/sdk/include", "#{gen}/src", "#{gen}/include"], spec.cc.include_paths
    assert_equal ["-ffp-contract=off"], spec.cc.flags
    assert_equal ["-L/opt/sdk/lib"], spec.build.linker.flags
    assert_equal RUBY_PLATFORM.include?("linux") ? %w[m esp_timer crypt] : %w[m esp_timer], spec.build.linker.libraries
    assert_equal ["#{gen}/include"], spec.export_include_paths
    objs = Dir[File.join(gen, "src/*.c")].map { |c| File.join(spec.build_dir, "gen/src", File.basename(c, ".c")) + ".o" }
    assert_equal objs.sort, spec.objs.sort
    obj = File.join(spec.build_dir, "gen/src/calc_glue.o")
    assert_equal ["#{gen}/src/calc_glue.c"], Rake::Task[obj].prerequisites
    Rake::Task[obj].actions.each { _1.call(Rake::Task[obj]) }
    assert_equal [[obj, "#{gen}/src/calc_glue.c"]], spec.cc.runs
  end

  def test_setup_seals_each_worker_instance_from_the_generated_sources
    spec = spec(build)
    setup_gem(spec, workers: 2)
    gen = File.join(spec.build_dir, "gen")
    sealed = %w[calc_w1 calc_w2].map { File.join(spec.build_dir, "instances", "#{_1}.o") }
    assert_equal sealed, spec.objs.grep(/instances/)
    shared = Dir[File.join(gen, "src/*.c")].map { File.basename(_1, ".c") } - %w[binding calc_glue]
    objs = Rake::Task[sealed.first].prerequisites
    assert_equal [*shared, "calc_w1_glue"].map { File.join(spec.build_dir, "instances/calc_w1", "#{_1}.o") }.sort, objs.sort
    glue = File.join(spec.build_dir, "instances/calc_w1/calc_w1_glue.o")
    assert_equal ["#{gen}/src/instances/calc_w1_glue.c", File.join(spec.build_dir, "gen/src/calc_glue.o")], Rake::Task[glue].prerequisites
    Rake::Task[glue].actions.each { _1.call(Rake::Task[glue]) }
    assert_equal [[glue, "#{gen}/src/instances/calc_w1_glue.c", [], ["#{gen}/src"], ["-fno-common"]]], spec.cc.runs
  end

  def test_setup_compiles_the_glue_s_c_as_the_gem_s_own_objects
    glue = File.join(@tmp, "glue.rb")
    File.write(glue, <<~RUBY)
      lambda do |spec, lib, instances, dir|
        spec.cc.defines << "GLUED"
        File.write(File.join(dir, "table.c"), "/* \#{lib.name} \#{instances.map(&:api).join(' ')} */\\n")
      end
    RUBY
    spec = spec(build)
    setup_gem(spec, workers: 2, glue:)
    gen = File.join(spec.build_dir, "gen")
    assert_equal "/* calc calc calc_w1 calc_w2 */\n", File.read(File.join(gen, "src/glue/table.c"))
    assert_include spec.cc.defines, "GLUED"
    obj = File.join(gen, "src/glue/table.o")
    assert_include spec.objs, obj
    assert_equal ["#{gen}/src/glue/table.c"], Rake::Task[obj].prerequisites
    assert_not_include Rake::Task[File.join(spec.build_dir, "instances", "calc_w1.o")].prerequisites.map { File.basename(_1) }, "table.o"
  end

  def test_setup_without_workers_seals_nothing
    spec = spec(build)
    setup_gem(spec)
    assert_empty spec.objs.grep(/instances/)
  end

  def test_setup_gives_a_newlib_build_the_layer_and_its_stub_archive
    spec = spec(build)
    setup_gem(spec, @lib.with(newlib: true, defines: ["SP_INT_OVERFLOW_MODE_RAISE", "SP_NO_DIRENT"]))
    gen = File.join(spec.build_dir, "gen")
    assert_equal ["SP_INT_OVERFLOW_MODE_RAISE", "SP_NO_DIRENT", "BOARD=1"], spec.cc.defines
    assert_equal ["#{gen}/src/newlib", "/opt/sdk/include", "#{gen}/src", "#{gen}/include"], spec.cc.include_paths
    assert_equal ["-ffp-contract=off", "-include #{gen}/src/newlib/sp_newlib_config.h"], spec.cc.flags
    stub = File.join(spec.build_dir, "newlib/sp_newlib.o")
    stubs = File.join(spec.build.build_dir, "lib/libspinel_newlib.a")
    assert_equal ["#{gen}/src/newlib/sp_newlib.c"], Rake::Task[stub].prerequisites
    assert_equal [stub], Rake::Task[stubs].prerequisites
    assert_equal [stubs], spec.build.products
    assert_not_include spec.build.linker.libraries, "crypt"
    assert_not_include spec.objs, stub
  end

  def test_setup_stops_a_build_with_two_spinel_mrbgem_gems
    host = build
    setup_gem(spec(host))
    error = assert_raise(SpinelMrbgem::Error) { setup_gem(spec(host, name: "picoruby-native")) }
    assert_equal "picoruby-calc and picoruby-native are both spinel-mrbgem gems in build host; compile every kernel into one gem", error.message
    assert_nothing_raised { setup_gem(spec(build(name: "board"), name: "picoruby-native")) }
  end
end
