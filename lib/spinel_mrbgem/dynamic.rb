require "fileutils"
require "json"
require "open3"
require "rbconfig"
require "shellwords"

module SpinelMrbgem
  module Dynamic
    module_function

    Host = Data.define(:objects, :keep, :link, :defines, :includes)

    Lib = Data.define(:name, :classes)

    INTERPRETER_OPTIONS = ["--disable=frozen-string-literal"].freeze

    GEMS = {}

    #: (Array[Klass], Hash[String, Array[Array[String]]]) -> String
    def tables(classes, members)
      lists = classes.each_with_index.flat_map do |k, i|
        inst, sing = k.kind == "exception" ? [[], []] : members.fetch(k.path, [[], []])
        [["i", i, inst], ["s", i, sing]]
      end
      defs = lists.map { |t, i, names| "static const char *const sx_#{t}#{i}[] = { #{[*names.map(&:inspect), 'NULL'].join(', ')} };\n" }.join
      rows = ->(t) { classes.each_index.map { "sx_#{t}#{_1}" }.join(", ") }
      "#{defs}static const char *const *const sx_inst[SX_N] = { #{rows.('i')} };\nstatic const char *const *const sx_sing[SX_N] = { #{rows.('s')} };"
    end

    #: (Array[Klass], String, String) -> String
    def bridge(classes, feature, fluxpinel)
      exported = classes.reject { _1.kind == "exception" }.map(&:path)
      lookups = exported.each_with_index.map { |path, i| "    @classes[#{i}] = Fluxpinel.eval(#{path.inspect})\n" }.join
      <<~RUBY
        require_relative #{File.join(fluxpinel, "kernel", "fluxpinel").inspect}

        class #{Proxy::BRIDGE}
          @objs = {}
          @next = 0
          @classes = {}
          @slots = #{exported.each_with_index.to_h.inspect}

          #: () -> untyped
          def self.it = #{Proxy::BRIDGE}

          def self.start
            Fluxpinel.eval(#{"require #{feature.inspect}".inspect})
        #{lookups}    0
          end

          def self.klass(i) = @classes[i]

        #{Proxy::BOXES}
          def self.dispatch(recv, name, args, kw, blk) = Fluxpinel.call_kw(recv, name, args, kw, blk)

          def self.responds(recv, name) = Fluxpinel.call(recv, "respond_to?", [name])

          def self.kind_obj(v)
            cn = "\#{Fluxpinel.call(Fluxpinel.call(v, "class", []), "name", [])}"
            if cn == "Class" || cn == "Module"
              i = @slots["\#{Fluxpinel.call(v, "name", [])}"]
              return i ? 5 + i * 2 : 0
            end
            i = @slots[cn]
            return 4 + i * 2 if i
            kind(v)
          end
        end
      RUBY
    end

    #: (String, Array[String], Array[String]) -> String
    def binding_c(name, includes, keep)
      argv = [name, *INTERPRETER_OPTIONS, *includes.map { "-I#{_1}" }]
      <<~C
        #include <string.h>
        #if defined(PICORB_VM_MRUBYC)
        #include <mrubyc.h>
        #else
        #include <mruby.h>
        #endif
        int fx_embed_init(int argc, char **argv);
        int fx_embed_end(void);
        #if defined(PICORB_VM_MRUBYC)
        void sx_proxy_init(mrbc_vm *vm);
        #else
        void sx_proxy_init(mrb_state *mrb);
        void sx_proxy_final(void);
        #endif
        static char *sx_argv[] = { #{[*argv.map(&:inspect), 'NULL'].join(', ')} };
        #{keep.map { "extern char #{_1};\n" }.join}static const void *const sx_keep[] = { #{[*keep.map { "&#{_1}" }, 'NULL'].join(', ')} };
        static const void *volatile sx_held;
        #if defined(PICORB_VM_MRUBYC)
        void mrbc_#{name}_init(mrbc_vm *vm) {
          if (fx_embed_init(#{argv.length}, sx_argv)) { mrbc_raise(vm, MRBC_CLASS(RuntimeError), "Fluxpinel did not start"); return; }
          sx_held = sx_keep;
          sx_proxy_init(vm);
        }
        #else
        void mrb_picoruby_#{name}_gem_init(mrb_state *mrb) {
          if (fx_embed_init(#{argv.length}, sx_argv)) mrb_raise(mrb, E_RUNTIME_ERROR, "Fluxpinel did not start");
          sx_held = sx_keep;
          sx_proxy_init(mrb);
        }

        void mrb_picoruby_#{name}_gem_final(mrb_state *mrb) {
          (void)mrb;
          sx_proxy_final();
          fx_embed_end();
        }
        #endif
      C
    end

    #: (Rubygem, String, String, ?license: String, ?spinel: Spinel) -> String
    def write(gem, name, out_dir, license: "MIT", spinel: Spinel.new)
      dir = File.join(out_dir, "picoruby-#{name}")
      FileUtils.rm_rf(dir)
      includes = []
      gem.dynamic_gems(File.join(spinel.root, "packages")).each_with_index do |(path, requires), i|
        FileUtils.mkdir_p(File.join(dir, "kernel", "load_path", i.to_s))
        FileUtils.cp_r("#{path}/.", File.join(dir, "kernel", "load_path", i.to_s))
        includes.concat(requires.map { File.join("kernel", "load_path", i.to_s, _1) })
      end
      Mrbgem.vendor_spinel_mrbgem(File.join(dir, "spinel_mrbgem"))
      FileUtils.mkdir_p([File.join(dir, "src"), File.join(dir, "mrblib")])
      FileUtils.touch([File.join(dir, "src", ".keep"), File.join(dir, "mrblib", "#{name}.rb")])
      info = { feature: gem.feature, includes:, members: gem.members,
               classes: gem.classes.map { [_1.path, _1.kind, _1.superclass] } }
      File.write(File.join(dir, "dynamic.json"), JSON.generate(info))
      File.write(File.join(dir, "mrbgem.rake"), rake(name, license))
      dir
    end

    #: (String, String) -> String
    def rake(name, license)
      <<~RUBY
        $LOAD_PATH.unshift(File.join(__dir__, "spinel_mrbgem")) unless $LOAD_PATH.include?(File.join(__dir__, "spinel_mrbgem"))
        require "spinel_mrbgem"
        MRuby::Gem::Specification.new(#{"picoruby-#{name}".inspect}) do |spec|
          spec.license = #{license.inspect}
          spec.author = "spinel-mrbgem"
          spec.summary = #{"#{name}: Ruby run by Fluxpinel".inspect}
          SpinelMrbgem::Dynamic.setup(spec, dir: __dir__, name: #{name.inspect})
        end
      RUBY
    end

    #: (untyped, dir: String, name: String, ?spinel: Spinel) -> void
    def setup(spec, dir:, name:, spinel: Spinel.new)
      build = spec.build
      other = GEMS[build.name] ||= spec.name
      raise Error, "#{other} and #{spec.name} are both --dynamic gems in build #{build.name}; a build links one Fluxpinel" if other != spec.name
      info = JSON.parse(File.read(File.join(dir, "dynamic.json")))
      classes = info["classes"].map { |path, kind, superclass| Klass.new(path:, kind:, superclass:) }
      gen = File.join(spec.build_dir, "gen")
      obj = File.join(spec.build_dir, "obj")
      src = File.join(gen, "src")
      kernel = File.join(gen, "#{name}_kernel.rb")
      FileUtils.mkdir_p(src)
      File.write(kernel, bridge(classes, info["feature"], File.join(spinel.root, "fluxpinel")))
      host = host_lib(spinel, kernel, File.join(gen, "host"))
      File.write(File.join(src, "proxy.c"), Proxy.render(Lib.new(name:, classes:), members: info["members"]))
      File.write(File.join(src, "binding.c"), binding_c(name, info["includes"].map { File.join(dir, _1) }, host.keep))
      spec.cc.define_rules(obj, src)
      spec.cc.defines.concat(host.defines)
      spec.cc.include_paths.concat(host.includes)
      build.linker.flags_after_libraries.concat(host.link - build.linker.flags_after_libraries)
      spec.objs.concat(%w[proxy binding].map { spec.objfile(File.join(obj, _1)) }, host.objects)
    end

    #: (Spinel, String, String) -> Host
    def host_lib(spinel, kernel, out)
      fx = File.join(spinel.root, "fluxpinel")
      raise Error, "#{fx} has no embed mode (src/fluxpinel_embed.h); use a spinel whose fluxpinel has it" unless File.file?(File.join(fx, "src", "fluxpinel_embed.h"))
      FileUtils.mkdir_p(out)
      make = lambda do |*args|
        text, status = Open3.capture2e("make", "-C", fx, "SPINEL=#{spinel.root}", "RUBY=#{RbConfig.ruby}", *args)
        raise Error, "make #{args.join(' ')} failed:\n#{text}" unless status.success?
        text
      end
      make.("host-lib", "HOST=#{out}", "KERNEL=#{kernel}", "KERNEL_ENTRIES=#{Proxy::BRIDGE}.it")
      show = File.join(out, "show.mk")
      File.write(show, "show-cflags:\n\t@echo '$(HOST_CFLAGS)'\n")
      cflags = Shellwords.split(make.("-f", "Makefile", "-f", show, "show-cflags").lines.last)
      kernel_defines = File.readlines(File.join(out, "kernel_defines.h")).filter_map { _1[/\A#define (\w+)(?: (\S+))?/] && [$1, $2] }
      defines = cflags.grep(/\A-DSP_/).map { _1.delete_prefix("-D") } +
                kernel_defines.reject { |n, _| n == "SPINEL_EXT_KERNEL" }.map { |n, v| v ? "#{n}=#{v}" : n }
      tokens = Shellwords.split(File.read(File.join(out, "embed.flags")))
      objects, rest = tokens.reject { _1.start_with?("-Wl,-u,") }.partition { _1.end_with?(".o") }
      prism, rest = rest.partition { File.basename(_1) == "libprism.a" }
      object = isolate(File.join(out, "embed.o"), prism.first, File.join(out, "embed_prism.o"))
      keep = tokens.filter_map { _1[/\A-Wl,-u,(.+)\z/, 1] } + objects.flat_map { symbols(_1) }
      keep = keep.map { _1.sub(/\A_(?=sp_)/, "") }.uniq
      Host.new(objects: [object, *objects], keep:, link: rest, defines:, includes: [out, File.join(spinel.root, "lib")])
    end

    #: (String) -> Array[String]
    def symbols(object)
      text, status = Open3.capture2e("nm", "-g", "--defined-only", object)
      raise Error, "nm #{object} failed:\n#{text}" unless status.success?
      text.lines.map(&:split).select { _1.length == 3 && _1[1] != "C" }.map(&:last)
    end

    #: (String, String, String) -> String
    def isolate(object, prism, out)
      run = lambda do |*cmd|
        text, status = Open3.capture2e(*cmd)
        raise Error, "#{cmd.join(' ')} failed:\n#{text}" unless status.success?
        text
      end
      run.("ld", "-r", "-o", out, object, prism)
      defined = run.("nm", "-g", "--defined-only", out).lines.map(&:split).select { _1.length == 3 }
      if RUBY_PLATFORM.include?("darwin")
        keep = "#{out}.keep"
        File.write(keep, defined.reject { |_, type, name| type.downcase == "c" || name.start_with?("_pm_") }.map(&:last).join("\n"))
        run.("nmedit", "-s", keep, out)
      else
        run.("objcopy", "--wildcard", "--localize-symbol=pm_*", out)
      end
      out
    end
  end
end
