module SpinelMrbgem
  # Renders binding.c: a Library's entries as module methods of the VM the PicoRuby build selects,
  # mruby/c under PICORB_VM_MRUBYC and mruby otherwise. It reaches the kernel through the plain C
  # contract alone (Glue.header).
  module Binding
    module_function

    #: (Library) -> String
    def render(lib)
      <<~C
        #include <stdbool.h>
        #include <string.h>
        #include "spinel_mrbgem/#{lib.name}.h"
        #if defined(PICORB_VM_MRUBYC)
        #{Mrubyc.render(lib)}
        #else
        #{Mruby.render(lib)}
        #endif
      C
    end

    # The C that gives the i-th entry module of +lib+ to +var+: the proxy's class when +lib.classes+
    # holds the module, else +define+ of its name.
    #: (Library, String, Integer, String, String) -> String
    def mod(lib, mod, i, define, type)
      at = lib.classes.index { _1.path == mod }
      at ? "  #{type} *m#{i} = sx_proxy_class(#{at});\n" : "  #{type} *m#{i} = #{define.sub('%s', mod)};\n"
    end

    # The arguments of the plain C entry, from locals named after Glue.params.
    #: (Entry) -> String
    def call_args(e)
      args, ret = Glue.types(e)
      list = args.each_with_index.map { |t, i| t.kind == :str ? "s#{i}, n#{i}" : "a#{i}" }
      list << (ret.kind == :str ? "&r, &rn" : "&r") unless ret.kind == :void
      list.join(", ")
    end

    # The full mruby VM (PICORB_VM_MRUBY).
    module Mruby
      module_function

      GET = { float: ["f", "mrb_float"], bool: ["b", "mrb_bool"] }.freeze

      # binding.c's mruby half. With +lib.classes+, a raise reaches the VM through proxy.c, which gives
      # back the exception a block raised.
      #: (Library) -> String
      def render(lib)
        n = lib.name
        raise_body = if lib.classes.empty?
                       <<~C
                         const char *cls = #{n}_error_class();
                         struct RClass *k = cls[0] && mrb_class_defined(mrb, cls) ? mrb_class_get(mrb, cls) : E_RUNTIME_ERROR;
                         mrb_raise(mrb, k, #{n}_error_message());
                       C
                     else
                       "mrb_exc_raise(mrb, sx_proxy_exception(mrb, #{n}_error_origin(), #{n}_error_message(), #{n}_error_object()));\n"
                     end
        proxy = if lib.classes.empty?
                  ""
                else
                  "mrb_value sx_proxy_exception(mrb_state *mrb, const char *cls, const char *msg, void *obj);\n" \
                    "const char *#{n}_error_origin(void);\nvoid *#{n}_error_object(void);\n"
                end
        <<~C
          #include <mruby.h>
          #include <mruby/string.h>
          #{proxy}
          static mrb_value sx_raise(mrb_state *mrb) {
            #{raise_body.gsub("\n", "\n  ").rstrip}
            return mrb_nil_value();
          }
          static inline intptr_t sx_int(mrb_state *mrb, mrb_value v) {
            if (!mrb_integer_p(v)) mrb_raise(mrb, E_TYPE_ERROR, "wrong argument type (expected Integer)");
            if ((mrb_int)(intptr_t)mrb_integer(v) != mrb_integer(v)) mrb_raise(mrb, E_RANGE_ERROR, "Integer out of range");
            return (intptr_t)mrb_integer(v);
          }
          static inline mrb_int sx_fit(mrb_state *mrb, intptr_t r) {
            if ((intptr_t)(mrb_int)r != r) mrb_raise(mrb, E_RANGE_ERROR, "Integer out of range");
            return (mrb_int)r;
          }
          #{lib.classes.empty? ? '' : "void sx_proxy_init(mrb_state *mrb);\nstruct RClass *sx_proxy_class(int i);"}
          #{lib.entries.map { cfunc(n, _1) }.join("\n")}
          void mrb_picoruby_#{n}_gem_init(mrb_state *mrb) {
            #{n}_init();
          #{lib.classes.empty? ? '' : "  sx_proxy_init(mrb);\n"}#{defines(lib)}}

          void mrb_picoruby_#{n}_gem_final(mrb_state *mrb) { (void)mrb; }
        C
      end

      #: (String, Entry) -> String
      def cfunc(n, e)
        args, ret = Glue.types(e)
        fmt = +""
        decls = []
        ptrs = []
        args.each_with_index do |t, i|
          if t.kind == :str
            fmt << "s"
            decls << "const char *s#{i}; mrb_int len#{i}; size_t n#{i};"
            ptrs << "&s#{i}, &len#{i}"
          elsif t.kind == :int
            fmt << "o"
            decls << "mrb_value v#{i}; intptr_t a#{i};"
            ptrs << "&v#{i}"
          else
            code, type = GET.fetch(t.kind)
            fmt << code
            decls << "#{type} v#{i}; #{t.c} a#{i};"
            ptrs << "&v#{i}"
          end
        end
        convert = args.each_with_index.map do |t, i|
          case t.kind
          when :str then "n#{i} = (size_t)len#{i};"
          when :int then "a#{i} = sx_int(mrb, v#{i});"
          else "a#{i} = (#{t.c})v#{i};"
          end
        end
        decls << (ret.kind == :str ? "const char *r; size_t rn;" : "#{ret.c} r;") unless ret.kind == :void
        give = case ret.kind
               when :void then "mrb_nil_value()"
               when :int then "mrb_int_value(mrb, sx_fit(mrb, r))"
               when :float then "mrb_float_value(mrb, (mrb_float)r)"
               when :bool then "mrb_bool_value(r)"
               when :str then "r ? mrb_str_new(mrb, r, (mrb_int)rn) : mrb_nil_value()"
               end
        get = args.empty? ? "" : "  mrb_get_args(mrb, \"#{fmt}\", #{ptrs.join(', ')});\n  #{convert.join(' ')}\n"
        <<~C
          static mrb_value sx_#{e.func}(mrb_state *mrb, mrb_value self) {
            #{decls.join(' ')}
            (void)self;
          #{get}  if (#{n}_#{e.func}(#{Binding.call_args(e)})) return sx_raise(mrb);
            return #{give};
          }
        C
      end

      #: (Library) -> String
      def defines(lib)
        lib.entries.group_by(&:mod).each_with_index.map do |(mod, entries), i|
          Binding.mod(lib, mod, i, 'mrb_define_module(mrb, "%s")', "struct RClass") +
            entries.map { |e| "  mrb_define_class_method(mrb, m#{i}, \"#{e.name}\", sx_#{e.func}, MRB_ARGS_REQ(#{e.params.length}));\n" }.join
        end.join
      end
    end

    # The mruby/c VM (PICORB_VM_MRUBYC).
    module Mrubyc
      module_function

      CHECK = { int: "v[%1$d].tt == MRBC_TT_INTEGER", float: "(v[%1$d].tt == MRBC_TT_FLOAT || v[%1$d].tt == MRBC_TT_INTEGER)",
                str: "v[%1$d].tt == MRBC_TT_STRING" }.freeze

      #: (Library) -> String
      def render(lib)
        n = lib.name
        <<~C
          #include <mrubyc.h>

          static void sx_raise(mrbc_vm *vm) {
            const char *cls = #{n}_error_class();
            mrbc_class *k = cls[0] ? mrbc_get_class_by_name(cls) : 0;
            char msg[128];
            strncpy(msg, #{n}_error_message(), sizeof msg - 1);
            msg[sizeof msg - 1] = 0;
            mrbc_raise(vm, k ? k : MRBC_CLASS(RuntimeError), msg);
          }
          #{lib.classes.empty? ? '' : "void sx_proxy_init(mrbc_vm *vm);\nmrbc_class *sx_proxy_class(int i);"}
          #{lib.entries.map { cfunc(n, _1) }.join("\n")}
          void mrbc_#{n}_init(mrbc_vm *vm) {
            #{n}_init();
          #{lib.classes.empty? ? '' : "  sx_proxy_init(vm);\n"}#{defines(lib)}}
        C
      end

      #: (String, Entry) -> String
      def cfunc(n, e)
        args, ret = Glue.types(e)
        checks = args.each_with_index.filter_map { |t, i| CHECK[t.kind] && format(CHECK[t.kind], i + 1) }
        locals = args.each_with_index.map do |t, i|
          case t.kind
          when :str then "const char *s#{i} = (const char *)v[#{i + 1}].string->data; size_t n#{i} = v[#{i + 1}].string->size;"
          when :int then "intptr_t a#{i} = (intptr_t)v[#{i + 1}].i;"
          when :float then "double a#{i} = v[#{i + 1}].tt == MRBC_TT_FLOAT ? v[#{i + 1}].d : (double)v[#{i + 1}].i;"
          when :bool then "bool a#{i} = v[#{i + 1}].tt != MRBC_TT_NIL && v[#{i + 1}].tt != MRBC_TT_FALSE;"
          end
        end
        locals << (ret.kind == :str ? "const char *r; size_t rn;" : "#{ret.c} r;") unless ret.kind == :void
        give = case ret.kind
               when :void then "SET_NIL_RETURN();"
               when :int then "if ((intptr_t)(mrbc_int_t)r != r) { mrbc_raise(vm, MRBC_CLASS(RangeError), \"Integer out of range\"); return; }\n  SET_INT_RETURN(r);"
               when :float then "SET_FLOAT_RETURN(r);"
               when :bool then "SET_BOOL_RETURN(r);"
               when :str then "if (r) { SET_RETURN(mrbc_string_new(vm, r, (int)rn)); } else { SET_NIL_RETURN(); }"
               end
        guard = checks.empty? ? "" : "  if (!(#{checks.join(' && ')})) { mrbc_raise(vm, MRBC_CLASS(TypeError), \"wrong argument type\"); return; }\n"
        ranges = args.each_with_index.select { |t, _| t.kind == :int }.map do |_, i|
          "  if ((mrbc_int_t)a#{i} != v[#{i + 1}].i) { mrbc_raise(vm, MRBC_CLASS(RangeError), \"Integer out of range\"); return; }\n"
        end
        <<~C
          static void sx_#{e.func}(mrbc_vm *vm, mrbc_value v[], int argc) {
            if (argc != #{args.length}) { mrbc_raise(vm, MRBC_CLASS(ArgumentError), "wrong number of arguments"); return; }
          #{guard}  #{locals.join(' ')}
          #{ranges.join}  if (#{n}_#{e.func}(#{Binding.call_args(e)})) { sx_raise(vm); return; }
            #{give}
          }
        C
      end

      #: (Library) -> String
      def defines(lib)
        lib.entries.group_by(&:mod).each_with_index.map do |(mod, entries), i|
          Binding.mod(lib, mod, i, 'mrbc_define_module(vm, "%s")', "mrbc_class") +
            entries.map { |e| "  mrbc_define_method(vm, m#{i}, \"#{e.name}\", sx_#{e.func});\n" }.join
        end.join
      end
    end
  end
end
