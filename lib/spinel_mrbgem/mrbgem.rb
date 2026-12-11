require "fileutils"
require "tmpdir"

module SpinelMrbgem
  # Writes the PicoRuby mrbgem directory of a kernel and generates its C when the gem is built.
  module Mrbgem
    module_function

    PAIRED_MACHINE_FLAGS = %w[-target -arch -isysroot].freeze

    RUNTIME = %w[*.c *.h *.inc regexp/*.c regexp/*.h regexp/*.inc regexp/shim/*.h].freeze

    # Writes `picoruby-<name>/` for +lib+, compiled from +kernel+, under +out_dir+ and returns its path.
    # The gem holds the kernel's files, a copy of spinel-mrbgem, the kernel's modules in mrblib/, an
    # empty `src/.keep` and an mrbgem.rake that generates and builds the C for each build. +includes+
    # and +rbs+ are as for Spinel#compile: the gem holds the files spinel loads from the i-th include
    # in `kernel/load_path/<i>/`, and +rbs+ as `kernel/sig/`. mrblib/ declares no module that
    # +lib.classes+ holds, since proxy.c defines it.
    #: (Library, String, String, ?license: String, ?spinel: Spinel, ?includes: Array[String], ?rbs: String?) -> String
    def write(lib, kernel, out_dir, license: "MIT", spinel: Spinel.new, includes: [], rbs: nil)
      name = lib.name
      dir = File.join(out_dir, "picoruby-#{name}")
      FileUtils.rm_rf(dir)
      kernel_path = vendor_kernel(spinel, lib, kernel, File.join(dir, "kernel"), includes)
      FileUtils.cp_r(rbs, File.join(dir, "kernel", "sig")) if rbs
      vendor_spinel_mrbgem(File.join(dir, "spinel_mrbgem"))
      FileUtils.mkdir_p([File.join(dir, "src"), File.join(dir, "mrblib")])
      FileUtils.touch(File.join(dir, "src", ".keep"))
      mods = lib.entries.map(&:mod).uniq - lib.classes.map(&:path)
      File.write(File.join(dir, "mrblib", "#{name}.rb"), mods.map { "module #{_1}\nend\n" }.join)
      entries = lib.entries.map { "#{_1.mod}.#{_1.name}" }
      roots = { includes: includes.each_index.map { "kernel/load_path/#{_1}" }, rbs: rbs && "kernel/sig", classes: lib.classes }
      File.write(File.join(dir, "mrbgem.rake"), rake(kernel_path.delete_prefix("#{dir}/"), entries, name, license, **roots))
      dir
    end

    # Generates the library's C into +dir+: src/ holds the runtime, the kernel, the typed entries
    # (`<name>_glue.c`) and binding.c, and include/ the public header. A file is rewritten only when
    # its bytes differ and a file no longer generated is removed. A newlib library gets spinel's
    # `newlib/` layer in src/newlib.
    #: (Library, String) -> void
    def generate(lib, dir)
      Dir.mktmpdir do |tmp|
        src = File.join(tmp, "src")
        FileUtils.mkdir_p([File.join(src, "mruby"), File.join(src, "spinel"), File.join(tmp, "include", "spinel_mrbgem")])
        vendor_runtime(lib.runtime_dir, src)
        vendor_newlib(lib.runtime_dir, File.join(src, "newlib")) if lib.newlib
        lib.sources.each { |f| FileUtils.cp(f, src) }
        File.write(File.join(src, "#{lib.name}_spinel.c"), lib.kernel_c)
        File.write(File.join(src, "#{lib.name}_spinel.h"), lib.kernel_h)
        File.write(File.join(src, "#{lib.name}_glue.c"), Glue.source(lib))
        File.write(File.join(src, "binding.c"), Binding.render(lib))
        File.write(File.join(src, "proxy.c"), Proxy.render(lib)) unless lib.classes.empty?
        File.write(File.join(tmp, "include", "spinel_mrbgem", "#{lib.name}.h"), Glue.header(lib))
        sync(tmp, dir)
      end
    end

    # Makes +to+ hold the files of +from+: a file is copied when it is new or its bytes differ, and a
    # file +from+ lacks is deleted.
    #: (String, String) -> void
    def sync(from, to)
      files = ->(root) { Dir.glob("**/*", base: root).select { File.file?(File.join(root, _1)) } }
      fresh = files.(from)
      (files.(to) - fresh).each { File.delete(File.join(to, _1)) }
      fresh.each do |file|
        target = File.join(to, file)
        next if File.file?(target) && FileUtils.identical?(File.join(from, file), target)
        FileUtils.mkdir_p(File.dirname(target))
        FileUtils.cp(File.join(from, file), target)
      end
    end

    # Copies to +dest+, at the same path relative to the kernel's directory, each file spinel loads for
    # +kernel+ and each directory under the kernel's directory that +lib+'s `-I` and `-L` flags name, and
    # returns the copy of +kernel+. A file loaded from the i-th of +includes+ goes to `load_path/<i>/`,
    # at its path relative to that include. Any other loaded file must belong to spinel's own install.
    #: (Spinel, Library, String, String, ?Array[String]) -> String
    def vendor_kernel(spinel, lib, kernel, dest, includes = [])
      base = "#{File.realpath(File.dirname(File.expand_path(kernel)))}/"
      root = "#{File.expand_path("..", lib.runtime_dir)}/"
      roots = includes.map { "#{File.realpath(_1)}/" }
      roots.each_index { FileUtils.mkdir_p(File.join(dest, "load_path", _1.to_s)) }
      spinel.load_files(kernel, includes:).each do |file|
        i = roots.index { file.start_with?(_1) }
        next if !i && !file.start_with?(base) && file.start_with?(root)
        raise Error, "#{file} is loaded from outside the kernel's directory #{base}, its include directories and spinel's own files" unless i || file.start_with?(base)
        target = i ? File.join(dest, "load_path", i.to_s, file.delete_prefix(roots[i])) : File.join(dest, file.delete_prefix(base))
        FileUtils.mkdir_p(File.dirname(target))
        FileUtils.cp(file, target)
      end
      paths = (lib.cflags + lib.ldflags).filter_map { _1[/\A-[IL](.+)/, 1] }.map { File.expand_path(_1) }.select { File.directory?(_1) }
      paths.map { File.realpath(_1) }.select { "#{_1}/".start_with?(base) }.each do |path|
        target = File.join(dest, "#{path}/".delete_prefix(base))
        FileUtils.mkdir_p(target)
        FileUtils.cp_r("#{path}/.", target)
      end
      File.join(dest, File.basename(kernel))
    end

    # Copies spinel-mrbgem's lib directory to +dest+.
    #: (String) -> void
    def vendor_spinel_mrbgem(dest)
      lib = File.expand_path("..", __dir__)
      FileUtils.mkdir_p(File.join(dest, "spinel_mrbgem"))
      FileUtils.cp(File.join(lib, "spinel_mrbgem.rb"), dest)
      FileUtils.cp(Dir[File.join(lib, "spinel_mrbgem", "*.rb")], File.join(dest, "spinel_mrbgem"))
    end

    # Runs inside the gem's spec block: compiles the kernel with the build's C compiler, generates the
    # C into the build directory, and adds the build settings and the gem's one sealed object to +spec+.
    # A compile rule of +spec+'s compiler builds the objects into obj/ without common symbols, so a
    # changed header or flag rebuilds them, and `<name>_sealed` links them into one object whose only
    # global symbols are #exports. Each gem so holds its own kernel and runtime, and a build links
    # several gems. +includes+ and +rbs+ are as for Spinel#compile, and +classes+ are the
    # `[path, kind, superclass]` of its +classes+.
    #: (untyped, kernel: String, entries: Array[String], name: String, ?includes: Array[String], ?rbs: String?, ?classes: Array[[String, String, String?]], ?spinel: Spinel) -> void
    def setup(spec, kernel:, entries:, name:, includes: [], rbs: nil, classes: [], spinel: Spinel.new)
      build = spec.build
      classes = classes.map { |path, kind, superclass| Klass.new(path:, kind:, superclass:) }
      lib = spinel.compile(kernel, entries, name:, cc: target_cc(build), includes:, rbs:, classes:)
      gen = File.join(spec.build_dir, "gen")
      obj = File.join(spec.build_dir, "obj")
      generate(lib, gen)
      spec.cc.define_rules(obj, File.join(gen, "src"))
      add_flags(spec.cc, lib, gen)
      spec.cc.flags << "-fno-common"
      link(spec, lib, spec.objfile(File.join(obj, "newlib", "sp_newlib")))
      spec.export_include_paths << "#{gen}/include"
      objs = Dir[File.join(gen, "src", "*.c")].sort.map { spec.objfile(File.join(obj, File.basename(_1, ".c"))) }
      sealed = spec.objfile(File.join(spec.build_dir, "#{lib.name}_sealed"))
      names = exports(lib, mrubyc: build.cc.defines.flatten.include?("PICORB_VM_MRUBYC"))
      Rake::FileTask.define_task(sealed => objs) { seal(build, sealed, objs, names) }
      spec.objs << sealed
    end

    # The symbols a gem's sealed object keeps global: the VM's init and final of the gem (mruby/c's
    # init when +mrubyc+), `<name>_init`, the last error's class and message, and the typed entries.
    #: (Library, mrubyc: bool) -> Array[String]
    def exports(lib, mrubyc:)
      n = lib.name
      vm = mrubyc ? ["mrbc_#{n}_init"] : ["mrb_picoruby_#{n}_gem_init", "mrb_picoruby_#{n}_gem_final"]
      [*vm, "#{n}_init", "#{n}_error_class", "#{n}_error_message", *lib.entries.map { "#{n}_#{_1.func}" }]
    end

    # Links +objs+ with +build+'s C compiler and machine flags into the relocatable object +out+, in
    # which every symbol but +names+ is local: Apple's linker hides the rest through
    # `-exported_symbols_list`, and elsewhere the compiler's objcopy keeps only +names+ global.
    #: (untyped, String, Array[String], Array[String]) -> void
    def seal(build, out, objs, names)
      *wrapper, cc = build.cc.command.split
      cc = [*wrapper, cc, *machine_flags(build)]
      list = "#{out}.exports"
      if IO.popen([*cc, "-dumpmachine"], &:read).include?("apple")
        File.write(list, names.map { "_#{_1}\n" }.join)
        Rake::FileUtilsExt.sh(*cc, "-r", "-nostdlib", "-Wl,-exported_symbols_list,#{list}", "-o", out, *objs)
      else
        File.write(list, names.map { "#{_1}\n" }.join)
        Rake::FileUtilsExt.sh(*cc, "-r", "-nostdlib", "-o", "#{out}.r", *objs)
        Rake::FileUtilsExt.sh(cc[wrapper.size].sub(/(gcc|clang|cc)(-[\d.]+)?\z/, "objcopy"), "--keep-global-symbols=#{list}", "#{out}.r", out)
      end
    end

    # The build's C compiler with the machine flags of its compiler flags, as spinel's `--cc` takes it,
    # so spinel sizes Integer for a build such as `-m32` and compiles for an Apple build's target and SDK.
    #: (untyped) -> String
    def target_cc(build)
      [build.cc.command, *machine_flags(build)].join(" ")
    end

    # The `-m` flags, without `-mllvm`, the `--target=` flag, and each of `-target`, `-arch` and
    # `-isysroot` with the word after it, of +build+'s compiler flags.
    #: (untyped) -> Array[String]
    def machine_flags(build)
      words = build.cc.flags.flatten.flat_map(&:split)
      words.each_with_index.flat_map do |word, i|
        next [] if i.positive? && PAIRED_MACHINE_FLAGS.include?(words[i - 1])
        next [word, words[i + 1]].compact if PAIRED_MACHINE_FLAGS.include?(word)
        word.match?(/\A(-m(?!llvm\z)|--target=)/) ? [word] : []
      end
    end

    # The defines, include paths and flags that compile the C +generate+ wrote into +gen+ for +lib+.
    # A newlib library's include paths start with the `newlib/` layer, and its flags force-include
    # `sp_newlib_config.h`.
    #: (Library, String) -> [Array[String], Array[String], Array[String]]
    def compile_flags(lib, gen)
      defines = lib.defines + lib.cflags.grep(/\A-D/).map { _1.delete_prefix("-D") }
      includes = lib.cflags.grep(/\A-I/).map { _1.delete_prefix("-I") } + ["#{gen}/src", "#{gen}/include"]
      flags = lib.cflags.grep_v(/\A-[ID]/)
      return [defines, includes, flags] unless lib.newlib
      [defines, ["#{gen}/src/newlib", *includes], [*flags, "-include #{gen}/src/newlib/sp_newlib_config.h"]]
    end

    # Adds +lib+'s libraries and linker flags to +spec+'s build. For a newlib library it also adds the
    # stub archive `lib/libspinel_newlib.a` beside libmruby.a, once per build, from the object +stub+,
    # which a compile rule of the caller builds from `src/newlib/sp_newlib.c`.
    #: (untyped, Library, String) -> void
    def link(spec, lib, stub)
      build = spec.build
      stubs = spec.libfile("#{build.build_dir}/lib/libspinel_newlib")
      if lib.newlib && !build.products.include?(stubs)
        Rake::FileTask.define_task(stubs => stub) { build.archiver.run stubs, [stub] }
        build.products << stubs
      end
      libs = lib.libs - ["crypt"]
      libs << "crypt" if !lib.newlib && !build.is_a?(MRuby::CrossBuild) && RUBY_PLATFORM.include?("linux")
      build.linker.libraries.concat(libs - build.linker.libraries)
      build.linker.flags.concat(lib.ldflags - build.linker.flags) unless lib.ldflags.empty?
    end

    # Adds the compile_flags to the mruby compiler +cc+, a newlib library's layer ahead of its own
    # include paths, and returns +cc+.
    #: (untyped, Library, String) -> untyped
    def add_flags(cc, lib, gen)
      defines, includes, flags = compile_flags(lib, gen)
      layer, rest = includes.partition { _1 == "#{gen}/src/newlib" }
      cc.defines.concat(defines)
      cc.include_paths.unshift(*layer).concat(rest)
      cc.flags.concat(flags)
      cc
    end

    # Copies the runtime flat into +src+ and the regexp engine's mruby shim into src/mruby/, with the
    # regexp sources' `#include <mruby.h>` written as `#include "mruby.h"`. spinel/*.h goes to
    # src/spinel/ and includes the flat headers one level up.
    #: (String, String) -> void
    def vendor_runtime(runtime_dir, src)
      files = RUNTIME.flat_map { |pattern| Dir[File.join(runtime_dir, pattern)] }
      raise Error, "no spinel runtime sources in #{runtime_dir}" if files.none? { |f| File.basename(f) == "spinel_rt.h" }
      files.each { |f| File.binwrite(File.join(src, File.basename(f)), quote_mruby(f)) }
      Dir[File.join(runtime_dir, "regexp/shim/mruby/*.h")].each { |f| File.binwrite(File.join(src, "mruby", File.basename(f)), quote_mruby(f)) }
      Dir[File.join(runtime_dir, "spinel/*.h")].each do |f|
        File.binwrite(File.join(src, "spinel", File.basename(f)), File.binread(f).gsub(/#include "(\w+\.h)"/, '#include "../\1"'))
      end
    end

    #: (String) -> String
    def quote_mruby(path)
      text = File.binread(path)
      path.include?("/regexp/") ? text.gsub(/#include <(mruby(?:\/\w+)?\.h)>/, '#include "\1"') : text
    end

    #: (String, String) -> void
    def vendor_newlib(runtime_dir, dest)
      from = File.join(runtime_dir, "newlib")
      raise Error, "this spinel has no lib/newlib" unless File.directory?(from)
      FileUtils.cp_r(from, dest)
    end

    # The mrbgem.rake that loads the gem's copy of spinel-mrbgem and has +setup+ generate the C at build time
    # from +kernel+, with +includes+, +rbs+ and +classes+; each path is relative to the gem's directory.
    #: (String, Array[String], String, String, ?includes: Array[String], ?rbs: String?, ?classes: Array[Klass]) -> String
    def rake(kernel, entries, name, license, includes: [], rbs: nil, classes: [])
      path = ->(rel) { "File.join(__dir__, #{rel.inspect})" }
      roots = [*(", includes: [#{includes.map(&path).join(', ')}]" unless includes.empty?), *(", rbs: #{path.(rbs)}" if rbs),
               *(", classes: #{classes.map { [_1.path, _1.kind, _1.superclass] }.inspect}" unless classes.empty?)].join
      <<~RUBY
        $LOAD_PATH.unshift(File.join(__dir__, "spinel_mrbgem")) unless $LOAD_PATH.include?(File.join(__dir__, "spinel_mrbgem"))
        require "spinel_mrbgem"
        MRuby::Gem::Specification.new(#{"picoruby-#{name}".inspect}) do |spec|
          spec.license = #{license.inspect}
          spec.author = "spinel-mrbgem"
          spec.summary = #{"#{name}: Ruby compiled by spinel".inspect}
          SpinelMrbgem::Mrbgem.setup(spec, kernel: File.join(__dir__, #{kernel.inspect}), entries: #{entries.inspect}, name: #{name.inspect}#{roots})
        end
      RUBY
    end
  end
end
