require "test_helper"

class TestProxy < Test::Unit::TestCase
  def test_the_bridge_lists_the_classes_spinel_exports
    ruby = SpinelMrbgem::Proxy.bridge(Fixtures.tally_classes)
    assert_include ruby, "class SpinelMrbgemBridge\n"
    assert_include ruby, "  def self.classes = [Tally, Tally::Counter, Tally::Loud, Tally::Util]\n"
    assert_include ruby, "  #: () -> singleton(SpinelMrbgemBridge)\n  def self.it = SpinelMrbgemBridge\n"
    assert_nothing_raised { RubyVM::InstructionSequence.compile(ruby) }
  end

  def test_the_tables_place_each_class_in_its_namespace_and_under_its_superclass
    c = SpinelMrbgem::Proxy.tables(Fixtures.tally_classes)
    assert_include c, "#define SX_N 5\n"
    assert_include c, %(static const char *const sx_path[SX_N] = { "Tally", "Tally::Counter", "Tally::Error", "Tally::Loud", "Tally::Util" };)
    assert_include c, %(static const char *const sx_leaf[SX_N] = { "Tally", "Counter", "Error", "Loud", "Util" };)
    assert_include c, "static const int sx_outer[SX_N] = { -1, 0, 0, 0, 0 };"
    assert_include c, "static const int sx_super[SX_N] = { -1, -1, -1, 1, -1 };"
    assert_include c, %(static const char *const sx_super_name[SX_N] = { NULL, NULL, "StandardError", NULL, NULL };)
    assert_include c, "static const char sx_kind[SX_N] = { 'm', 'c', 'e', 'c', 'm' };"
    assert_include c, "static const int sx_export[SX_N] = { 0, 1, -1, 2, 3 };"
  end

  def test_proxy_c_has_a_half_for_each_vm
    c = SpinelMrbgem::Proxy.render(Fixtures.library([], classes: Fixtures.tally_classes))
    assert_include c, %(#include "calc_spinel.h")
    assert_match(/#if defined\(PICORB_VM_MRUBYC\)\n#include <mrubyc.h>.*#else\n#include <mruby.h>/m, c)
    assert_include c, "sx_bridge = sp_box_class(sp_SpinelMrbgemBridge_s_it());"
    assert_include c, "if (calc_spinel_try(sx_body, &c, &cls, &msg)) {"
    assert_include c, "void sx_proxy_init(mrb_state *mrb) {"
    assert_include c, "void sx_proxy_init(mrbc_vm *vm) {"
    assert_include c, %(mrbc_raise(vm, MRBC_CLASS(NotImplementedError), "spinel-mrbgem passes no block on mruby/c");)
  end
end
