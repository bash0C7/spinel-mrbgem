require "fileutils"
require "tmpdir"

module SpinelMrbgem
  # Writes the PicoRuby mrbgem directory of a kernel and generates its C when the gem is built.
  module Mrbgem
    module_function

    GEMS = {}

    RUNTIME = %w[*.c *.h *.inc regexp/*.c regexp/*.h regexp/*.inc regexp/shim/*.h].freeze

    # The instances a gem holds: one for the VM when +vm+, then one per worker. Worker k's entries
    # are `<name>_w<k>_*`.
    #: (String, vm: bool, workers: Integer) -> Array[Instance]
    def instances(name, vm:, workers:)
      list = vm ? [Instance.new(api: name, worker: nil)] : []
      list + (1..workers).map { |k| Instance.new(api: "#{name}_w#{k}", worker: k) }
    end

    # Writes `picoruby-<name>/` for +lib+, compiled from +kernel+, under +out_dir+ and returns its path.
    # The gem holds the kernel's files, a copy of spinel-mrbgem, a copy of the +glue+ file under glue/, an
    # empty `src/.keep` and an mrbgem.rake that generates and builds the C for each build.
    #: (Library, String, String, ?license: String, ?vm: bool, ?workers: Integer, ?glue: String?, ?spinel: Spinel) -> String
    def write(lib, kernel, out_dir, license: "MIT", vm: true, workers: 0, glue: nil, spinel: Spinel.new)
      name = lib.name
      raise Error, "a gem with no VM methods needs a worker" unless instances(name, vm:, workers:).first
      dir = File.join(out_dir, "picoruby-#{name}")
      FileUtils.rm_rf(dir)
      kernel_path = vendor_kernel(spinel, lib, kernel, File.join(dir, "kernel"))
      vendor_spinel_mrbgem(File.join(dir, "spinel_mrbgem"))
      if glue
        FileUtils.mkdir_p(File.join(dir, "glue"))
        FileUtils.cp(glue, File.join(dir, "glue"))
        glue = File.join("glue", File.basename(glue))
      end
      FileUtils.mkdir_p(File.join(dir, "src"))
      FileUtils.touch(File.join(dir, "src", ".keep"))
      if vm
        FileUtils.mkdir_p(File.join(dir, "mrblib"))
        File.write(File.join(dir, "mrblib", "#{name}.rb"), lib.entries.map(&:mod).uniq.map { "module #{_1}\nend\n" }.join)
      end
      entries = lib.entries.map { "#{_1.mod}.#{_1.name}" }
      File.write(File.join(dir, "mrbgem.rake"), rake(kernel_path.delete_prefix("#{dir}/"), entries, name, license, vm, workers, glue))
      dir
    end

    # Generates the library's C into +dir+: the runtime, the kernel, the glue and binding.c, each sealed
    # instance's glue and exports, and the public header. +glue+, when given, is called with the
    # library, every instance and src/glue, and writes the C files it adds there. A file is rewritten
    # only when its bytes differ and a file no longer generated is removed. A newlib library gets
    # spinel's `newlib/` layer in src/newlib. The first instance builds from src/ as the gem's own code;
    # every other one compiles the same runtime and kernel again and is sealed, and generate returns those.
    #: (Library, String, vm: bool, workers: Integer, ?glue: (^(Library, Array[Instance], String) -> void)?) -> Array[Instance]
    def generate(lib, dir, vm:, workers:, glue: nil)
      primary, *sealed = instances(lib.name, vm:, workers:)
      raise Error, "a gem with no VM methods needs a worker" unless primary
      Dir.mktmpdir do |tmp|
        src = File.join(tmp, "src")
        FileUtils.mkdir_p([File.join(src, "mruby"), File.join(src, "spinel"), File.join(src, "instances"), File.join(tmp, "include", "spinel_mrbgem")])
        vendor_runtime(lib.runtime_dir, src)
        vendor_newlib(lib.runtime_dir, File.join(src, "newlib")) if lib.newlib
        lib.sources.each { |f| FileUtils.cp(f, src) }
        File.write(File.join(src, "#{lib.name}_spinel.c"), lib.kernel_c)
        File.write(File.join(src, "#{lib.name}_spinel.h"), lib.kernel_h)
        File.write(File.join(src, "#{lib.name}_glue.c"), Glue.source(lib, primary))
        sealed.each do |inst|
          File.write(File.join(src, "instances", "#{inst.api}_glue.c"), Glue.source(lib, inst))
          File.write(File.join(src, "instances", "#{inst.api}.exports"), Glue.exports(lib, inst).join("\n") + "\n")
        end
        File.write(File.join(src, "binding.c"), vm ? Binding.render(lib) : Binding.stubs(lib))
        File.write(File.join(tmp, "include", "spinel_mrbgem", "#{lib.name}.h"), Glue.header(lib, [primary, *sealed]))
        if glue
          FileUtils.mkdir_p(File.join(src, "glue"))
          glue.(lib, [primary, *sealed], File.join(src, "glue"))
        end
        sync(tmp, dir)
      end
      sealed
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
    # returns the copy of +kernel+. A loaded file outside the kernel's directory must belong to spinel's
    # own install.
    #: (Spinel, Library, String, String) -> String
    def vendor_kernel(spinel, lib, kernel, dest)
      base = "#{File.dirname(File.expand_path(kernel))}/"
      root = "#{File.expand_path("..", lib.runtime_dir)}/"
      spinel.load_files(kernel).each do |file|
        next if !file.start_with?(base) && file.start_with?(root)
        raise Error, "#{file} is loaded from outside the kernel's directory #{base} and spinel's own files" unless file.start_with?(base)
        target = File.join(dest, file.delete_prefix(base))
        FileUtils.mkdir_p(File.dirname(target))
        FileUtils.cp(file, target)
      end
      paths = (lib.cflags + lib.ldflags).filter_map { _1[/\A-[IL](.+)/, 1] }.map { File.expand_path(_1) }
      paths.select { "#{_1}/".start_with?(base) && File.directory?(_1) }.each do |path|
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
    # C into the build directory, and adds the build settings, the objects and the sealed instances to +spec+.
    # +glue+ is a Ruby file whose last expression responds to `call(spec, lib, instances, dir)`; its C
    # files in dir are compiled as the gem's own objects.
    #: (untyped, kernel: String, entries: Array[String], name: String, vm: bool, workers: Integer, glue: String?, ?spinel: Spinel) -> void
    def setup(spec, kernel:, entries:, name:, vm:, workers:, glue:, spinel: Spinel.new)
      build = spec.build
      other = GEMS[build.name] ||= spec.name
      raise Error, "#{other} and #{spec.name} are both spinel-mrbgem gems in build #{build.name}; compile every kernel into one gem" if other != spec.name
      lib = spinel.compile(kernel, entries, name:, cc: build.cc.command)
      gen = File.join(spec.build_dir, "gen")
      hook = glue && Object.new.instance_eval(File.read(glue), glue)
      sealed = generate(lib, gen, vm:, workers:, glue: hook && ->(l, insts, d) { hook.(spec, l, insts, d) })
      configure(spec, lib, gen)
      sources = Dir[File.join(gen, "src", "*.c")].sort
      (sources + Dir[File.join(gen, "src", "glue", "*.c")].sort).each do |source|
        obj = spec.objfile(source.delete_suffix(".c"))
        Rake::FileTask.define_task(obj => source) { spec.cc.run obj, source }
        spec.objs << obj
      end
      seal(spec, lib, gen, sealed, sources)
    end

    # Applies the library's defines, include paths, flags, libraries and linker flags to +spec+ and
    # its build, and for a newlib library the `newlib/` layer and the stub archive
    # `lib/libspinel_newlib.a` beside libmruby.a.
    #: (untyped, Library, String) -> void
    def configure(spec, lib, gen)
      build = spec.build
      spec.cc.defines.concat(lib.defines + lib.cflags.grep(/\A-D/).map { _1.delete_prefix("-D") })
      spec.cc.include_paths.concat(lib.cflags.grep(/\A-I/).map { _1.delete_prefix("-I") })
      spec.cc.include_paths.concat(["#{gen}/src", "#{gen}/include"])
      spec.cc.flags.concat(lib.cflags.grep_v(/\A-[ID]/))
      if lib.newlib
        newlib = "#{gen}/src/newlib"
        spec.cc.include_paths.unshift(newlib)
        spec.cc.flags << "-include #{newlib}/sp_newlib_config.h"
        stub = spec.objfile("#{spec.build_dir}/newlib/sp_newlib")
        Rake::FileTask.define_task(stub => "#{newlib}/sp_newlib.c") { |t| spec.cc.run t.name, t.prerequisites.first }
        stubs = spec.libfile("#{build.build_dir}/lib/libspinel_newlib")
        Rake::FileTask.define_task(stubs => stub) { |t| build.archiver.run t.name, [stub] }
        build.products << stubs
      end
      libs = lib.libs - ["crypt"]
      libs << "crypt" if !lib.newlib && !build.is_a?(MRuby::CrossBuild) && RUBY_PLATFORM.include?("linux")
      build.linker.libraries.concat(libs - build.linker.libraries)
      build.linker.flags.concat(lib.ldflags - build.linker.flags) unless lib.ldflags.empty?
      spec.export_include_paths << "#{gen}/include"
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

    # Adds the objects of each sealed instance to +spec+: the gem's runtime and kernel sources and the
    # instance's glue, compiled into build_dir/instances/<api>/ without common symbols, linked into
    # one relocatable object, with every symbol but the instance's exports made local.
    #: (untyped, Library, String, Array[Instance], Array[String]) -> void
    def seal(spec, lib, gen, sealed, sources)
      return if sealed.empty?
      shared = sources - ["#{gen}/src/binding.c", "#{gen}/src/#{lib.name}_glue.c"]
      linker = lambda do |out, objs, exports|
        *wrapper, cc = spec.build.cc.command.split
        if `#{cc} -dumpmachine`.include?("apple")
          File.write("#{out}.exports", File.readlines(exports, chomp: true).map { "_#{_1}" }.join("\n"))
          Rake::FileUtilsExt.sh(*wrapper, cc, "-r", "-nostdlib", "-Wl,-exported_symbols_list,#{out}.exports", "-o", out, *objs)
        else
          Rake::FileUtilsExt.sh(*wrapper, cc, "-r", "-nostdlib", "-o", "#{out}.r", *objs)
          Rake::FileUtilsExt.sh(cc.sub(/(gcc|clang|cc)(-[\d.]+)?\z/, "objcopy"), "--keep-global-symbols=#{exports}", "#{out}.r", out)
        end
      end
      sealed.map(&:api).each do |api|
        glue = "#{gen}/src/instances/#{api}_glue.c"
        objs = [*shared, glue].map do |source|
          obj = spec.objfile("#{spec.build_dir}/instances/#{api}/#{File.basename(source, ".c")}")
          first = spec.objfile("#{spec.build_dir}/gen/src/#{source == glue ? "#{lib.name}_glue" : File.basename(source, ".c")}")
          Rake::FileTask.define_task(obj => [source, first]) do
            spec.cc.run obj, source, [], source == glue ? ["#{gen}/src"] : [], ["-fno-common"]
          end
          obj
        end
        out = spec.objfile("#{spec.build_dir}/instances/#{api}")
        Rake::FileTask.define_task(out => objs) { |t| linker.(t.name, objs, "#{gen}/src/instances/#{api}.exports") }
        spec.objs << out
      end
    end

    # The mrbgem.rake that loads the gem's copy of spinel-mrbgem and has +setup+ generate the C at build time
    # from +kernel+, a path relative to the gem's directory.
    #: (String, Array[String], String, String, bool, Integer, String?) -> String
    def rake(kernel, entries, name, license, vm, workers, glue)
      glue_arg = glue ? "File.join(__dir__, #{glue.inspect})" : "nil"
      <<~RUBY
        $LOAD_PATH.unshift(File.join(__dir__, "spinel_mrbgem")) unless $LOAD_PATH.include?(File.join(__dir__, "spinel_mrbgem"))
        require "spinel_mrbgem"
        MRuby::Gem::Specification.new(#{"picoruby-#{name}".inspect}) do |spec|
          spec.license = #{license.inspect}
          spec.author = "spinel-mrbgem"
          spec.summary = #{"#{name}: Ruby compiled by spinel".inspect}
          SpinelMrbgem::Mrbgem.setup(spec, kernel: File.join(__dir__, #{kernel.inspect}), entries: #{entries.inspect}, name: #{name.inspect}, vm: #{vm.inspect}, workers: #{workers.inspect}, glue: #{glue_arg})
        end
      RUBY
    end
  end
end
