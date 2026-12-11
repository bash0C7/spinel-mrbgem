require "test_helper"

class TestProxy < Test::Unit::TestCase
  def test_the_bridge_lists_the_classes_spinel_exports
    ruby = SpinelMrbgem::Proxy.bridge(Fixtures.tally_classes)
    assert_include ruby, "class SpinelMrbgemBridge\n"
    assert_include ruby, "  def self.classes = [Tally, Tally::Counter, Tally::Loud, Tally::Util]\n"
    assert_include ruby, "  #: () -> singleton(SpinelMrbgemBridge)\n  def self.it = SpinelMrbgemBridge\n"
    assert_nothing_raised { RubyVM::InstructionSequence.compile(ruby) }
    assert_not_include ruby, "Queue"
  end

  def test_the_bridge_of_a_gem_with_threads_holds_the_mailbox
    ruby = SpinelMrbgem::Proxy.bridge(Fixtures.tally_classes, threads: true)
    assert_include ruby, "  @mail = Queue.new\n"
    assert_include ruby, "  def self.call(job)\n"
    assert_include ruby, "  def self.ask(pr, args, cross)\n"
    assert_nothing_raised { RubyVM::InstructionSequence.compile(ruby) }
  end

  def mailbox
    Class.new.tap { _1.class_eval(SpinelMrbgem::Proxy.bridge([], threads: true).sub(/\Aclass \w+\n/, "").sub(/^end\n\z/, "")) }
  end

  def test_the_mailbox_runs_blocks_on_the_calling_thread_and_their_calls_on_the_asking_thread
    bridge = mailbox
    main = Thread.current
    log = Queue.new
    inner = -> { log << [:inner, Thread.current]; 1 }
    pr = ->(x) { log << [:block, Thread.current]; x * 2 + bridge.call(inner) }
    askers = Queue.new
    job = -> { Array.new(3) { |i| Thread.new { askers << Thread.current; bridge.ask(pr, [i], true) } }.map(&:value) }
    assert_equal [1, 3, 5], bridge.call(job)
    entries = Array.new(log.size) { log.pop }
    asking = Array.new(askers.size) { askers.pop }
    assert_equal [main] * 3, entries.select { _1[0] == :block }.map(&:last)
    assert_equal asking.sort_by(&:object_id), entries.select { _1[0] == :inner }.map(&:last).sort_by(&:object_id)
  end

  def test_the_mailbox_runs_each_call_from_the_vm_on_one_thread_and_raises_what_the_job_raises
    bridge = mailbox
    first = bridge.call(-> { Thread.current })
    assert_not_same Thread.current, first
    assert_same first, bridge.call(-> { Thread.current })
    bad = ->(_) { raise ArgumentError, "bad" }
    assert_equal "bad", assert_raise(ArgumentError) { bridge.call(-> { bridge.ask(bad, [1], false) }) }.message
  end

  def test_the_mailbox_hands_an_interrupt_during_a_block_to_the_vm_after_the_call
    bridge = mailbox
    main = Thread.current
    pr = ->(_) { main.raise(ArgumentError, "aimed at the VM"); sleep 0.05; :done }
    got = nil
    e = assert_raise(ArgumentError) { bridge.call(-> { got = bridge.ask(pr, [0], false) }) }
    assert_equal ["aimed at the VM", :done], [e.message, got]
  end

  def test_the_mailbox_answers_a_call_whose_thread_ends_and_goes_on
    bridge = mailbox
    assert_raise(ThreadError) { bridge.call(-> { Thread.current.kill }) }
    assert_equal 1, bridge.call(-> { 1 })
    asker = nil
    pr = ->(_) { asker.kill; asker.join; bridge.call(-> { 2 }) }
    assert_equal 2, bridge.call(-> { asker = Thread.new { bridge.ask(pr, [0], true) }; sleep 0.01 until asker.join(0.01); 2 })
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
    assert_include c, "int raised = calc_spinel_try(sx_body, &c, &cls, &msg);"
    assert_include c, "void sx_proxy_init(mrb_state *mrb) {"
    assert_include c, "void sx_proxy_init(mrbc_vm *vm) {"
    assert_include c, "#ifdef SP_THREADS\n#define SX_MAIL 1\n#endif"
    assert_include c, "for (const sp_ext_method *m = sp_ext_methods(sx_cls_id[i]); m && m->name; m++) {"
    assert_include c, %(mrbc_raise(vm, MRBC_CLASS(NotImplementedError), "spinel-mrbgem passes no block on mruby/c");)
  end
end
