module SpinelMrbgem
  # `spinel-mrbgem <kernel.rb> <Mod.method>... [-o name] [-d out_dir] [--license id]
  #  [--no-vm] [--workers k] [--glue file.rb]`
  module CLI
    module_function

    USAGE = "usage: spinel-mrbgem <kernel.rb> <Mod.method>... [-o name] [-d out_dir] [--license id] " \
            "[--no-vm] [--workers k] [--glue file.rb]".freeze

    #: (Array[String], ?spinel: Spinel) -> Integer
    def run(argv, spinel: Spinel.new)
      opts = parse(argv)
      raise Error, "--glue #{opts[:glue]} is not a file" if opts[:glue] && !File.file?(opts[:glue])
      lib = spinel.compile(opts[:kernel], opts[:entries], name: opts[:name])
      Dir.mktmpdir { |tmp| Mrbgem.generate(lib, tmp, **opts.slice(:vm, :workers)) }
      dir = Mrbgem.write(lib, opts[:kernel], opts[:out_dir], spinel:, **opts.slice(:license, :vm, :workers, :glue))
      puts "wrote #{dir} (#{lib.entries.length} entries)"
      0
    end

    #: (Array[String]) -> { kernel: String, entries: Array[String], name: String, out_dir: String, license: String, vm: bool, workers: Integer, glue: String? }
    def parse(argv)
      flags = { "-o" => :name, "-d" => :out_dir, "--license" => :license, "--workers" => :workers, "--glue" => :glue }
      switches = { "--no-vm" => [:vm, false] }
      opts = { out_dir: ".", license: "MIT", vm: true, workers: nil, glue: nil }
      words = []
      args = argv.dup
      while (arg = args.shift)
        next opts.store(*switches[arg]) if switches.key?(arg)
        raise Error, "unknown option #{arg}\n#{USAGE}" if arg.start_with?("-") && !flags.key?(arg)
        next words << arg unless flags.key?(arg)
        opts[flags[arg]] = args.shift or raise Error, "#{arg} needs a value\n#{USAGE}"
      end
      kernel, *entries = words
      raise Error, USAGE if kernel.nil? || entries.empty?
      bad = entries.grep_v(/\A[A-Z]\w*\.\w+[?!]?\z/)
      raise Error, "entries must be Module.method: #{bad.join(', ')}" unless bad.empty?
      twice = entries.tally.select { |_, n| n > 1 }.keys
      raise Error, "entries listed more than once: #{twice.join(', ')}" unless twice.empty?
      opts[:name] ||= File.basename(kernel, ".rb")
      raise Error, "#{opts[:name]} must be a C identifier" unless opts[:name].match?(/\A[A-Za-z_]\w*\z/)
      opts[:workers] = workers(opts)
      opts.merge(kernel:, entries:)
    end

    # The worker count: as given, else 1 when the VM is off, else 0.
    #: (Hash[Symbol, untyped]) -> Integer
    def workers(opts)
      return (opts[:vm] ? 0 : 1) unless opts[:workers]
      raise Error, "--workers takes a count: #{opts[:workers]}" unless opts[:workers].match?(/\A\d+\z/)
      count = Integer(opts[:workers])
      raise Error, "--no-vm needs --workers 1 or more" if !opts[:vm] && count.zero?
      count
    end
  end
end
