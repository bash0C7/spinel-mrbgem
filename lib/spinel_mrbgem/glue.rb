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
      [prelude(lib, lib.name), *lib.entries.map { entry(lib.name, _1) }].join("\n")
    end

    #: (Library, String) -> String
    def prelude(lib, n)
      <<~C
        #include <string.h>
        #include "#{lib.name}_spinel.h"
        #include "spinel_mrbgem/#{lib.name}.h"

        static char sx_cls[64];
        static char sx_msg[256];

        void #{n}_init(void) {
          static bool ready;
          if (!ready) { ready = true; #{lib.name}_spinel(); }
        }
        const char *#{n}_error_class(void) { return sx_cls; }
        const char *#{n}_error_message(void) { return sx_msg; }

        static inline int sx_try(void (*body)(void *), void *ctx) {
          const char *cls, *msg;
          sx_cls[0] = sx_msg[0] = 0;
          if (!#{lib.name}_spinel_try(body, ctx, &cls, &msg)) return 0;
          strncpy(sx_cls, cls ? cls : "", sizeof sx_cls - 1);
          strncpy(sx_msg, msg ? msg : "", sizeof sx_msg - 1);
          return 1;
        }
      C
    end

    #: (String, Entry) -> String
    def entry(n, e)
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
              when :str then "  c->ret = SP_STR_B(#{call});\n  c->ret_len = c->ret ? sp_str_byte_len(c->ret) : 0;\n"
              else "  c->ret = #{call};\n"
              end
      init = args.each_with_index.map { |t, i| t.kind == :str ? ".s#{i} = s#{i}, .n#{i} = n#{i}" : ".a#{i} = a#{i}" }
      give = case ret.kind
             when :void then ""
             when :str then "  *ret = c.ret; *ret_len = c.ret_len;\n"
             else "  *ret = c.ret;\n"
             end
      <<~C
        typedef struct { #{fields.join(' ')} } #{f}_ctx;
        static void #{f}_body(void *p) {
          #{f}_ctx *c = p;
          SP_GC_SAVE();
        #{locals.join}#{store}}
        int #{f}(#{params(e)}) {
          #{f}_ctx c = { #{init.empty? ? '0' : init.join(', ')} };
          if (sx_try(#{f}_body, &c)) return 1;
        #{give}  return 0;
        }
      C
    end
  end
end
