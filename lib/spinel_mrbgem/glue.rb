module SpinelMrbgem
  # How a spinel C type crosses the library's contract.
  #   kind: :int, :float, :bool, :str or :void
  #   c:    the plain C type the contract states it in
  #   ruby: the Ruby class the signature string names
  Type = Data.define(:kind, :c, :ruby, :spinel)

  TYPES = {
    "sp_int" => Type.new(:int, "intptr_t", "Integer", "sp_int"),
    "sp_float" => Type.new(:float, "double", "Float", "sp_float"),
    "sp_bool" => Type.new(:bool, "bool", "bool", "sp_bool"),
    "sp_String *" => Type.new(:str, "const char *", "String", "sp_String *"),
    "const char *" => Type.new(:str, "const char *", "String", "const char *"),
    "void" => Type.new(:void, "void", "nil", "void"),
  }.freeze

  OPTIONAL_RETURNS = {
    "sp_oint" => [Type.new(:int, "intptr_t", "Integer", "sp_oint"), "sp_oint_arg_of"],
    "sp_ofloat" => [Type.new(:float, "double", "Float", "sp_ofloat"), "sp_ofloat_arg"],
  }.freeze

  # The C a Library's entries are reached through: the public header every caller includes, and the
  # translation unit that turns its plain C types into spinel's.
  module Glue
    module_function

    #: (String, String) -> Type
    def type(entry, c)
      TYPES.fetch(c) { raise Error, "#{entry} has #{c}, which crosses no contract spinel-mrbgem writes" }
    end

    # Whether each parameter and the return of +e+ cross the contract.
    #: (Entry) -> bool
    def carries?(e) = (TYPES.key?(e.ret) || OPTIONAL_RETURNS.key?(e.ret)) && e.params.all? { TYPES.key?(_1) }

    #: (Entry) -> [Array[Type], Type]
    def types(e)
      ret = OPTIONAL_RETURNS.dig(e.ret, 0) || type("#{e.mod}.#{e.name}", e.ret)
      [e.params.map { type("#{e.mod}.#{e.name}", _1) }, ret]
    end

    # `intptr_t a0, const char *s1, size_t n1, intptr_t *ret` for the typed entry.
    #: (Entry) -> String
    def params(e)
      args, ret = types(e)
      list = args.each_with_index.map { |t, i| t.kind == :str ? "const char *s#{i}, size_t n#{i}" : "#{t.c} a#{i}" }
      list << (ret.kind == :str ? "const char **ret, size_t *ret_len" : "#{ret.c} *ret") unless ret.kind == :void
      list.empty? ? "void" : list.join(", ")
    end

    #: (Entry) -> String
    def signature(e)
      args, ret = types(e)
      "(#{args.map(&:ruby).join(', ')}) -> #{ret.ruby}"
    end

    # The public header: `<name>_init`, the last error's class and message, and the typed entries.
    #: (Library) -> String
    def header(lib)
      n = lib.name
      guard = "SPINEL_MRBGEM_#{n.upcase}_H"
      <<~C
        #ifndef #{guard}
        #define #{guard}
        #include <stdbool.h>
        #include <stddef.h>
        #include <stdint.h>

        void #{n}_init(void);
        const char *#{n}_error_class(void);
        const char *#{n}_error_message(void);
        #{lib.entries.map { |e| "int #{n}_#{e.func}(#{params(e)});\n" }.join}
        #endif
      C
    end

    # The glue translation unit: the typed entries over the kernel.
    #: (Library) -> String
    def source(lib)
      [prelude(lib, lib.name), *lib.entries.map { entry(lib.name, _1, copy: !lib.classes.empty?) }].join("\n")
    end

    # The prelude: init, the last error, the copy of a returned String that the caller reads, and
    # `sx_try`, which runs an entry's body through proxy.c's `sx_proxy_try` when +lib.classes+ holds
    # classes, and else through spinel's try frame.
    #: (Library, String) -> String
    def prelude(lib, n)
      try = lib.classes.empty? ? "#{lib.name}_spinel_try" : "sx_proxy_try"
      proxy = lib.classes.empty? ? "" : <<~C
        int sx_proxy_try(void (*body)(void *), void *ctx, const char **cls, const char **msg);
        static const char *sx_origin;
        static void *sx_origin_obj;
        const char *#{n}_error_origin(void) { return sx_origin; }
        void *#{n}_error_object(void) { return sx_origin_obj; }
        static inline char *sx_dup(const char *s, size_t n) {
          char *d = (char *)malloc(n ? n : 1);
          memcpy(d, s, n);
          return d;
        }
      C
      <<~C
        #include <stdlib.h>
        #include <string.h>
        #include "#{lib.name}_spinel.h"
        #include "spinel_mrbgem/#{lib.name}.h"
        #{proxy}
        static char sx_cls[64];
        static char sx_msg[256];
        static char *sx_ret_buf;
        static size_t sx_ret_cap;

        static inline const char *sx_take(const char *s, size_t n) {
          if (!s) return NULL;
          char *d = (char *)malloc(n + 1);
          memcpy(d, s, n);
          d[n] = 0;
          return d;
        }
        static inline const char *sx_keep_str(const char *s, size_t n) {
          if (!s) return NULL;
          if (n + 1 > sx_ret_cap) {
            sx_ret_cap = n + 1;
            sx_ret_buf = (char *)realloc(sx_ret_buf, sx_ret_cap);
          }
          memcpy(sx_ret_buf, s, n);
          sx_ret_buf[n] = 0;
          return sx_ret_buf;
        }

        void #{n}_init(void) {
          static bool ready;
          if (!ready) { ready = true; #{lib.name}_spinel(); sp_native_enter(); }
        }
        const char *#{n}_error_class(void) { return sx_cls; }
        const char *#{n}_error_message(void) { return sx_msg; }

        static inline int sx_try(void (*body)(void *), void *ctx) {
          const char *cls, *msg;
          sx_cls[0] = sx_msg[0] = 0;
          int d = sp_native_callback_enter();
          int raised = #{try}(body, ctx, &cls, &msg);
          sp_native_callback_leave(d);
          if (!raised) return 0;
          #{lib.classes.empty? ? '' : 'sx_origin = cls; sx_origin_obj = sp_exc_obj[sp_exc_top];'}
          strncpy(sx_cls, cls ? cls : "", sizeof sx_cls - 1);
          strncpy(sx_msg, msg ? msg : "", sizeof sx_msg - 1);
          return 1;
        }
      C
    end

    # The typed entry of +e+. With +copy+, the entry copies each String argument before its body
    # runs, as the body runs on another thread for a library whose classes proxy.c defines.
    #: (String, Entry, ?copy: bool) -> String
    def entry(n, e, copy: false)
      args, ret = types(e)
      f = "#{n}_#{e.func}"
      fields = args.each_with_index.map { |t, i| t.kind == :str ? "const char *s#{i}; size_t n#{i};" : "#{t.c} a#{i};" }
      fields << (ret.kind == :str ? "const char *ret; size_t ret_len;" : "#{ret.c} ret;") unless ret.kind == :void
      fields << "int unused;" if fields.empty?
      locals = args.each_with_index.select { |t, _| t.kind == :str }.map do |t, i|
        conv = t.spinel == "sp_String *" ? "SP_STR_HDL(sp_str_from_bytes(c->s#{i}, c->n#{i}))" : "sp_str_from_bytes(c->s#{i}, c->n#{i})"
        "  #{t.spinel} a#{i} = #{conv}; SP_GC_ROOT(a#{i});\n"
      end
      call_args = args.each_with_index.map { |t, i| t.kind == :str ? "a#{i}" : "c->a#{i}" }.join(", ")
      call = "#{e.cname}(#{call_args})"
      call = "#{OPTIONAL_RETURNS[ret.spinel][1]}(#{call})" if OPTIONAL_RETURNS.key?(ret.spinel)
      store = case ret.kind
              when :void then "  #{call};\n"
              when :str
                "  c->ret = SP_STR_B(#{call});\n  c->ret_len = c->ret ? sp_str_byte_len(c->ret) : 0;\n  c->ret = sx_take(c->ret, c->ret_len);\n"
              else "  c->ret = #{call};\n"
              end
      strs = copy ? args.each_index.select { args[_1].kind == :str } : []
      init = args.each_with_index.map do |t, i|
        next ".a#{i} = a#{i}" unless t.kind == :str
        strs.include?(i) ? ".s#{i} = d#{i}, .n#{i} = n#{i}" : ".s#{i} = s#{i}, .n#{i} = n#{i}"
      end
      give = case ret.kind
             when :void then ""
             when :str then "  *ret = sx_keep_str(c.ret, c.ret_len); *ret_len = c.ret_len;\n  free((char *)c.ret);\n"
             else "  *ret = c.ret;\n"
             end
      dups = strs.map { "  char *d#{_1} = sx_dup(s#{_1}, n#{_1});\n" }.join
      try = if strs.empty? && ret.kind != :str
              "  if (sx_try(#{f}_body, &c)) return 1;\n"
            else
              frees = strs.map { "  free(d#{_1});\n" }.join
              fail = ret.kind == :str ? "{ free((char *)c.ret); return 1; }" : "return 1;"
              "  int raised = sx_try(#{f}_body, &c);\n#{frees}  if (raised) #{fail}\n"
            end
      <<~C
        typedef struct { #{fields.join(' ')} } #{f}_ctx;
        static void #{f}_body(void *p) {
          #{f}_ctx *c = p;
          SP_GC_SAVE();
        #{locals.join}#{store}}
        int #{f}(#{params(e)}) {
        #{dups}  #{f}_ctx c = { #{init.empty? ? '0' : init.join(', ')} };
        #{try}#{give}  return 0;
        }
      C
    end
  end
end
