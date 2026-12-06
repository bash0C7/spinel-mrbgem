require "test_helper"

class TestRubygem < Test::Unit::TestCase
  def setup
    @gem = SpinelMrbgem::Rubygem.new(Fixtures.tiny_text_spec)
  end

  def test_reads_where_the_gem_s_requires_resolve_and_its_signatures
    assert_equal [File.join(Fixtures::TINY_TEXT, "lib")], @gem.includes
    assert_equal "tiny/text", @gem.feature
    assert_equal [File.join(Fixtures::TINY_TEXT, "sig")], @gem.sigs
  end

  def test_the_entries_are_the_public_module_methods_of_required_arguments
    assert_equal %w[TinyText.plain TinyText.ratio TinyText.shout TinyText.squeeze TinyText.vowels], @gem.entries
  end

  def test_the_classes_come_namespace_and_superclass_first
    assert_equal Fixtures.tally_classes, SpinelMrbgem::Rubygem.new(Fixtures.tally_spec).classes
    assert_equal %w[TinyText TinyText::Count], @gem.classes.map(&:path)
  end

  def test_refuses_a_default_gem
    spec = Gem::Specification.new { |s| s.name = "kit"; s.version = "1.0" }
    spec.loaded_from = File.join(Gem.default_specifications_dir, "kit-1.0.gemspec")
    error = assert_raise(SpinelMrbgem::Error) { SpinelMrbgem::Rubygem.new(spec) }
    assert_equal "kit-1.0 is a default gem of Ruby; spinel-mrbgem compiles a gem installed in its own directory", error.message
  end

  def test_names_the_files_it_looked_for_when_the_gem_has_no_feature
    spec = Fixtures.tiny_text_spec.dup
    spec.name = "tiny-word"
    error = assert_raise(SpinelMrbgem::Error) { SpinelMrbgem::Rubygem.new(spec).feature }
    assert_include error.message, "has none of tiny-word.rb, tiny/word.rb in "
  end
end
