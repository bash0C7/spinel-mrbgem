require "json"
require "open3"
require "tmpdir"

module SpinelMrbgem
  # One exported module method: its Ruby name, its C name and the C signature spinel's header states.
  Entry = Data.define(:mod, :name, :cname, :ret, :params) do
    # The suffix of every C function spinel-mrbgem generates for this entry (`K.even?` is `K_even_p`).
    #: () -> String
    def func = "#{mod}_#{cname.delete_prefix("sp_#{mod}_s_")}"
  end

  # A class or module of a rubygem that the VM gets a class or module for: its constant path, its
  # kind (class, module or exception) and the path of its superclass.
  Klass = Data.define(:path, :kind, :superclass)

  # What spinel's library output gives for one kernel. +newlib+ is true when spinel built it for a
  # board whose C library is newlib, and then +runtime_dir+ holds spinel's `newlib/` header layer.
  # +classes+ are the classes the kernel's bridge exports (Proxy).
  Library = Data.define(:name, :kernel_c, :kernel_h, :entries, :runtime_dir, :defines, :cflags, :libs, :ldflags, :sources, :newlib, :classes)

  # Drives the spinel compiler and reads its library contract.
  class Spinel
    #: (?bin: String) -> void
    def initialize(bin: ENV.fetch("SPINEL", "spinel"))
      @bin = bin
    end

    #: () -> String
    def root
      path = @bin.include?("/") ? File.expand_path(@bin) : ENV.fetch("PATH", "").split(File::PATH_SEPARATOR).map { File.join(_1, @bin) }.find { File.executable?(_1) }
      raise Error, "spinel not found: #{@bin}" unless path
      [File.dirname(path), File.expand_path("..", File.dirname(path))].find { File.file?(File.join(_1, "lib", "spinel_rt.h")) } or
        raise Error, "#{path} has no lib/spinel_rt.h beside it or in its parent directory"
    end

    # Compiles +kernel+ into a library named +name+ exporting +entries+ (`Mod.method`). +cc+ is the
    # build's C compiler; every spinel run gets it as `--cc=<cc>`, so spinel sizes Integer to that target.
    # A `require` also resolves in each directory of +includes+, and +rbs+ is a directory of RBS
    # signatures for the kernel's methods. With +classes+, the kernel holds Proxy.bridge for them:
    # spinel exports the bridge and each class and module of +classes+ through `--ext-class`.
    #: (String, Array[String], name: String, ?cc: String?, ?includes: Array[String], ?rbs: String?, ?classes: Array[Klass]) -> Library
    def compile(kernel, entries, name:, cc: nil, includes: [], rbs: nil, classes: [])
      kernel = File.expand_path(kernel)
      flags = [*(cc ? ["--cc=#{cc}"] : []), *roots(includes, rbs)]
      ext = ext(name, entries, classes)
      Dir.mktmpdir do |dir|
        c_path = File.join(dir, "#{name}_spinel.c")
        run(dir, kernel, *flags, "-c", "--no-line-map", *ext, "-o", c_path)
        run(dir, kernel, *flags, *ext, "--emit-symbol-map")
        cnames = symbol_map(Dir[File.join(dir, "*.symbols.json")].first)
        header = File.read(c_path.sub(/\.c\z/, ".h"))
        build = build_report(run(dir, kernel, *flags, "--print-build"))
        Library.new(name:, kernel_c: File.read(c_path), kernel_h: header,
                    entries: entries.map { |e| entry(e, cnames, header) }, classes:, **build)
      end
    end

    # Whether the library of +kernel+ that exports +classes+ starts threads: spinel builds it with
    # `SP_THREADS`. +name+, +includes+ and +rbs+ are as for #compile.
    #: (String, name: String, classes: Array[Klass], ?includes: Array[String], ?rbs: String?) -> bool
    def threads?(kernel, name:, classes:, includes: [], rbs: nil)
      Dir.mktmpdir do |dir|
        report = run(dir, File.expand_path(kernel), *roots(includes, rbs), "-c", *ext(name, [], classes), "-o", File.join(dir, "probe.c"), "--print-build")
        build_report(report)[:defines].include?("SP_THREADS")
      end
    end

    # The absolute path of each file spinel loads for +kernel+, the kernel first, with a `require`
    # also resolving in each directory of +includes+.
    #: (String, ?includes: Array[String]) -> Array[String]
    def load_files(kernel, includes: [])
      Dir.mktmpdir do |dir|
        run(dir, File.expand_path(kernel), *roots(includes, nil), "--dump-load-graph").lines.filter_map { |l| l.chomp.split(" ", 3)[2] if l.start_with?("file ") }
      end
    end

    private

    # The flags of the library +name+ that exports +entries+ and, through the bridge, +classes+.
    #: (String, Array[String], Array[Klass]) -> Array[String]
    def ext(name, entries, classes)
      exported = classes.reject { _1.kind == "exception" }.map(&:path)
      bridge = classes.empty? ? [] : ["#{Proxy::BRIDGE}.it"]
      flags = ["--ext-init", "#{name}_spinel", "--ext-entry", [*entries, *bridge].join(",")]
      flags + (classes.empty? ? [] : ["--ext-class", [Proxy::BRIDGE, *exported].join(",")])
    end

    #: (Array[String], String?) -> Array[String]
    def roots(includes, rbs)
      [*includes.flat_map { ["-I", _1] }, *(rbs ? ["--rbs", rbs] : [])]
    end

    #: (String, *String) -> String
    def run(dir, *args)
      out, status = Open3.capture2e(@bin, *args, chdir: dir)
      raise Error, "spinel #{args.join(' ')} failed:\n#{out}" unless status.success?
      out
    end

    #: (String?) -> Hash[String, String]
    def symbol_map(path)
      raise Error, "spinel wrote no symbol map" unless path
      JSON.parse(File.read(path)).fetch("symbols").to_h { |s| [s["ruby"], s["c"]] }
    end

    # Reads `--print-build` into the build settings. A report that lists the runtime's `newlib/`
    # directory sets +newlib+, and its `-include` of `newlib/sp_newlib_config.h` stays out of +cflags+.
    #: (String) -> { runtime_dir: String, defines: Array[String], cflags: Array[String], libs: Array[String], ldflags: Array[String], sources: Array[String], newlib: bool }
    def build_report(text)
      lines = text.lines.map { |l| l.chomp.split(" ", 2) }
      values = ->(kind) { lines.filter_map { |k, v| v if k == kind } }
      runtime = values.("runtime").first or raise Error, "spinel did not report its runtime"
      runtime_dir = File.dirname(runtime)
      newlib = File.join(runtime_dir, "newlib")
      libs, ldflags = values.("lib").partition { _1.start_with?("-l") }
      { runtime_dir:,
        defines: values.("define").map { _1.delete_prefix("-D") },
        cflags: values.("cflag") - ["-include #{newlib}/sp_newlib_config.h"],
        libs: libs.map { _1.delete_prefix("-l") },
        ldflags:,
        sources: values.("link").map { source_of(_1) },
        newlib: values.("include").include?(newlib) }
    end

    # The C source of an object spinel links: a package's `sp_<name>.o`, or its `_mt` variant.
    #: (String) -> String
    def source_of(object)
      source = object.sub(/(_mt)?\.[oa]\z/, ".c")
      raise Error, "spinel links #{object}, which has no C source beside it to build into the gem" unless File.file?(source)
      source
    end

    #: (String, Hash[String, String], String) -> Entry
    def entry(ruby_name, cnames, header)
      mod, name = ruby_name.split(".", 2)
      cname = cnames.fetch(ruby_name) { raise Error, "spinel did not export #{ruby_name}" }
      m = header.match(/^(.+?)\s*\b#{cname}\((.*)\);$/) or raise Error, "#{cname} is missing from spinel's header"
      params = m[2] == "void" ? [] : m[2].split(",").map { |p| p.strip.sub(/\s*\b\w+\z/, "") }
      Entry.new(mod:, name:, cname:, ret: m[1].strip, params:)
    end
  end
end
