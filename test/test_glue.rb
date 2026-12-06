require "test_helper"

class TestGlue < Test::Unit::TestCase
  def lib = Fixtures.library([Fixtures.entry("add", "sp_int", "sp_int", "sp_int"),
                              Fixtures.entry("greet", "sp_String *", "sp_String *"),
                              Fixtures.entry("even?", "sp_bool", "sp_int", cname: "sp_Calc_s_even_p"),
                              Fixtures.entry("go", "void")])

  def vm = SpinelMrbgem::Instance.new(api: "calc", worker: nil)
  def worker = SpinelMrbgem::Instance.new(api: "calc_w1", worker: 1)

  def test_the_header_states_the_contract_in_plain_c
    h = SpinelMrbgem::Glue.header(lib, [vm])
    assert_include h, "void calc_init(void);"
    assert_include h, "int calc_Calc_add(intptr_t a0, intptr_t a1, intptr_t *ret);"
    assert_include h, "int calc_Calc_greet(const char *s0, size_t n0, const char **ret, size_t *ret_len);"
    assert_include h, "int calc_Calc_even_p(intptr_t a0, bool *ret);"
    assert_include h, "int calc_Calc_go(void);"
    assert_not_include h, "sp_"
  end

  def test_the_source_calls_each_entry_inside_the_try_frame
    c = SpinelMrbgem::Glue.source(lib, vm)
    assert_include c, %(#include "calc_spinel.h")
    assert_include c, "if (!calc_spinel_try(body, ctx, &cls, &msg)) return 0;"
    assert_include c, "sp_String * a0 = SP_STR_HDL(sp_str_from_bytes(c->s0, c->n0)); SP_GC_ROOT(a0);"
    assert_include c, "c->ret = SP_STR_B(sp_Calc_s_greet(a0));\n  c->ret_len = c->ret ? sp_str_byte_len(c->ret) : 0;"
    assert_include c, "c->ret = sp_Calc_s_even_p(c->a0);"
  end

  def test_each_entry_has_its_rbs_signature
    assert_equal ["(Integer, Integer) -> Integer", "(String) -> String", "(Integer) -> bool", "() -> nil"],
                 lib.entries.map { SpinelMrbgem::Glue.signature(_1) }
  end

  def test_a_worker_instance_has_its_own_entries_over_the_same_kernel
    h = SpinelMrbgem::Glue.header(lib, [vm, worker])
    assert_include h, "int calc_Calc_add(intptr_t a0, intptr_t a1, intptr_t *ret);"
    assert_include h, "int calc_w1_Calc_add(intptr_t a0, intptr_t a1, intptr_t *ret);"
    c = SpinelMrbgem::Glue.source(lib, worker)
    assert_include c, "if (!calc_spinel_try(body, ctx, &cls, &msg)) return 0;"
    assert_include c, "int calc_w1_Calc_add(intptr_t a0, intptr_t a1, intptr_t *ret) {"
    one = Fixtures.library([Fixtures.entry("add", "sp_int", "sp_int", "sp_int")])
    assert_equal %w[calc_w1_init calc_w1_error_class calc_w1_error_message calc_w1_Calc_add], SpinelMrbgem::Glue.exports(one, worker)
  end

  def test_a_maybe_nil_return_crosses_as_its_rbs_class
    one = Fixtures.library([Fixtures.entry("slot", "sp_ofloat", "sp_int"), Fixtures.entry("count", "sp_oint", "sp_int")])
    h = SpinelMrbgem::Glue.header(one, [vm])
    assert_include h, "int calc_Calc_slot(intptr_t a0, double *ret);"
    assert_include h, "int calc_Calc_count(intptr_t a0, intptr_t *ret);"
    c = SpinelMrbgem::Glue.source(one, vm)
    assert_include c, "c->ret = sp_ofloat_arg(sp_Calc_s_slot(c->a0));"
    assert_include c, "c->ret = sp_oint_arg_of(sp_Calc_s_count(c->a0));"
    assert_equal "(Integer) -> Float", SpinelMrbgem::Glue.signature(one.entries.first)
    error = assert_raise(SpinelMrbgem::Error) { SpinelMrbgem::Glue.source(Fixtures.library([Fixtures.entry("put", "void", "sp_oint")]), vm) }
    assert_equal "Calc.put has sp_oint, which crosses no contract spinel-mrbgem writes", error.message
  end

  def test_a_type_outside_the_contract_names_the_entry
    error = assert_raise(SpinelMrbgem::Error) { SpinelMrbgem::Glue.source(Fixtures.library([Fixtures.entry("sum", "sp_int", "sp_IntArray *")]), vm) }
    assert_equal "Calc.sum has sp_IntArray *, which crosses no contract spinel-mrbgem writes", error.message
  end
end
