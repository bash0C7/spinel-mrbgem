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

    # The bridge class's Ruby source for +classes+.
    #: (Array[Klass]) -> String
    def bridge(classes)
      list = classes.reject { _1.kind == "exception" }.map(&:path).join(", ")
      <<~RUBY
        class #{BRIDGE}
          @objs = {}
          @next = 0

          #: () -> singleton(#{BRIDGE})
          def self.it = #{BRIDGE}

          def self.classes = [#{list}]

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
        end
      RUBY
    end

    # proxy.c for +lib+: `sx_proxy_init`, which the binding's init calls first, and
    # `sx_proxy_class(i)`, the VM class of the i-th of +lib.classes+.
    #: (Library) -> String
    def render(lib)
      <<~C
        #include <string.h>
        #include "#{lib.name}_spinel.h"
        #{tables(lib.classes)}
        static sp_RbVal sx_bridge;
        static int sx_cls_id[SX_N];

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
        }
        static void sx_drop(void *p) {
          sp_RbVal id = sp_box_int(*(sp_int *)p);
          sx_b("drop", 1, &id);
        }
        #if defined(PICORB_VM_MRUBYC)
        #{Mrubyc.render(lib)}
        #else
        #{Mruby.render(lib)}
        #endif
      C
    end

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

      #: (Library) -> String
      def render(lib)
        n = lib.name
        <<~C
          #include <mruby.h>
          #include <mruby/array.h>
          #include <mruby/class.h>
          #include <mruby/data.h>
          #include <mruby/error.h>
          #include <mruby/hash.h>
          #include <mruby/string.h>

          static struct RClass *sx_vm[SX_N];

          static void sx_free(mrb_state *mrb, void *p) {
            const char *cls, *msg;
            sp_int id = (sp_int)(intptr_t)p;
            (void)mrb;
            if (id) #{n}_spinel_try(sx_drop, &id, &cls, &msg);
          }
          static const mrb_data_type sx_type = { "spinel_mrbgem", sx_free };

          typedef struct {
            mrb_state *mrb;
            mrb_value self, kw, blk, ret, exc;
            const mrb_value *argv;
            mrb_int argc;
            mrb_sym mid;
            const char *err;
            int nomethod;
            sp_RbVal *keep;
          } sx_call;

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
              if (i >= 0 && sx_export[i] >= 0) return sp_box_class((sp_Class){ sx_cls_id[i], 0 });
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

          typedef struct { mrb_value blk; mrb_int argc; mrb_value *argv; } sx_yielded;
          static mrb_value sx_yield_run(mrb_state *mrb, void *p) {
            sx_yielded *y = (sx_yielded *)p;
            return mrb_yield_argv(mrb, y->blk, y->argc, y->argv);
          }
          static void sx_yield(void *cap, sp_int argc, sp_int *args) {
            sx_call *c = (sx_call *)cap;
            mrb_value argv[SX_MAXARGS];
            mrb_int n = argc < SX_MAXARGS ? (mrb_int)argc : SX_MAXARGS;
            (void)args;
            for (mrb_int i = 0; i < n; i++) argv[i] = sx_out(c, sp_proc_arg((int)i));
            if (c->err) sp_raise_cls("TypeError", c->err);
            sx_yielded y = { c->blk, n, argv };
            mrb_bool failed = 0;
            mrb_value r = mrb_protect_error(c->mrb, sx_yield_run, &y, &failed);
            if (failed) {
              c->exc = r;
              sp_raise_cls("RuntimeError", "the block raised");
            }
            sp_RbVal out = sx_in(c, r);
            if (c->err) sp_raise_cls("TypeError", c->err);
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
            if (!mrb_nil_p(c->blk)) blk = sp_box_proc(sp_proc_new(sx_yield, c, NULL));
            if (c->err) return;
            sp_RbVal out = sp_box_nil();
            SP_GC_ROOT_RBVAL(out);
            if (!sp_ext_send_kw(recv, mrb_sym_name(mrb, c->mid), (int)c->argc, args, kw, blk, &out)) {
              c->nomethod = 1;
              return;
            }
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
            if (cls[0] && !strchr(cls, ':') && mrb_class_defined(mrb, cls)) return mrb_class_get(mrb, cls);
            return E_RUNTIME_ERROR;
          }
          static mrb_value sx_send(mrb_state *mrb, mrb_value self) {
            sx_call c;
            memset(&c, 0, sizeof c);
            c.mrb = mrb;
            c.self = self;
            c.mid = mrb_get_mid(mrb);
            c.kw = c.blk = c.ret = c.exc = mrb_nil_value();
            mrb_kwargs kwargs = { 0, 0, NULL, NULL, &c.kw };
            mrb_get_args(mrb, "*:&", &c.argv, &c.argc, &kwargs, &c.blk);
            if (c.argc > SX_MAXARGS) mrb_raise(mrb, E_ARGUMENT_ERROR, "too many arguments");
            const char *cls = 0, *msg = 0;
            if (#{n}_spinel_try(sx_body, &c, &cls, &msg)) {
              if (!mrb_nil_p(c.exc)) mrb_exc_raise(mrb, c.exc);
              mrb_raise(mrb, sx_error(mrb, cls ? cls : ""), msg ? msg : "");
            }
            if (c.nomethod) mrb_raisef(mrb, E_NOMETHOD_ERROR, "undefined method '%n'", c.mid);
            if (c.err) mrb_raise(mrb, E_TYPE_ERROR, c.err);
            return c.ret;
          }

          struct RClass *sx_proxy_class(int i) { return sx_vm[i]; }

          void sx_proxy_init(mrb_state *mrb) {
            const char *cls = 0, *msg = 0;
            if (#{n}_spinel_try(sx_setup, NULL, &cls, &msg)) mrb_raise(mrb, E_RUNTIME_ERROR, msg ? msg : "");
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
              for (const sp_ext_method *m = sp_ext_methods(sx_cls_id[i]); m && m->name; m++) {
                if (m->singleton) mrb_define_class_method(mrb, sx_vm[i], m->name, sx_send, MRB_ARGS_ANY());
                else mrb_define_method(mrb, sx_vm[i], m->name, sx_send, MRB_ARGS_ANY());
              }
            }
          }
        C
      end
    end

    # proxy.c's VM half for mruby/c (PICORB_VM_MRUBYC). A call with a block raises
    # NotImplementedError: mruby/c runs no block from C.
    module Mrubyc
      module_function

      #: (Library) -> String
      def render(lib)
        n = lib.name
        <<~C
          #include <mrubyc.h>

          static mrbc_class *sx_vm[SX_N];

          static void sx_free(mrbc_value *v) {
            const char *cls, *msg;
            sp_int id = *(sp_int *)v->instance->data;
            if (id) #{n}_spinel_try(sx_drop, &id, &cls, &msg);
          }

          typedef struct {
            mrbc_vm *vm;
            mrbc_value *v;
            int argc;
            mrbc_value ret;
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
              if (i >= 0 && sx_export[i] >= 0) return sp_box_class((sp_Class){ sx_cls_id[i], 0 });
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
            SP_GC_ROOT_RBVAL(recv);
            sp_RbVal args[SX_MAXARGS];
            for (int i = 0; i < c->argc && !c->err; i++) {
              args[i] = sx_in(c, &c->v[i + 1]);
              sx_keep(keep, args[i]);
            }
            sp_RbVal kw = sp_box_nil();
            SP_GC_ROOT_RBVAL(kw);
            if (c->v[c->argc + 1].tt == MRBC_TT_HASH) kw = sx_in(c, &c->v[c->argc + 1]);
            if (c->err) return;
            sp_RbVal out = sp_box_nil();
            SP_GC_ROOT_RBVAL(out);
            if (!sp_ext_send_kw(recv, mrbc_get_callee_name(c->vm), c->argc, args, kw, sp_box_nil(), &out)) {
              c->nomethod = 1;
              return;
            }
            for (int i = 0; i < c->argc; i++) {
              mrbc_value *s = &c->v[i + 1];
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
          static void sx_send(mrbc_vm *vm, mrbc_value v[], int argc) {
            int kw = v[argc + 1].tt == MRBC_TT_HASH;
            if (v[argc + 1 + kw].tt == MRBC_TT_PROC) {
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
            c.ret = mrbc_nil_value();
            const char *cls = 0, *msg = 0;
            char text[128];
            int raised = #{n}_spinel_try(sx_body, &c, &cls, &msg);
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

          mrbc_class *sx_proxy_class(int i) { return sx_vm[i]; }

          void sx_proxy_init(mrbc_vm *vm) {
            const char *cls = 0, *msg = 0;
            if (#{n}_spinel_try(sx_setup, NULL, &cls, &msg)) { mrbc_raise(vm, MRBC_CLASS(RuntimeError), "spinel-mrbgem could not set up its classes"); return; }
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
              for (const sp_ext_method *m = sp_ext_methods(sx_cls_id[i]); m && m->name; m++) mrbc_define_method(vm, sx_vm[i], m->name, sx_send);
            }
          }
        C
      end
    end
  end
end
