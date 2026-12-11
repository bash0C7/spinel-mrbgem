module SpinelMrbgem
  # VM classes over a rubygem's classes. The kernel holds a bridge class whose singleton methods the
  # VM reaches through spinel's `--ext-class` contract: the gem's class values, a table that keeps the
  # objects the VM holds, and the Arrays and Hashes a call passes. proxy.c defines a VM class or
  # module for each class of the gem, each method spinel's table lists, and one function that passes
  # every call to `sp_ext_send_kw` and converts the arguments and the result.
  module Proxy
    module_function

    BRIDGE = "SpinelMrbgemBridge".freeze
    MAXARGS = 16

    # The bridge class's Ruby source for +classes+. With +threads+, for a gem that starts threads, it
    # also holds the mailbox: `call`, on the VM's thread, runs a job on a thread of the gem, the thread
    # whose block the VM's thread runs or else one thread that stands for the VM, and meanwhile runs each
    # block a thread of the gem sends with `ask`, which runs on the asking thread each job a call sends it.
    #: (Array[Klass], ?threads: bool) -> String
    def bridge(classes, threads: false)
      list = classes.reject { _1.kind == "exception" }.map(&:path).join(", ")
      <<~RUBY
        class #{BRIDGE}
          @objs = {}
          @next = 0
        #{threads ? MAIL_STATE : ''}

          #: () -> singleton(#{BRIDGE})
          def self.it = #{BRIDGE}

          def self.classes = [#{list}]

        #{BOXES}#{threads ? MAILBOX : ''}end
      RUBY
    end

    BOXES = <<~RUBY.gsub(/^(?=.)/, "  ").freeze
      def self.keep(o)
        @next += 1
        @objs[@next] = o
        @next
      end

      def self.get(i) = @objs[i]

      def self.drop(i)
        @objs.delete(i)
        nil
      end

      def self.ary_new = [nil, 0, 0.0, "", :s, [], {}].clear

      def self.ary_push(a, v)
        a.push(v)
        nil
      end

      def self.ary_len(a) = a.length

      def self.ary_at(a, i) = a[i]

      def self.hash_new = { nil => nil, 0 => 0, 0.0 => 0.0, "" => "", s: :s, [] => [], {} => {} }.clear

      def self.hash_set(h, k, v)
        h[k] = v
        nil
      end

      def self.hash_keys(h) = h.keys

      def self.hash_get(h, k) = h[k]

      def self.kind(v)
        case v
        when Array then 1
        when Hash then 2
        when String then 3
        else 0
        end
      end
    RUBY

    MAIL_STATE = <<~RUBY.gsub(/^(?=.)/, "  ").freeze
      @mail = Queue.new
      @inbox = nil
      @vm = nil
      @asker = nil
      @cross = false
      @seq = 0
      @done = {}
    RUBY

    MAILBOX = <<~RUBY.gsub(/^(?=.)/, "  ").freeze

      def self.vm_inbox
        if @inbox.nil? || @inbox.closed? || !@vm.alive?
          inbox = Queue.new
          @inbox = inbox
          @vm = Thread.new do
            Thread.current.report_on_exception = false
            loop { work(inbox.pop, inbox) }
          end
        end
        @inbox
      end

      def self.call(job)
        @seq += 1
        token = @seq
        m = [0, job, token]
        asker = @asker
        if asker.nil? || asker.closed?
          vm_inbox.push(m)
        else
          begin
            asker.push(m)
          rescue ClosedQueueError
            vm_inbox.push(m)
          end
        end
        interrupt = nil
        begin
          until @done.key?(token)
            m = @mail.pop
            if m[0] == 1
              @done[m[1]] = m[2]
            else
              answer(m)
            end
          end
        rescue Exception => e
          interrupt ||= e
          retry
        end
        v, e = @done.delete(token)
        raise interrupt if interrupt
        raise e if e
        v
      end

      def self.cross = @cross

      def self.work(m, inbox)
        _, job, token = m
        r = [nil, ThreadError.new("the thread that ran the call ended")]
        ended = true
        begin
          r = [job.call, nil]
          ended = false
        rescue Exception => e
          r = [nil, e]
          ended = false
        ensure
          inbox.close if ended
          @mail.push([1, token, r])
        end
      end

      def self.answer(m)
        _, pr, args, inbox, cross = m
        up = @asker
        up_cross = @cross
        @asker = inbox
        @cross = cross
        r = [nil, ThreadError.new("the block did not finish")]
        begin
          Thread.handle_interrupt(Exception => :never) do
            r = begin
              [pr.call(*args), nil]
            rescue Exception => e
              [nil, e]
            end
          end
        ensure
          @asker = up
          @cross = up_cross
          begin
            inbox.push([3, r]) unless inbox.closed?
          rescue ClosedQueueError
            nil
          end
        end
      end

      def self.ask(pr, args, cross)
        inbox = Queue.new
        @mail.push([2, pr, args, inbox, cross])
        begin
          m = inbox.pop
          while m[0] == 0
            work(m, inbox)
            m = inbox.pop
          end
        ensure
          inbox.close
          while (left = inbox.pop)
            @mail.push([1, left[2], [nil, ThreadError.new("the thread that called the block ended")]]) if left[0] == 0
          end
        end
        v, e = m[1]
        raise e if e
        v
      end
    RUBY

    # proxy.c for +lib+: `sx_proxy_init`, which the binding's init calls first, and
    # `sx_proxy_class(i)`, the VM class of the i-th of +lib.classes+.
    #: (untyped, ?members: Hash[String, Array[Array[String]]]?) -> String
    def render(lib, members: nil)
      dyn = !members.nil?
      <<~C
        #include <stdlib.h>
        #include <string.h>
        #include "#{dyn ? 'kernel' : "#{lib.name}_spinel"}.h"
        #{dyn ? '' : "#ifdef SP_THREADS\n#define SX_MAIL 1\n#endif"}
        #{tables(lib.classes)}
        #{dyn ? Dynamic.tables(lib.classes, members) : "static int sx_cls_id[SX_N];\nstatic int sx_ready;"}
        static sp_RbVal sx_bridge;

        static sp_RbVal sx_b(const char *name, int argc, const sp_RbVal *argv) {
          sp_RbVal out = sp_box_nil();
          sp_ext_send(sx_bridge, name, argc, argv, &out);
          return out;
        }
        static void sx_keep(sp_RbVal keep, sp_RbVal v) {
          SP_GC_ROOT_RBVAL(keep);
          SP_GC_ROOT_RBVAL(v);
          sp_RbVal a[2] = { keep, v };
          sx_b("ary_push", 2, a);
        }
        static sp_RbVal sx_at(sp_RbVal a, sp_int i) {
          SP_GC_ROOT_RBVAL(a);
          sp_RbVal x[2] = { a, sp_box_int(i) };
          return sx_b("ary_at", 2, x);
        }
        #{dyn ? DYNAMIC_SETUP : STATIC_SETUP}
        static void sx_drop(void *p) {
          sp_RbVal id = sp_box_int(*(sp_int *)p);
          sx_b("drop", 1, &id);
        }
        #if defined(PICORB_VM_MRUBYC)
        #{Mrubyc.render(lib, members:)}
        #else
        #{Mruby.render(lib, members:)}
        #endif
      C
    end

    STATIC_SETUP = <<~C.freeze
      static int sx_of_id(int cls_id) {
        for (int i = 0; i < SX_N; i++) if (sx_export[i] >= 0 && sx_cls_id[i] == cls_id) return i;
        return -1;
      }
      static void sx_setup(void *p) {
        (void)p;
        sx_bridge = sp_box_class(sp_#{BRIDGE}_s_it());
        sp_RbVal list = sx_b("classes", 0, NULL);
        SP_GC_ROOT_RBVAL(list);
        for (int i = 0; i < SX_N; i++) if (sx_export[i] >= 0) sx_cls_id[i] = sx_at(list, sx_export[i]).cls_id;
        sx_ready = 1;
      }
    C

    DYNAMIC_SETUP = <<~C.freeze
      static int sx_of_export(int e) {
        for (int i = 0; i < SX_N; i++) if (sx_export[i] == e) return i;
        return -1;
      }
      static void sx_setup(void *p) {
        (void)p;
        sx_bridge = sp_#{BRIDGE}_s_it();
        sx_b("start", 0, NULL);
      }
    C

    # The C tables of +classes+: each one's path, name, namespace and superclass (their index, or
    # -1), a builtin superclass's name, its kind, and its index in the bridge's `classes`, or -1.
    #: (Array[Klass]) -> String
    def tables(classes)
      index = ->(path) { classes.index { _1.path == path } || -1 }
      exported = -1
      export = classes.map { _1.kind == "exception" ? -1 : (exported += 1) }
      str = ->(list) { list.map { _1 ? _1.inspect : "NULL" }.join(", ") }
      <<~C
        #define SX_N #{classes.length}
        #define SX_MAXARGS #{MAXARGS}
        static const char *const sx_path[SX_N] = { #{str.(classes.map(&:path))} };
        static const char *const sx_leaf[SX_N] = { #{str.(classes.map { _1.path.split('::').last })} };
        static const int sx_outer[SX_N] = { #{classes.map { index.(_1.path.rpartition('::').first) }.join(', ')} };
        static const int sx_super[SX_N] = { #{classes.map { index.(_1.superclass) }.join(', ')} };
        static const char *const sx_super_name[SX_N] = { #{str.(classes.map { index.(_1.superclass) < 0 ? _1.superclass : nil })} };
        static const char sx_kind[SX_N] = { #{classes.map { "'#{_1.kind[0]}'" }.join(', ')} };
        static const int sx_export[SX_N] = { #{export.join(', ')} };
      C
    end

    # proxy.c's VM half for mruby (PICORB_VM_MRUBY).
    module Mruby
      module_function

      DYN_KLASS = 'if (i >= 0 && sx_export[i] >= 0) { sp_RbVal e = sp_box_int(sx_export[i]); return sx_b("klass", 1, &e); }'

      STATIC_OUT = <<~C.freeze
        case SP_TAG_CLASS: {
          int i = sx_of_id(v.cls_id);
          if (i >= 0) return mrb_obj_value(sx_vm[i]);
          break;
        }
        case SP_TAG_OBJ: {
          if (v.cls_id >= 0) {
            int i = sx_of_id(v.cls_id);
            if (i < 0) break;
            sp_int id = sx_b("keep", 1, &v).v.i;
            return mrb_obj_value(mrb_data_object_alloc(mrb, sx_vm[i], (void *)(intptr_t)id, &sx_type));
          }
          sp_int kind = sx_b("kind", 1, &v).v.i;
      C

      DYN_OUT = <<~C.freeze
        case SP_TAG_CLASS:
        case SP_TAG_OBJ: {
          sp_int kind = sx_b("kind_obj", 1, &v).v.i;
          if (kind >= 4) {
            int i = sx_of_export((int)((kind - 4) >> 1));
            if (i < 0) break;
            if ((kind - 4) & 1) return mrb_obj_value(sx_vm[i]);
            sp_int id = sx_b("keep", 1, &v).v.i;
            return mrb_obj_value(mrb_data_object_alloc(mrb, sx_vm[i], (void *)(intptr_t)id, &sx_type));
          }
      C

      STATIC_SEND = <<~C.freeze
        if (!sp_ext_send_kw(recv, c->name, (int)c->argc, args, kw, blk, &out)) {
          c->nomethod = 1;
          return;
        }
      C

      DYN_SEND = <<~C.freeze
        sp_RbVal list = sx_b("ary_new", 0, NULL);
        SP_GC_ROOT_RBVAL(list);
        for (mrb_int i = 0; i < c->argc; i++) {
          sp_RbVal x[2] = { list, args[i] };
          sx_b("ary_push", 2, x);
        }
        sp_RbVal nm = sp_box_str_new(sp_str_from_bytes(c->name, (sp_int)strlen(c->name)));
        sx_keep(keep, nm);
        sp_RbVal x[5] = { recv, nm, list, kw, blk };
        out = sx_b("dispatch", 5, x);
      C

      DYN_MISSING = <<~C.freeze
        static mrb_value sx_missing(mrb_state *mrb, mrb_value self) {
          sx_call c;
          memset(&c, 0, sizeof c);
          c.mrb = mrb;
          c.self = self;
          c.kw = c.blk = c.ret = mrb_nil_value();
          mrb_kwargs kwargs = { 0, 0, NULL, NULL, &c.kw };
          mrb_get_args(mrb, "n*:&", &c.mid, &c.argv, &c.argc, &kwargs, &c.blk);
          return sx_send_call(mrb, &c);
        }
        static void sx_responds(void *p) {
          sx_call *c = (sx_call *)p;
          sp_RbVal keep = sx_b("ary_new", 0, NULL);
          SP_GC_ROOT_RBVAL(keep);
          c->keep = &keep;
          sp_RbVal recv = sx_in(c, c->self);
          SP_GC_ROOT_RBVAL(recv);
          sp_RbVal nm = sp_box_str_new(sp_str_from_bytes(c->name, (sp_int)strlen(c->name)));
          sx_keep(keep, nm);
          if (c->err) return;
          sp_RbVal x[2] = { recv, nm };
          sp_RbVal out = sx_b("responds", 2, x);
          c->ret = mrb_bool_value(out.tag == SP_TAG_BOOL ? out.v.b != 0 : out.tag != SP_TAG_NIL);
        }
        static mrb_value sx_respond(mrb_state *mrb, mrb_value self) {
          sx_call c;
          memset(&c, 0, sizeof c);
          c.mrb = mrb;
          c.self = self;
          c.kw = c.blk = c.ret = mrb_nil_value();
          mrb_bool priv = 0;
          mrb_get_args(mrb, "n|b", &c.mid, &priv);
          char name[256];
          sx_name(mrb, &c, name, sizeof name);
          return sx_call_run(mrb, &c, sx_responds);
        }
      C

      STATIC_DEFINE = <<~C.freeze
        for (const sp_ext_method *m = sp_ext_methods(sx_cls_id[i]); m && m->name; m++) {
          if (m->singleton) mrb_define_class_method(mrb, sx_vm[i], m->name, sx_send, MRB_ARGS_ANY());
          else mrb_define_method(mrb, sx_vm[i], m->name, sx_send, MRB_ARGS_ANY());
        }
      C

      DYN_DEFINE = <<~C.freeze
        for (const char *const *m = sx_inst[i]; *m; m++) mrb_define_method(mrb, sx_vm[i], *m, sx_send, MRB_ARGS_ANY());
        for (const char *const *m = sx_sing[i]; *m; m++) mrb_define_class_method(mrb, sx_vm[i], *m, sx_send, MRB_ARGS_ANY());
        if (sx_kind[i] == 'c') {
          mrb_define_method(mrb, sx_vm[i], "method_missing", sx_missing, MRB_ARGS_ANY());
          mrb_define_method(mrb, sx_vm[i], "respond_to_missing?", sx_respond, MRB_ARGS_ARG(1, 1));
          mrb_define_class_method(mrb, sx_vm[i], "new", sx_send, MRB_ARGS_ANY());
        }
        mrb_define_class_method(mrb, sx_vm[i], "method_missing", sx_missing, MRB_ARGS_ANY());
        mrb_define_class_method(mrb, sx_vm[i], "respond_to_missing?", sx_respond, MRB_ARGS_ARG(1, 1));
      C

      #: (untyped, ?members: Hash[String, Array[Array[String]]]?) -> String
      def render(lib, members: nil)
        n = lib.name
        dyn = !members.nil?
        try = dyn ? "fx_kernel_init_try" : "#{n}_spinel_try"
        <<~C
          #include <mruby.h>
          #include <mruby/array.h>
          #include <mruby/class.h>
          #include <mruby/data.h>
          #include <mruby/error.h>
          #include <mruby/hash.h>
          #include <mruby/proc.h>
          #include <mruby/string.h>
          #include <mruby/variable.h>

          static struct RClass *sx_vm[SX_N];

          #{dyn ? "static int sx_closed;\nvoid sx_proxy_final(void) { sx_closed = 1; }" : ""}
          static void sx_free(mrb_state *mrb, void *p) {
            const char *cls, *msg;
            sp_int id = (sp_int)(intptr_t)p;
            (void)mrb;
            if (!id#{dyn ? " || sx_closed" : ""}) return;
            int d = sp_native_callback_enter();
            #{try}(sx_drop, &id, &cls, &msg);
            sp_native_callback_leave(d);
          }
          static const mrb_data_type sx_type = { "spinel_mrbgem", sx_free };

          typedef struct {
            mrb_state *mrb;
            mrb_value self, kw, blk, ret;
            const mrb_value *argv;
            mrb_int argc;
            mrb_sym mid;
            const char *name;
            const char *err;
            int nomethod;
            void *bk;
            sp_RbVal *keep;
            sp_RbVal recv, kwv, blkv;
            sp_RbVal *args;
          } sx_call;

          typedef struct { sp_Proc *proc; mrb_int slot; void *home; } sx_blk;
          typedef struct { mrb_int slot; int brk; char name[]; } sx_tag;
          typedef struct {
            void *obj;
            sp_int kept;
            mrb_int slot, blk_slot;
            int live, cross, brk;
            struct mrb_context *ctx;
            const struct REnv *home;
          } sx_raised;
          #define SX_RAISED 64
          static mrb_state *sx_mrb;
          static mrb_value sx_reg;
          static mrb_int *sx_free_slots, *sx_dead;
          static int sx_nfree, sx_cfree, sx_ndead, sx_cdead, sx_next_raised, sx_ntags, sx_ctags;
          static sx_raised sx_raises[SX_RAISED];
          static sx_tag **sx_tags;
          static const char *const sx_std[] = {
            "Exception", "ScriptError", "NotImplementedError", "StandardError", "ArgumentError", "EncodingError",
            "FiberError", "FrozenError", "IOError", "EOFError", "IndexError", "KeyError", "StopIteration",
            "ClosedQueueError", "LocalJumpError", "NameError", "NoMethodError", "RangeError", "FloatDomainError",
            "RegexpError", "RuntimeError", "SecurityError", "SystemCallError", "ThreadError", "TypeError",
            "ZeroDivisionError", "NoMatchingPatternError", "NoMatchingPatternKeyError", "SystemExit",
            "SignalException", "Interrupt", "SystemStackError", "NoMemoryError", NULL
          };
          #ifdef SP_THREADS
          #include <pthread.h>
          static pthread_mutex_t sx_dead_lock = PTHREAD_MUTEX_INITIALIZER;
          #define SX_LOCK() pthread_mutex_lock(&sx_dead_lock)
          #define SX_UNLOCK() pthread_mutex_unlock(&sx_dead_lock)
          #else
          #define SX_LOCK() ((void)0)
          #define SX_UNLOCK() ((void)0)
          #endif
          static void *sx_grow(void *p, int *cap, size_t size) {
            *cap = *cap ? *cap * 2 : 16;
            return realloc(p, size * (size_t)*cap);
          }
          static mrb_int sx_hold(mrb_state *mrb, mrb_value v) {
            mrb_int slot = sx_nfree ? sx_free_slots[--sx_nfree] : RARRAY_LEN(sx_reg);
            mrb_ary_set(mrb, sx_reg, slot, v);
            return slot;
          }
          static void sx_release(mrb_state *mrb, mrb_int slot) {
            mrb_ary_set(mrb, sx_reg, slot, mrb_nil_value());
            if (sx_nfree == sx_cfree) sx_free_slots = (mrb_int *)sx_grow(sx_free_slots, &sx_cfree, sizeof(mrb_int));
            sx_free_slots[sx_nfree++] = slot;
          }
          static void sx_blk_fin(void *p) {
            sx_blk *b = (sx_blk *)p;
            SX_LOCK();
            if (sx_ndead == sx_cdead) sx_dead = (mrb_int *)sx_grow(sx_dead, &sx_cdead, sizeof(mrb_int));
            sx_dead[sx_ndead++] = b->slot;
            SX_UNLOCK();
          }
          static void sx_blk_scan(void *p) {
            sx_blk *b = (sx_blk *)p;
            if (b->proc) sp_gc_mark(b->proc);
          }
          static void sx_cap_scan(void *p) { sp_gc_mark(p); }
          static void sx_bury(mrb_state *mrb) {
            SX_LOCK();
            for (int i = 0; i < sx_ndead; i++) sx_release(mrb, sx_dead[i]);
            sx_ndead = 0;
            SX_UNLOCK();
          }
          static void sx_drop_raised(mrb_state *mrb, sx_raised *e) {
            if (!e->live) return;
            e->live = 0;
            sx_release(mrb, e->slot);
            if (e->ctx) sx_release(mrb, e->blk_slot);
            sp_RbVal id = sp_box_int(e->kept);
            sx_b("drop", 1, &id);
          }
          static const char *sx_tag_for(mrb_state *mrb, const char *name, struct RClass *vm, int brk) {
            for (int i = 0; i < sx_ntags; i++) {
              sx_tag *t = sx_tags[i];
              if (t->brk == brk && !strcmp(t->name, name) && (brk || mrb_class_ptr(mrb_ary_ref(mrb, sx_reg, t->slot)) == vm)) return t->name;
            }
            sx_tag *t = (sx_tag *)malloc(sizeof(sx_tag) + strlen(name) + 1);
            strcpy(t->name, name);
            t->brk = brk;
            t->slot = brk ? -1 : sx_hold(mrb, mrb_obj_value(vm));
            if (sx_ntags == sx_ctags) sx_tags = (sx_tag **)sx_grow(sx_tags, &sx_ctags, sizeof(sx_tag *));
            sx_tags[sx_ntags++] = t;
            return t->name;
          }
          static sx_tag *sx_tag_of(const char *cls) {
            for (int i = 0; cls && i < sx_ntags; i++) if (sx_tags[i]->name == cls) return sx_tags[i];
            return NULL;
          }
          static void sx_record(mrb_state *mrb, sp_RbVal obj, mrb_value exc, int cross, sx_blk *b) {
            sx_raised *e = &sx_raises[sx_next_raised];
            sx_next_raised = (sx_next_raised + 1) % SX_RAISED;
            sx_drop_raised(mrb, e);
            e->obj = obj.v.p;
            e->kept = sx_b("keep", 1, &obj).v.i;
            e->slot = sx_hold(mrb, exc);
            e->cross = cross;
            e->ctx = NULL;
            if (!mrb_exception_p(exc)) {
              mrb_value blk = mrb_ary_ref(mrb, sx_reg, b->slot);
              const struct RProc *p = mrb_proc_ptr(blk);
              uintptr_t to = ((struct RBreak *)mrb_obj_ptr(exc))->ci_break_index;
              e->ctx = mrb->c;
              e->blk_slot = sx_hold(mrb, blk);
              e->brk = to >= 1 && mrb->c->cibase + to <= mrb->c->ci && mrb->c->cibase[to - 1].proc == p->upper;
              e->home = NULL;
              while (p->upper && !MRB_PROC_SCOPE_P(p) && !MRB_PROC_STRICT_P(p)) {
                e->home = MRB_PROC_ENV(p);
                p = p->upper;
              }
            }
            e->live = 1;
          }
          static int sx_jump_alive(mrb_state *mrb, sx_raised *e, mrb_value jump) {
            uintptr_t to = ((struct RBreak *)mrb_obj_ptr(jump))->ci_break_index;
            uintptr_t top = (uintptr_t)(mrb->c->ci - mrb->c->cibase);
            if (e->cross || e->ctx != mrb->c || to > top) return 0;
            if (e->brk) {
              const struct RProc *p = mrb_proc_ptr(mrb_ary_ref(mrb, sx_reg, e->blk_slot));
              return !MRB_PROC_ORPHAN_P(p) && to >= 1 && mrb->c->cibase[to - 1].proc == p->upper;
            }
            for (uintptr_t i = 0; i <= top; i++) if (mrb->c->cibase[i].u.env == e->home) return e->home != NULL;
            return 0;
          }
          static mrb_value sx_recorded(mrb_state *mrb, void *obj) {
            for (int k = 1; obj && k <= SX_RAISED; k++) {
              sx_raised *e = &sx_raises[(sx_next_raised + SX_RAISED - k) % SX_RAISED];
              if (!e->live || e->obj != obj) continue;
              mrb_value exc = mrb_ary_ref(mrb, sx_reg, e->slot);
              if (!e->ctx || sx_jump_alive(mrb, e, exc)) return exc;
              return mrb_exc_new_str(mrb, mrb_class_get(mrb, "LocalJumpError"), mrb_str_new_cstr(mrb, e->brk ? "break from proc-closure" : "unexpected return"));
            }
            return mrb_nil_value();
          }
          static int sx_exception_class_p(mrb_state *mrb, struct RClass *k) {
            for (; k; k = k->super) if (k == mrb->eException_class) return 1;
            return 0;
          }
          static const char *sx_known(mrb_state *mrb, struct RClass *k) {
            for (; k; k = k->super) {
              if (k->tt == MRB_TT_ICLASS) continue;
              for (int i = 0; i < SX_N; i++) if (sx_kind[i] == 'e' && sx_vm[i] == k) return sx_path[i];
              const char *name = mrb_class_name(mrb, k);
              for (int i = 0; name && sx_std[i]; i++) if (!strcmp(sx_std[i], name)) return sx_std[i];
            }
            return "StandardError";
          }

          static int sx_of_vm(struct RClass *c) {
            for (int i = 0; i < SX_N; i++) if (sx_vm[i] == c) return i;
            return -1;
          }
          static sp_RbVal sx_in(sx_call *c, mrb_value v);
          static void sx_in_push(sx_call *c, sp_RbVal a, mrb_value v) {
            SP_GC_ROOT_RBVAL(a);
            sp_RbVal e = sx_in(c, v);
            SP_GC_ROOT_RBVAL(e);
            sp_RbVal x[2] = { a, e };
            sx_b("ary_push", 2, x);
          }
          static void sx_in_pair(sx_call *c, sp_RbVal h, mrb_value k, mrb_value v) {
            SP_GC_ROOT_RBVAL(h);
            sp_RbVal sk = sx_in(c, k);
            SP_GC_ROOT_RBVAL(sk);
            sp_RbVal sv = sx_in(c, v);
            SP_GC_ROOT_RBVAL(sv);
            sp_RbVal x[3] = { h, sk, sv };
            sx_b("hash_set", 3, x);
          }
          static sp_RbVal sx_in(sx_call *c, mrb_value v) {
            mrb_state *mrb = c->mrb;
            sp_RbVal r = sp_box_nil();
            SP_GC_ROOT_RBVAL(r);
            switch (mrb_type(v)) {
            case MRB_TT_FALSE: return mrb_nil_p(v) ? sp_box_nil() : sp_box_bool(0);
            case MRB_TT_TRUE: return sp_box_bool(1);
            case MRB_TT_INTEGER:
              if ((mrb_int)(sp_int)mrb_integer(v) == mrb_integer(v)) return sp_box_int((sp_int)mrb_integer(v));
              c->err = "Integer out of range";
              return r;
            case MRB_TT_FLOAT: return sp_box_float((sp_float)mrb_float(v));
            case MRB_TT_SYMBOL: return sp_box_sym(sp_sym_intern(mrb_sym_name(mrb, mrb_symbol(v))));
            case MRB_TT_STRING:
              r = sp_box_str_new(sp_str_from_bytes(RSTRING_PTR(v), (sp_int)RSTRING_LEN(v)));
              sx_keep(*c->keep, r);
              return r;
            case MRB_TT_ARRAY:
              r = sx_b("ary_new", 0, NULL);
              sx_keep(*c->keep, r);
              for (mrb_int i = 0; i < RARRAY_LEN(v) && !c->err; i++) sx_in_push(c, r, RARRAY_PTR(v)[i]);
              return r;
            case MRB_TT_HASH: {
              mrb_value keys = mrb_hash_keys(mrb, v);
              r = sx_b("hash_new", 0, NULL);
              sx_keep(*c->keep, r);
              for (mrb_int i = 0; i < RARRAY_LEN(keys) && !c->err; i++) sx_in_pair(c, r, RARRAY_PTR(keys)[i], mrb_hash_get(mrb, v, RARRAY_PTR(keys)[i]));
              return r;
            }
            case MRB_TT_CDATA:
              if (DATA_TYPE(v) == &sx_type) {
                sp_RbVal id = sp_box_int((sp_int)(intptr_t)DATA_PTR(v));
                return sx_b("get", 1, &id);
              }
              break;
            case MRB_TT_CLASS:
            case MRB_TT_MODULE: {
              int i = sx_of_vm(mrb_class_ptr(v));
              #{dyn ? DYN_KLASS : 'if (i >= 0 && sx_export[i] >= 0) return sp_box_class((sp_Class){ sx_cls_id[i], 0 });'}
              break;
            }
            default: break;
            }
            c->err = "an argument of a class that spinel-mrbgem does not carry";
            return r;
          }
          static mrb_value sx_out(sx_call *c, sp_RbVal v);
          static mrb_value sx_out_at(sx_call *c, sp_RbVal a, sp_int i) {
            SP_GC_ROOT_RBVAL(a);
            sp_RbVal e = sx_at(a, i);
            SP_GC_ROOT_RBVAL(e);
            return sx_out(c, e);
          }
          static void sx_out_pair(sx_call *c, mrb_value h, sp_RbVal sh, sp_RbVal keys, sp_int i) {
            SP_GC_ROOT_RBVAL(sh);
            SP_GC_ROOT_RBVAL(keys);
            sp_RbVal k = sx_at(keys, i);
            SP_GC_ROOT_RBVAL(k);
            sp_RbVal x[2] = { sh, k };
            sp_RbVal val = sx_b("hash_get", 2, x);
            SP_GC_ROOT_RBVAL(val);
            mrb_value vk = sx_out(c, k);
            mrb_hash_set(c->mrb, h, vk, sx_out(c, val));
          }
          static mrb_value sx_out(sx_call *c, sp_RbVal v) {
            mrb_state *mrb = c->mrb;
            SP_GC_ROOT_RBVAL(v);
            switch (v.tag) {
            case SP_TAG_NIL: return mrb_nil_value();
            case SP_TAG_BOOL: return mrb_bool_value(v.v.b != 0);
            case SP_TAG_INT:
              if ((sp_int)(mrb_int)v.v.i == v.v.i) return mrb_int_value(mrb, (mrb_int)v.v.i);
              c->err = "Integer out of range";
              return mrb_nil_value();
            case SP_TAG_FLT: return mrb_float_value(mrb, (mrb_float)v.v.f);
            case SP_TAG_SYM: {
              const char *s = sp_poly_to_s(v);
              return mrb_symbol_value(mrb_intern(mrb, s, sp_str_byte_len(s)));
            }
            #{dyn ? DYN_OUT : STATIC_OUT}
              if (kind == 3) {
                const char *s = sp_poly_to_s(v);
                return mrb_str_new(mrb, s, (mrb_int)sp_str_byte_len(s));
              }
              if (kind == 1) {
                sp_int len = sx_b("ary_len", 1, &v).v.i;
                mrb_value a = mrb_ary_new_capa(mrb, (mrb_int)len);
                int ai = mrb_gc_arena_save(mrb);
                for (sp_int i = 0; i < len && !c->err; i++) {
                  mrb_ary_push(mrb, a, sx_out_at(c, v, i));
                  mrb_gc_arena_restore(mrb, ai);
                }
                return a;
              }
              if (kind == 2) {
                sp_RbVal keys = sx_b("hash_keys", 1, &v);
                SP_GC_ROOT_RBVAL(keys);
                sp_int len = sx_b("ary_len", 1, &keys).v.i;
                mrb_value h = mrb_hash_new(mrb);
                int ai = mrb_gc_arena_save(mrb);
                for (sp_int i = 0; i < len && !c->err; i++) {
                  sx_out_pair(c, h, v, keys, i);
                  mrb_gc_arena_restore(mrb, ai);
                }
                return h;
              }
              break;
            }
            default: break;
            }
            c->err = "a value of a class that spinel-mrbgem does not carry";
            return mrb_nil_value();
          }

          static mrb_value sx_message_run(mrb_state *mrb, void *p) {
            return mrb_funcall(mrb, *(mrb_value *)p, "message", 0);
          }
          static mrb_value sx_message(mrb_state *mrb, mrb_value exc) {
            mrb_bool failed = 0;
            sp_native_enter();
            mrb_value s = mrb_protect_error(mrb, sx_message_run, &exc, &failed);
            sp_native_leave();
            if (!failed && mrb_string_p(s)) return s;
            struct RBasic *m = mrb_exc_ptr(exc)->mesg;
            return m && m->tt == MRB_TT_STRING ? mrb_obj_value(m) : mrb_str_new_cstr(mrb, mrb_obj_classname(mrb, exc));
          }
          typedef struct { mrb_value blk; mrb_int argc; mrb_value *argv; } sx_yielded;
          static mrb_value sx_yield_run(mrb_state *mrb, void *p) {
            sx_yielded *y = (sx_yielded *)p;
            return mrb_yield_argv(mrb, y->blk, y->argc, y->argv);
          }
          static void sx_yield(void *cap, sp_int argc, sp_int *args) {
            sx_blk *b = (sx_blk *)cap;
            sp_int n = argc < SX_MAXARGS ? argc : SX_MAXARGS;
            (void)args;
          #ifdef SX_MAIL
            if (sp_Thread_current() != sp_Thread_main()) {
              sp_RbVal av[SX_MAXARGS];
              for (sp_int i = 0; i < n; i++) av[i] = sp_proc_arg((int)i);
              sp_RbVal a = sx_b("ary_new", 0, NULL);
              SP_GC_ROOT_RBVAL(a);
              for (sp_int i = 0; i < n; i++) sx_keep(a, av[i]);
              sp_RbVal x[3] = { sp_box_proc(b->proc), a, sp_box_bool((void *)sp_Thread_current() != b->home) };
              sp_proc_ret_set(sx_b("ask", 3, x));
              return;
            }
          #elif defined(SP_THREADS)
            if (sp_Thread_current() != sp_Thread_main()) sp_raise_cls("ThreadError", "a block of the VM runs on the VM's thread only");
          #endif
            mrb_state *mrb = sx_mrb;
            sx_call c;
            memset(&c, 0, sizeof c);
            c.mrb = mrb;
            sp_RbVal keep = sx_b("ary_new", 0, NULL);
            SP_GC_ROOT_RBVAL(keep);
            c.keep = &keep;
            int ai = mrb_gc_arena_save(mrb);
            mrb_value argv[SX_MAXARGS];
            for (sp_int i = 0; i < n; i++) argv[i] = sx_out(&c, sp_proc_arg((int)i));
            if (c.err) {
              mrb_gc_arena_restore(mrb, ai);
              sp_raise_cls("TypeError", c.err);
            }
            sx_yielded y = { mrb_ary_ref(mrb, sx_reg, b->slot), (mrb_int)n, argv };
            mrb_bool failed = 0;
            #{dyn ? 'sp_flush_std_streams();' : ''}
            sp_native_enter();
            mrb_value r = mrb_protect_error(mrb, sx_yield_run, &y, &failed);
            sp_native_leave();
            if (failed) {
              const char *text = "break from proc-closure", *tag;
              mrb_int len = (mrb_int)strlen(text);
              if (mrb_exception_p(r)) {
                struct RClass *k = mrb_obj_class(mrb, r);
                tag = sx_tag_for(mrb, sx_known(mrb, k), k, 0);
                mrb_value s = sx_message(mrb, r);
                text = RSTRING_PTR(s);
                len = RSTRING_LEN(s);
              } else {
                tag = sx_tag_for(mrb, "Exception", NULL, 1);
              }
              sp_RbVal cross = sx_b("cross", 0, NULL);
              const char *sm = sp_str_from_bytes(text, (sp_int)len);
              SP_GC_ROOT(sm);
              sp_RbVal xv = sp_box_nullable_obj((void *)sp_exc_new(tag, sp_exc_msg_given(sm)), SP_BUILTIN_EXCEPTION);
              SP_GC_ROOT_RBVAL(xv);
              sx_record(mrb, xv, r, !(cross.tag == SP_TAG_NIL || (cross.tag == SP_TAG_BOOL && !cross.v.b)), b);
              mrb_gc_arena_restore(mrb, ai);
              sp_raise_poly(xv);
            }
            sp_RbVal out = sx_in(&c, r);
            SP_GC_ROOT_RBVAL(out);
            mrb_gc_arena_restore(mrb, ai);
            if (c.err) sp_raise_cls("TypeError", c.err);
            sp_proc_ret_set(out);
          }
          static sp_RbVal sx_block(mrb_state *mrb, mrb_value blk, sx_call *c) {
            sx_blk *b = (sx_blk *)sp_gc_alloc(sizeof(sx_blk), sx_blk_fin, sx_blk_scan);
            SP_GC_ROOT(b);
            c->bk = b;
            b->slot = sx_hold(mrb, blk);
            b->proc = sp_proc_new((void *)sx_yield, b, sx_cap_scan);
            return sp_box_proc(b->proc);
          }
          typedef struct { void (*body)(void *); void *ctx; } sx_hop;
          static void sx_hop_job(void *cap, sp_int argc, sp_int *args) {
            sx_hop *h = (sx_hop *)cap;
            (void)argc;
            (void)args;
            h->body(h->ctx);
            sp_proc_ret_set(sp_box_nil());
          }
          static void sx_hop_body(void *p) {
            sp_RbVal job = sp_box_proc(sp_proc_new((void *)sx_hop_job, p, NULL));
            SP_GC_ROOT_RBVAL(job);
            sx_b("call", 1, &job);
          }
          static int sx_run(mrb_state *mrb, void (*body)(void *), void *ctx, const char **cls, const char **msg) {
            sx_bury(mrb);
            int d = sp_native_callback_enter();
            int raised = #{try}(body, ctx, cls, msg);
            sp_native_callback_leave(d);
            #{dyn ? 'sp_flush_std_streams();' : ''}
            return raised;
          }
          int sx_proxy_try(void (*body)(void *), void *ctx, const char **cls, const char **msg) {
          #ifdef SX_MAIL
            if (sx_ready) {
              sx_hop h = { body, ctx };
              return sx_run(sx_mrb, sx_hop_body, &h, cls, msg);
            }
          #endif
            return #{try}(body, ctx, cls, msg);
          }
          static void sx_job(void *cap, sp_int argc, sp_int *args) {
            sx_call *c = (sx_call *)cap;
            sp_RbVal out = sp_box_nil();
            SP_GC_ROOT_RBVAL(out);
            (void)argc;
            (void)args;
          #ifdef SX_MAIL
            if (c->bk) ((sx_blk *)c->bk)->home = (void *)sp_Thread_current();
          #endif
            if (!sp_ext_send_kw(c->recv, c->name, (int)c->argc, c->args, c->kwv, c->blkv, &out)) c->nomethod = 1;
            sp_proc_ret_set(out);
          }

          static void sx_body(void *p) {
            sx_call *c = (sx_call *)p;
            mrb_state *mrb = c->mrb;
            sp_RbVal keep = sx_b("ary_new", 0, NULL);
            SP_GC_ROOT_RBVAL(keep);
            c->keep = &keep;
            sp_RbVal recv = sx_in(c, c->self);
            SP_GC_ROOT_RBVAL(recv);
            sp_RbVal args[SX_MAXARGS];
            for (mrb_int i = 0; i < c->argc && !c->err; i++) {
              args[i] = sx_in(c, c->argv[i]);
              sx_keep(keep, args[i]);
            }
            sp_RbVal kw = sp_box_nil();
            SP_GC_ROOT_RBVAL(kw);
            if (mrb_hash_p(c->kw) && mrb_hash_size(mrb, c->kw) > 0) kw = sx_in(c, c->kw);
            sp_RbVal blk = sp_box_nil();
            SP_GC_ROOT_RBVAL(blk);
            if (c->err) return;
            if (!mrb_nil_p(c->blk)) blk = sx_block(mrb, c->blk, c);
            sp_RbVal out = sp_box_nil();
            SP_GC_ROOT_RBVAL(out);
          #ifdef SX_MAIL
            c->recv = recv;
            c->args = args;
            c->kwv = kw;
            c->blkv = blk;
            sp_RbVal job = sp_box_proc(sp_proc_new((void *)sx_job, c, NULL));
            SP_GC_ROOT_RBVAL(job);
            out = sx_b("call", 1, &job);
            if (c->nomethod) return;
          #else
            #{dyn ? DYN_SEND : STATIC_SEND}
          #endif
            for (mrb_int i = 0; i < c->argc; i++) {
              mrb_value s = c->argv[i];
              if (!mrb_string_p(s) || mrb_frozen_p(mrb_basic_ptr(s))) continue;
              const char *b = sp_poly_to_s(args[i]);
              mrb_int len = (mrb_int)sp_str_byte_len(b);
              if (len == RSTRING_LEN(s) && !memcmp(b, RSTRING_PTR(s), (size_t)len)) continue;
              mrb_str_resize(mrb, s, len);
              memcpy(RSTRING_PTR(s), b, (size_t)len);
            }
            c->ret = sx_out(c, out);
          }

          static struct RClass *sx_error(mrb_state *mrb, const char *cls) {
            for (int i = 0; i < SX_N; i++) if (sx_kind[i] == 'e' && !strcmp(sx_path[i], cls)) return sx_vm[i];
            struct RClass *k = mrb->object_class;
            char part[128];
            for (const char *p = cls; *p;) {
              const char *q = strstr(p, "::");
              size_t len = q ? (size_t)(q - p) : strlen(p);
              if (!len || len >= sizeof part) return E_RUNTIME_ERROR;
              memcpy(part, p, len);
              part[len] = 0;
              mrb_sym s = mrb_intern_cstr(mrb, part);
              if (!mrb_const_defined(mrb, mrb_obj_value(k), s)) return E_RUNTIME_ERROR;
              mrb_value v = mrb_const_get(mrb, mrb_obj_value(k), s);
              if (!mrb_class_p(v) && !mrb_module_p(v)) return E_RUNTIME_ERROR;
              k = mrb_class_ptr(v);
              p = q ? q + 2 : p + len;
            }
            return sx_exception_class_p(mrb, k) ? k : E_RUNTIME_ERROR;
          }
          static mrb_value sx_exception(mrb_state *mrb, const char *cls, const char *msg, void *obj) {
            mrb_value exc = sx_recorded(mrb, obj);
            if (!mrb_nil_p(exc)) return exc;
            sx_tag *t = sx_tag_of(cls);
            struct RClass *k = !t ? sx_error(mrb, cls ? cls : "") : t->brk ? mrb_class_get(mrb, "LocalJumpError") : mrb_class_ptr(mrb_ary_ref(mrb, sx_reg, t->slot));
            return mrb_exc_new_str(mrb, k, mrb_str_new_cstr(mrb, msg ? msg : ""));
          }
          mrb_value sx_proxy_exception(mrb_state *mrb, const char *cls, const char *msg, void *obj) {
            return sx_exception(mrb, cls, msg, obj);
          }
          static mrb_value sx_call_run(mrb_state *mrb, sx_call *c, void (*body)(void *)) {
            const char *cls = 0, *msg = 0;
            int raised = sx_run(mrb, body, c, &cls, &msg);
            if (raised) {
              void *obj = sp_exc_obj[sp_exc_top];
              size_t ml = msg ? strlen(msg) : 0;
              char *text = (char *)malloc(ml + 1);
              memcpy(text, msg ? msg : "", ml);
              text[ml] = 0;
              mrb_value exc = sx_exception(mrb, cls, text, obj);
              free(text);
              mrb_exc_raise(mrb, exc);
            }
            if (c->nomethod) mrb_raisef(mrb, E_NOMETHOD_ERROR, "undefined method '%n'", c->mid);
            if (c->err) mrb_raise(mrb, E_TYPE_ERROR, c->err);
            return c->ret;
          }
          static void sx_name(mrb_state *mrb, sx_call *c, char *buf, size_t cap) {
            mrb_int nlen;
            const char *nm = mrb_sym_name_len(mrb, c->mid, &nlen);
            c->name = nm;
            if (nlen < (mrb_int)cap) {
              memcpy(buf, nm, (size_t)nlen);
              buf[nlen] = 0;
              c->name = buf;
            }
          }
          static mrb_value sx_send_call(mrb_state *mrb, sx_call *c) {
            if (c->argc > SX_MAXARGS) mrb_raise(mrb, E_ARGUMENT_ERROR, "too many arguments");
            char name[256];
            sx_name(mrb, c, name, sizeof name);
            return sx_call_run(mrb, c, sx_body);
          }
          static mrb_value sx_send(mrb_state *mrb, mrb_value self) {
            sx_call c;
            memset(&c, 0, sizeof c);
            c.mrb = mrb;
            c.self = self;
            c.mid = mrb_get_mid(mrb);
            c.kw = c.blk = c.ret = mrb_nil_value();
            mrb_kwargs kwargs = { 0, 0, NULL, NULL, &c.kw };
            mrb_get_args(mrb, "*:&", &c.argv, &c.argc, &kwargs, &c.blk);
            return sx_send_call(mrb, &c);
          }
          #{dyn ? DYN_MISSING : ''}

          struct RClass *sx_proxy_class(int i) { return sx_vm[i]; }

          void sx_proxy_init(mrb_state *mrb) {
            const char *cls = 0, *msg = 0;
            sx_mrb = mrb;
            sx_reg = mrb_ary_new(mrb);
            mrb_gc_register(mrb, sx_reg);
            int d = sp_native_callback_enter();
            int raised = #{try}(sx_setup, NULL, &cls, &msg);
            sp_native_callback_leave(d);
            if (raised) mrb_raise(mrb, E_RUNTIME_ERROR, msg ? msg : "");
            for (int i = 0; i < SX_N; i++) {
              struct RClass *outer = sx_outer[i] >= 0 ? sx_vm[sx_outer[i]] : mrb->object_class;
              if (sx_kind[i] == 'm') {
                sx_vm[i] = mrb_define_module_under(mrb, outer, sx_leaf[i]);
              } else {
                struct RClass *super = mrb->object_class;
                if (sx_super[i] >= 0) super = sx_vm[sx_super[i]];
                else if (sx_kind[i] == 'e') super = sx_super_name[i] && mrb_class_defined(mrb, sx_super_name[i]) ? mrb_class_get(mrb, sx_super_name[i]) : E_STANDARD_ERROR;
                sx_vm[i] = mrb_define_class_under(mrb, outer, sx_leaf[i], super);
                if (sx_kind[i] == 'c') MRB_SET_INSTANCE_TT(sx_vm[i], MRB_TT_CDATA);
              }
              if (sx_export[i] < 0) continue;
              #{dyn ? DYN_DEFINE : STATIC_DEFINE}
            }
          }
        C
      end
    end

    # proxy.c's VM half for mruby/c (PICORB_VM_MRUBYC). A call with a block raises
    # NotImplementedError: mruby/c runs no block from C.
    module Mrubyc
      module_function

      MRBC_STATIC_SEND = <<~C.freeze
        if (!sp_ext_send_kw(recv, name, c->argc, args, kw, sp_box_nil(), &out)) {
          c->nomethod = 1;
          return;
        }
      C

      MRBC_DYN_SEND = <<~C.freeze
        sp_RbVal list = sx_b("ary_new", 0, NULL);
        SP_GC_ROOT_RBVAL(list);
        for (int i = 0; i < c->argc; i++) {
          sp_RbVal x[2] = { list, args[i] };
          sx_b("ary_push", 2, x);
        }
        sp_RbVal nm = sp_box_str_new(sp_str_from_bytes(name, (sp_int)strlen(name)));
        sx_keep(keep, nm);
        sp_RbVal x[5] = { recv, nm, list, kw, sp_box_nil() };
        out = sx_b("dispatch", 5, x);
      C

      MRBC_STATIC_DEFINE = <<~C.freeze
        for (const sp_ext_method *m = sp_ext_methods(sx_cls_id[i]); m && m->name; m++) mrbc_define_method(vm, sx_vm[i], m->name, sx_send);
      C

      MRBC_DYN_DEFINE = <<~C.freeze
        for (const char *const *m = sx_inst[i]; *m; m++) mrbc_define_method(vm, sx_vm[i], *m, sx_send);
        for (const char *const *m = sx_sing[i]; *m; m++) mrbc_define_method(vm, sx_vm[i], *m, sx_send);
        if (sx_kind[i] == 'c') mrbc_define_method(vm, sx_vm[i], "new", sx_send);
        mrbc_define_method(vm, sx_vm[i], "method_missing", sx_missing);
      C

      DYN_OUT = <<~C.freeze
        case SP_TAG_CLASS:
        case SP_TAG_OBJ: {
          sp_int kind = sx_b("kind_obj", 1, &v).v.i;
          if (kind >= 4) {
            int i = sx_of_export((int)((kind - 4) >> 1));
            if (i < 0) break;
            if ((kind - 4) & 1) {
              r.tt = sx_kind[i] == 'm' ? MRBC_TT_MODULE : MRBC_TT_CLASS;
              r.cls = sx_vm[i];
              return r;
            }
            r = mrbc_instance_new(vm, sx_vm[i], sizeof(sp_int));
            *(sp_int *)r.instance->data = sx_b("keep", 1, &v).v.i;
            return r;
          }
      C

      STATIC_OUT = <<~C.freeze
        case SP_TAG_CLASS: {
          int i = sx_of_id(v.cls_id);
          if (i < 0) break;
          r.tt = sx_kind[i] == 'm' ? MRBC_TT_MODULE : MRBC_TT_CLASS;
          r.cls = sx_vm[i];
          return r;
        }
        case SP_TAG_OBJ: {
          if (v.cls_id >= 0) {
            int i = sx_of_id(v.cls_id);
            if (i < 0) break;
            r = mrbc_instance_new(vm, sx_vm[i], sizeof(sp_int));
            *(sp_int *)r.instance->data = sx_b("keep", 1, &v).v.i;
            return r;
          }
          sp_int kind = sx_b("kind", 1, &v).v.i;
      C

      DYN_KLASS = 'if (i >= 0 && sx_export[i] >= 0) { sp_RbVal e = sp_box_int(sx_export[i]); return sx_b("klass", 1, &e); }'

      #: (untyped, ?members: Hash[String, Array[Array[String]]]?) -> String
      def render(lib, members: nil)
        n = lib.name
        dyn = !members.nil?
        try = dyn ? "fx_kernel_init_try" : "#{n}_spinel_try"
        <<~C
          #include <mrubyc.h>

          static mrbc_class *sx_vm[SX_N];

          static void sx_free(mrbc_value *v) {
            const char *cls, *msg;
            sp_int id = *(sp_int *)v->instance->data;
            if (!id) return;
            int d = sp_native_callback_enter();
            #{try}(sx_drop, &id, &cls, &msg);
            sp_native_callback_leave(d);
          }

          typedef struct {
            mrbc_vm *vm;
            mrbc_value *v;
            int argc;
            mrbc_value ret;
            int first;
            const char *err;
            int nomethod;
            sp_RbVal *keep;
          } sx_call;

          static int sx_of_vm(const mrbc_class *c) {
            for (int i = 0; i < SX_N; i++) if (sx_vm[i] == c) return i;
            return -1;
          }
          static sp_RbVal sx_in(sx_call *c, mrbc_value *v);
          static void sx_in_push(sx_call *c, sp_RbVal a, mrbc_value *v) {
            SP_GC_ROOT_RBVAL(a);
            sp_RbVal e = sx_in(c, v);
            SP_GC_ROOT_RBVAL(e);
            sp_RbVal x[2] = { a, e };
            sx_b("ary_push", 2, x);
          }
          static void sx_in_pair(sx_call *c, sp_RbVal h, mrbc_value *k, mrbc_value *v) {
            SP_GC_ROOT_RBVAL(h);
            sp_RbVal sk = sx_in(c, k);
            SP_GC_ROOT_RBVAL(sk);
            sp_RbVal sv = sx_in(c, v);
            SP_GC_ROOT_RBVAL(sv);
            sp_RbVal x[3] = { h, sk, sv };
            sx_b("hash_set", 3, x);
          }
          static sp_RbVal sx_in(sx_call *c, mrbc_value *v) {
            sp_RbVal r = sp_box_nil();
            SP_GC_ROOT_RBVAL(r);
            switch (v->tt) {
            case MRBC_TT_NIL: return sp_box_nil();
            case MRBC_TT_FALSE: return sp_box_bool(0);
            case MRBC_TT_TRUE: return sp_box_bool(1);
            case MRBC_TT_INTEGER:
              if ((mrbc_int_t)(sp_int)v->i == v->i) return sp_box_int((sp_int)v->i);
              c->err = "Integer out of range";
              return r;
            case MRBC_TT_FLOAT: return sp_box_float((sp_float)v->d);
            case MRBC_TT_SYMBOL: return sp_box_sym(sp_sym_intern(mrbc_symbol_cstr(v)));
            case MRBC_TT_STRING:
              r = sp_box_str_new(sp_str_from_bytes((const char *)v->string->data, (sp_int)v->string->size));
              sx_keep(*c->keep, r);
              return r;
            case MRBC_TT_ARRAY:
              r = sx_b("ary_new", 0, NULL);
              sx_keep(*c->keep, r);
              for (int i = 0; i < mrbc_array_size(v) && !c->err; i++) sx_in_push(c, r, &v->array->data[i]);
              return r;
            case MRBC_TT_HASH:
              r = sx_b("hash_new", 0, NULL);
              sx_keep(*c->keep, r);
              for (int i = 0; i < mrbc_hash_size(v) && !c->err; i++) sx_in_pair(c, r, &v->hash->data[2 * i], &v->hash->data[2 * i + 1]);
              return r;
            case MRBC_TT_OBJECT: {
              int i = sx_of_vm(v->instance->cls);
              if (i >= 0 && sx_kind[i] == 'c') {
                sp_RbVal id = sp_box_int(*(sp_int *)v->instance->data);
                return sx_b("get", 1, &id);
              }
              break;
            }
            case MRBC_TT_CLASS:
            case MRBC_TT_MODULE: {
              int i = sx_of_vm(v->cls);
              #{dyn ? DYN_KLASS : 'if (i >= 0 && sx_export[i] >= 0) return sp_box_class((sp_Class){ sx_cls_id[i], 0 });'}
              break;
            }
            default: break;
            }
            c->err = "an argument of a class that spinel-mrbgem does not carry";
            return r;
          }
          static mrbc_value sx_out(sx_call *c, sp_RbVal v);
          static mrbc_value sx_out_at(sx_call *c, sp_RbVal a, sp_int i) {
            SP_GC_ROOT_RBVAL(a);
            sp_RbVal e = sx_at(a, i);
            SP_GC_ROOT_RBVAL(e);
            return sx_out(c, e);
          }
          static void sx_out_pair(sx_call *c, mrbc_value *h, sp_RbVal sh, sp_RbVal keys, sp_int i) {
            SP_GC_ROOT_RBVAL(sh);
            SP_GC_ROOT_RBVAL(keys);
            sp_RbVal k = sx_at(keys, i);
            SP_GC_ROOT_RBVAL(k);
            sp_RbVal x[2] = { sh, k };
            sp_RbVal val = sx_b("hash_get", 2, x);
            SP_GC_ROOT_RBVAL(val);
            mrbc_value vk = sx_out(c, k);
            mrbc_value vv = sx_out(c, val);
            mrbc_hash_set(h, &vk, &vv);
          }
          static mrbc_value sx_out(sx_call *c, sp_RbVal v) {
            mrbc_vm *vm = c->vm;
            mrbc_value r = mrbc_nil_value();
            SP_GC_ROOT_RBVAL(v);
            switch (v.tag) {
            case SP_TAG_NIL: return r;
            case SP_TAG_BOOL: return v.v.b ? mrbc_true_value() : mrbc_false_value();
            case SP_TAG_INT:
              if ((sp_int)(mrbc_int_t)v.v.i == v.v.i) return mrbc_integer_value((mrbc_int_t)v.v.i);
              c->err = "Integer out of range";
              return r;
            case SP_TAG_FLT: return mrbc_float_value(vm, (mrbc_float_t)v.v.f);
            case SP_TAG_SYM: return mrbc_symbol_value(mrbc_str_to_symid(sp_poly_to_s(v)));
            #{dyn ? DYN_OUT : STATIC_OUT}
              if (kind == 3) {
                const char *s = sp_poly_to_s(v);
                return mrbc_string_new(vm, s, (int)sp_str_byte_len(s));
              }
              if (kind == 1) {
                sp_int len = sx_b("ary_len", 1, &v).v.i;
                r = mrbc_array_new(vm, (int)len);
                for (sp_int i = 0; i < len && !c->err; i++) {
                  mrbc_value e = sx_out_at(c, v, i);
                  mrbc_array_push(&r, &e);
                }
                return r;
              }
              if (kind == 2) {
                sp_RbVal keys = sx_b("hash_keys", 1, &v);
                SP_GC_ROOT_RBVAL(keys);
                sp_int len = sx_b("ary_len", 1, &keys).v.i;
                r = mrbc_hash_new(vm, (int)len);
                for (sp_int i = 0; i < len && !c->err; i++) sx_out_pair(c, &r, v, keys, i);
                return r;
              }
              break;
            }
            default: break;
            }
            c->err = "a value of a class that spinel-mrbgem does not carry";
            return r;
          }

          static void sx_body(void *p) {
            sx_call *c = (sx_call *)p;
            sp_RbVal keep = sx_b("ary_new", 0, NULL);
            SP_GC_ROOT_RBVAL(keep);
            c->keep = &keep;
            sp_RbVal recv = sx_in(c, &c->v[0]);
            const char *name = c->first ? mrbc_symid_to_str((mrbc_sym)c->v[1].i) : mrbc_get_callee_name(c->vm);
            SP_GC_ROOT_RBVAL(recv);
            sp_RbVal args[SX_MAXARGS];
            for (int i = 0; i < c->argc && !c->err; i++) {
              args[i] = sx_in(c, &c->v[c->first + i + 1]);
              sx_keep(keep, args[i]);
            }
            sp_RbVal kw = sp_box_nil();
            SP_GC_ROOT_RBVAL(kw);
            if (c->v[c->first + c->argc + 1].tt == MRBC_TT_HASH) kw = sx_in(c, &c->v[c->first + c->argc + 1]);
            if (c->err) return;
            sp_RbVal out = sp_box_nil();
            SP_GC_ROOT_RBVAL(out);
            #{dyn ? MRBC_DYN_SEND : MRBC_STATIC_SEND}
            for (int i = 0; i < c->argc; i++) {
              mrbc_value *s = &c->v[c->first + i + 1];
              if (s->tt != MRBC_TT_STRING) continue;
              const char *b = sp_poly_to_s(args[i]);
              int len = (int)sp_str_byte_len(b);
              if (len == (int)s->string->size && !memcmp(b, s->string->data, (size_t)len)) continue;
              mrbc_string_clear(s);
              mrbc_string_append_cbuf(s, b, len);
            }
            c->ret = sx_out(c, out);
          }

          static mrbc_class *sx_error(const char *cls) {
            for (int i = 0; i < SX_N; i++) if (sx_kind[i] == 'e' && !strcmp(sx_path[i], cls)) return sx_vm[i];
            mrbc_class *k = cls[0] && !strchr(cls, ':') ? mrbc_get_class_by_name(cls) : 0;
            return k ? k : MRBC_CLASS(RuntimeError);
          }
          static void sx_send_at(mrbc_vm *vm, mrbc_value v[], int argc, int first) {
            int kw = v[first + argc + 1].tt == MRBC_TT_HASH;
            if (v[first + argc + 1 + kw].tt == MRBC_TT_PROC) {
              mrbc_raise(vm, MRBC_CLASS(NotImplementedError), "spinel-mrbgem passes no block on mruby/c");
              return;
            }
            if (argc > SX_MAXARGS) {
              mrbc_raise(vm, MRBC_CLASS(ArgumentError), "too many arguments");
              return;
            }
            sx_call c;
            memset(&c, 0, sizeof c);
            c.vm = vm;
            c.v = v;
            c.argc = argc;
            c.first = first;
            c.ret = mrbc_nil_value();
            const char *cls = 0, *msg = 0;
            char text[128];
            int d = sp_native_callback_enter();
            int raised = #{try}(sx_body, &c, &cls, &msg);
            sp_native_callback_leave(d);
            #{dyn ? 'sp_flush_std_streams();' : ''}
            if (!strcmp(mrbc_get_callee_name(vm), "new")) for (int i = 1; i <= argc + kw; i++) mrbc_decref_empty(&v[i]);
            if (raised) {
              strncpy(text, msg ? msg : "", sizeof text - 1);
              text[sizeof text - 1] = 0;
              mrbc_raise(vm, sx_error(cls ? cls : ""), text);
              return;
            }
            if (c.nomethod) { mrbc_raise(vm, MRBC_CLASS(NoMethodError), "undefined method"); return; }
            if (c.err) { mrbc_raise(vm, MRBC_CLASS(TypeError), c.err); return; }
            SET_RETURN(c.ret);
          }
          static void sx_send(mrbc_vm *vm, mrbc_value v[], int argc) { sx_send_at(vm, v, argc, 0); }
          #{dyn ? 'static void sx_missing(mrbc_vm *vm, mrbc_value v[], int argc) { sx_send_at(vm, v, argc - 1, 1); }' : ''}

          mrbc_class *sx_proxy_class(int i) { return sx_vm[i]; }

          int sx_proxy_try(void (*body)(void *), void *ctx, const char **cls, const char **msg) {
            return #{try}(body, ctx, cls, msg);
          }

          void sx_proxy_init(mrbc_vm *vm) {
            const char *cls = 0, *msg = 0;
            int d = sp_native_callback_enter();
            int raised = #{try}(sx_setup, NULL, &cls, &msg);
            sp_native_callback_leave(d);
            if (raised) { mrbc_raise(vm, MRBC_CLASS(RuntimeError), "spinel-mrbgem could not set up its classes"); return; }
            for (int i = 0; i < SX_N; i++) {
              mrbc_class *outer = sx_outer[i] >= 0 ? sx_vm[sx_outer[i]] : 0;
              if (sx_kind[i] == 'm') {
                sx_vm[i] = outer ? mrbc_define_module_under(vm, outer, sx_leaf[i]) : mrbc_define_module(vm, sx_leaf[i]);
              } else {
                mrbc_class *super = 0;
                if (sx_super[i] >= 0) super = sx_vm[sx_super[i]];
                else if (sx_kind[i] == 'e') super = sx_super_name[i] && mrbc_get_class_by_name(sx_super_name[i]) ? mrbc_get_class_by_name(sx_super_name[i]) : MRBC_CLASS(StandardError);
                sx_vm[i] = outer ? mrbc_define_class_under(vm, outer, sx_leaf[i], super) : mrbc_define_class(vm, sx_leaf[i], super);
                if (sx_kind[i] == 'c') mrbc_define_destructor(sx_vm[i], sx_free);
              }
              if (sx_export[i] < 0) continue;
              #{dyn ? MRBC_DYN_DEFINE : MRBC_STATIC_DEFINE}
            }
          }
        C
      end
    end
  end
end
