require "fileutils"
require "tmpdir"

module SpinelMrbgem
  # `spinel-mrbgem (<kernel.rb>... <Mod.method>... | --gem NAME [<Mod.method>...]) [-o name] [-d out_dir] [--rbs dir]... [--license id]`
  module CLI
    module_function

    USAGE = "usage: spinel-mrbgem (<kernel.rb>... <Mod.method>... | --gem NAME [<Mod.method>...] | --gem NAME --dynamic) [-o name] [-d out_dir] [--rbs dir]... [--license id]".freeze

    # Writes the gem +argv+ describes. Several kernels compile as one program: a kernel that requires
    # each of them by its basename, with each kernel's directory as an include. With --gem, the VM gets
    # a class or module for each of the gem's (Rubygem#classes), and with no entries the typed entries
    # are the gem's module methods (Rubygem#entries) less those spinel refuses for changing an argument
    # and those whose types cross no contract. The license is --license's, else the rubygem's, else
    # MIT. +gems+ finds an installed gem's Gem::Specification by name.
    #: (Array[String], ?spinel: Spinel, ?gems: untyped) -> Integer
    def run(argv, spinel: Spinel.new, gems: Gem::Specification)
      opts = parse(argv)
      return dynamic(opts, spinel, rubygem(gems, opts[:gem])) if opts[:dynamic]
      Dir.mktmpdir do |tmp|
        tmp = File.realpath(tmp)
        gem = opts[:gem] && rubygem(gems, opts[:gem])
        classes = gem ? gem.classes : []
        kernels = opts[:kernels]
        kernel = if gem
                   File.join(tmp, "#{opts[:name]}.rb").tap { File.write(_1, kernel_source(gem, classes)) }
                 elsif kernels.one?
                   kernels.first
                 else
                   File.join(tmp, "spinel_mrbgem_kernels.rb").tap { |top| File.write(top, kernels.map { %(require "#{File.basename(_1, ".rb")}"\n) }.join) }
                 end
        includes = if gem then gem.includes
                   elsif kernels.one? then []
                   else kernels.map { File.dirname(File.expand_path(_1)) }.uniq
                   end
        rbs = stage([*gem&.sigs, *opts[:rbs]], File.join(tmp, "sig"))
        if !classes.empty? && spinel.threads?(kernel, name: opts[:name], classes:, includes:, rbs:)
          File.write(kernel, kernel_source(gem, classes, threads: true))
        end
        auto = opts[:entries].empty?
        entries = auto ? gem.entries : opts[:entries]
        raise Error, "#{gem.spec.full_name} defines no class, module or module method in its own files" if entries.empty? && classes.empty?
        lib = compile(spinel, kernel, entries, auto, name: opts[:name], includes:, rbs:, classes:)
        lib = carried(lib, gem) if auto
        puts "classes: #{classes.map(&:path).join(' ')}" unless classes.empty?
        Dir.mktmpdir { |t| Mrbgem.generate(lib, t) }
        license = opts[:license] || gem&.spec&.license || "MIT"
        dir = Mrbgem.write(lib, kernel, opts[:out_dir], spinel:, license:, includes:, rbs:)
        puts "wrote #{dir} (#{lib.entries.length} entries)"
      end
      0
    end

    #: (Array[String]) -> { kernels: Array[String], gem: String?, entries: Array[String], name: String, out_dir: String, license: String?, rbs: Array[String], ?dynamic: bool }
    def parse(argv)
      flags = { "-o" => :name, "-d" => :out_dir, "--license" => :license, "--gem" => :gem, "--rbs" => :rbs }
      opts = { gem: nil, out_dir: ".", license: nil, rbs: [] }
      words = []
      args = argv.dup
      while (arg = args.shift)
        next opts[:dynamic] = true if arg == "--dynamic"
        raise Error, "unknown option #{arg}\n#{USAGE}" if arg.start_with?("-") && !flags.key?(arg)
        next words << arg unless flags.key?(arg)
        value = args.shift or raise Error, "#{arg} needs a value\n#{USAGE}"
        flags[arg] == :rbs ? opts[:rbs] << value : opts[flags[arg]] = value
      end
      kernels = opts[:gem] ? [] : words.take_while { _1.end_with?(".rb") }
      entries = words.drop(kernels.length)
      raise Error, USAGE if !opts[:gem] && (kernels.empty? || entries.empty?)
      raise Error, "--dynamic takes --gem NAME and no entries or --rbs\n#{USAGE}" if opts[:dynamic] && (!opts[:gem] || !entries.empty? || !opts[:rbs].empty?)
      bad = entries.grep_v(/\A[A-Z]\w*\.\w+[?!]?\z/)
      raise Error, "entries must be Module.method: #{bad.join(', ')}" unless bad.empty?
      twice = entries.tally.select { |_, n| n > 1 }.keys
      raise Error, "entries listed more than once: #{twice.join(', ')}" unless twice.empty?
      same = kernels.map { File.basename(_1) }.tally.select { |_, n| n > 1 }.keys
      raise Error, "kernels share a file name, which a require cannot tell apart: #{same.join(', ')}" unless same.empty?
      opts[:name] ||= opts[:gem] ? opts[:gem].tr("-", "_") : File.basename(kernels.first, ".rb")
      raise Error, "#{opts[:name]} must be a C identifier" unless opts[:name].match?(/\A[A-Za-z_]\w*\z/)
      opts.merge(kernels:, entries:)
    end

    #: (Hash[Symbol, untyped], Spinel, Rubygem) -> Integer
    def dynamic(opts, spinel, gem)
      classes = gem.classes
      raise Error, "#{gem.spec.full_name} defines no class or module in its own files" if classes.empty?
      puts "classes: #{classes.map(&:path).join(' ')}"
      dir = Dynamic.write(gem, opts[:name], opts[:out_dir], license: opts[:license] || gem.spec.license || "MIT", spinel:)
      puts "wrote #{dir}"
      0
    end

    #: (untyped, String) -> Rubygem
    def rubygem(gems, name)
      Rubygem.new(gems.find_by_name(name))
    rescue Gem::MissingSpecError
      raise Error, "gem #{name} is not installed"
    end

    # Copies each of +dirs+ to `<dest>/<i>` and returns +dest+, or nil when +dirs+ is empty.
    #: (Array[String], String) -> String?
    def stage(dirs, dest)
      return nil if dirs.empty?
      FileUtils.mkdir_p(dest)
      dirs.each_with_index { |d, i| FileUtils.cp_r(d, File.join(dest, i.to_s)) }
      dest
    end

    # The kernel of +gem+: its `require` and, with +classes+, the bridge for them, with the mailbox when
    # +threads+.
    #: (Rubygem, Array[Klass], ?threads: bool) -> String
    def kernel_source(gem, classes, threads: false)
      ["require #{gem.feature.inspect}\n", *(Proxy.bridge(classes, threads:) unless classes.empty?)].join("\n")
    end

    # +lib+ with the entries whose types cross the contract, named on stdout. Each other entry is
    # named on stderr unless +lib.classes+ holds its module, which the VM then calls it through.
    #: (Library, Rubygem) -> Library
    def carried(lib, gem)
      kept, left = lib.entries.partition { Glue.carries?(_1) }
      left.reject { |e| lib.classes.any? { _1.path == e.mod } }.each do |e|
        warn "left out #{e.mod}.#{e.name}: spinel types it (#{e.params.join(', ')}) -> #{e.ret}, which crosses no contract; give its RBS signature with --rbs DIR"
      end
      raise Error, "no module method of #{gem.spec.full_name} crosses the contract; give their RBS signatures with --rbs DIR" if kept.empty? && lib.classes.empty?
      puts "entries: #{kept.map { "#{_1.mod}.#{_1.name}" }.join(' ')}" unless kept.empty?
      lib.with(entries: kept)
    end

    # Compiles +entries+; when +auto+, an entry spinel refuses for changing its argument is left out,
    # and named on stderr unless +classes+ holds its module.
    #: (Spinel, String, Array[String], bool, **untyped) -> Library
    def compile(spinel, kernel, entries, auto, **opts)
      spinel.compile(kernel, entries, **opts)
    rescue Error => e
      bad = e.message[/--ext: (\S+) mutates its parameter/, 1]
      classes = opts.fetch(:classes, [])
      raise unless auto && entries.include?(bad) && (entries != [bad] || !classes.empty?)
      warn "left out #{bad}: spinel refuses it for changing its argument" unless classes.any? { _1.path == bad.rpartition(".").first }
      compile(spinel, kernel, entries - [bad], auto, **opts)
    end
  end
end
