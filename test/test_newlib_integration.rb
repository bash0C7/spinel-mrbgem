require "test_helper"

class TestNewlibIntegration < Test::Unit::TestCase
  ARCH = %w[-mcpu=cortex-a9 -marm].freeze

  def test_the_gem_runs_on_a_32_bit_newlib_board
    omit("spinel and arm-none-eabi-gcc are required") if [Fixtures.spinel, Fixtures.which("arm-none-eabi-gcc")].any?(&:empty?)
    Dir.mktmpdir do |dir|
      gen, lib = Fixtures.calc_tree(dir, cc: "arm-none-eabi-gcc")
      assert lib.newlib
      newlib = File.join(gen, "src/newlib")
      flags = [*ARCH, "-O2", "-ffunction-sections", "-fdata-sections", "-Werror=implicit-function-declaration",
               "-include", "#{newlib}/sp_newlib_config.h", "-I#{newlib}", "-I#{gen}/include", "-I#{gen}/src",
               *lib.defines.map { "-D#{_1}" }, *lib.cflags]
      objs = [Fixtures::CALL_HOST, *Fixtures.runtime_sources(gen)].each_with_index.map do |src, i|
        obj = File.join(dir, "#{i}.o")
        out, status = Open3.capture2e("arm-none-eabi-gcc", "-c", *flags, src, "-o", obj)
        assert status.success?, "#{src}:\n#{out}"
        obj
      end
      out, status = Open3.capture2e("arm-none-eabi-gcc", *ARCH, "--specs=rdimon.specs", "-Wl,-z,max-page-size=0x1000", "-Wl,--gc-sections", *objs, "-lc", "-lm", "-o", "#{dir}/host.elf")
      assert status.success?, out
      omit("qemu-arm is required to run the board program") if Fixtures.which("qemu-arm").empty?
      out, = Open3.capture2e("qemu-arm", "#{dir}/host.elf")
      assert_equal format(TestCallIntegration::EXPECTED, "-4"), out
    end
  end
end
