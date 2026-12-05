require "test_helper"

class TestCallIntegration < Test::Unit::TestCase
  EXPECTED = <<~OUT
    add 0 42
    half 0 1.5
    greet 0 hi, world
    even? 0 1
    check raised 1 ArgumentError: negative
    check 0 7 [] []
    nully 0 3 0
    blen 0 4
    ignore 0
    big 1
    slot 0 0.5
    slot nil raised 1 TypeError: can't convert nil into Float
    count 0 7
    count nil raised 1 TypeError: no implicit conversion of nil into Integer
  OUT

  def test_the_typed_entries_answer_plain_c_callers
    omit("spinel and cc are required") if Fixtures.spinel.empty? || Fixtures.which("cc").empty?
    Dir.mktmpdir do |dir|
      gen, = Fixtures.calc_tree(dir)
      lib = RbConfig::CONFIG["host_os"].include?("linux") ? %w[-lm -lcrypt] : %w[-lm]
      out, status = Open3.capture2e("cc", "-O1", "-w", "-I#{gen}/include", "-I#{gen}/src", "-DSP_INT_OVERFLOW_MODE_RAISE",
                                    Fixtures::CALL_HOST, *Fixtures.runtime_sources(gen), *lib, "-o", "#{dir}/host")
      assert status.success?, out
      out, = Open3.capture2e("#{dir}/host")
      assert_equal EXPECTED, out
    end
  end
end
