require "open3"
require "rbconfig"

module SpinelMrbgem
  # An installed rubygem as spinel compiles it: the directories its `require`s resolve in, the
  # feature that loads it and its RBS signatures, with those of its runtime dependencies.
  class Rubygem
    ENTRIES = <<~'RUBY'.freeze
      feature, *roots = ARGV
      before = Object.constants
      require feature
      (Object.constants - before).sort.each do |c|
        mod = Object.const_get(c)
        next unless mod.is_a?(Module)
        mod.singleton_class.public_instance_methods(false).sort.each do |name|
          method = mod.method(name)
          file = method.source_location&.first
          next unless file && File.file?(file) && roots.any? { File.realpath(file).start_with?("#{_1}/") }
          puts "#{c}.#{name}" if name.match?(/\A\w+[?!]?\z/) && method.parameters.all? { |kind, _| kind == :req }
        end
      end
    RUBY

    WALK = <<~'RUBY'.freeze
      feature, *roots = ARGV
      own = ->(loc) { loc && File.file?(loc[0]) && roots.any? { File.realpath(loc[0]).start_with?("#{_1}/") } }
      before = Object.constants
      require feature
      found = {}
      walk = lambda do |mod|
        found[mod] = true
        mod.constants(false).sort.each do |c|
          next if mod.autoload?(c) || !own.(mod.const_source_location(c))
          value = mod.const_get(c, false)
          walk.(value) if value.is_a?(Module) && value.name == "#{mod.name}::#{c}"
        end
      end
      (Object.constants - before).sort.each do |c|
        value = Object.const_get(c)
        walk.(value) if value.is_a?(Module) && own.(Object.const_source_location(c))
      end
    RUBY

    CLASSES = (WALK + <<~'RUBY').freeze
      found.each_key do |mod|
        kind = !mod.is_a?(Class) ? "module" : mod <= Exception ? "exception" : "class"
        sup = mod.is_a?(Class) && (found.key?(mod.superclass) || kind == "exception") ? mod.superclass.name : "-"
        puts [mod.name, kind, sup].join(" ")
      end
    RUBY

    MEMBERS = (WALK + <<~'RUBY').freeze
      plain = %r{\A[A-Za-z_]\w*[?!=]?\z|\A(?:\[\]=?|<=>|===?|=~|!=|!~|<<|>>|<=|>=|\*\*|[-+*/%<>!~^&|]|[+-]@)\z}
      universal = [Object, Kernel, BasicObject]
      left = %i[method_missing respond_to_missing? initialize initialize_copy new allocate]
      found.each_key do |mod|
        next if mod.is_a?(Class) && mod <= Exception
        inst = mod.is_a?(Class) ? mod.public_instance_methods(true).reject { universal.include?(mod.instance_method(_1).owner) } : []
        sing = mod.singleton_class.public_instance_methods(true).reject { (universal + [Class, Module]).include?(mod.method(_1).owner) }
        { "i" => inst, "s" => sing }.each do |kind, names|
          (names - left).sort.each { puts [mod.name, kind, _1].join(" ") if _1.match?(plain) }
        end
      end
    RUBY

    attr_reader :spec

    # Takes the gem's Gem::Specification and refuses a default gem.
    #: (Gem::Specification) -> void
    def initialize(spec)
      raise Error, "#{spec.full_name} is a default gem of Ruby; spinel-mrbgem compiles a gem installed in its own directory" if spec.default_gem?
      @spec = spec
    end

    # The gem's require paths, then those of its runtime dependencies that are not default gems.
    #: () -> Array[String]
    def includes = specs.flat_map(&:full_require_paths).select { File.directory?(_1) }.uniq

    # The feature `require` loads the gem by: its name, or its name with each `-` as `/`.
    #: () -> String
    def feature
      names = [spec.name, spec.name.tr("-", "/")].uniq
      paths = spec.full_require_paths
      names.find { |n| paths.any? { File.file?(File.join(_1, "#{n}.rb")) } } or
        raise Error, "#{spec.full_name} has none of #{names.map { "#{_1}.rb" }.join(', ')} in #{paths.join(', ')}"
    end

    # The `sig/` directory of the gem and of each dependency that has one.
    #: () -> Array[String]
    def sigs = specs.map { File.join(_1.full_gem_path, "sig") }.select { File.directory?(_1) }

    # The gem's module methods (`Mod.method`) as CRuby has them once it requires the gem: the public
    # singleton methods, defined in the gem's own files, of each top-level module the require
    # defines, whose names C can carry and whose parameters are required positional ones.
    #: () -> Array[String]
    def entries = ruby(ENTRIES)

    # The classes and modules, defined in the gem's own files, that CRuby reaches by constant from
    # each top-level module the require defines; each namespace and superclass comes before what
    # it holds or derives. An exception class names its superclass whether or not the gem defines it.
    #: () -> Array[Klass]
    def classes
      list = ruby(CLASSES).map { |l| path, kind, sup = l.split(" "); Klass.new(path:, kind:, superclass: sup == "-" ? nil : sup) }
      ordered = []
      place = lambda do |k|
        return if ordered.include?(k)
        ns = k.path.rpartition("::").first
        [ns, k.superclass].each { |p| list.find { _1.path == p }&.then(&place) }
        ordered << k
      end
      list.each(&place)
      ordered
    end

    #: () -> Hash[String, Array[Array[String]]]
    def members
      table = Hash.new { |h, k| h[k] = [[], []] }
      ruby(MEMBERS).each do |line|
        path, kind, name = line.split(" ", 3)
        table[path][kind == "i" ? 0 : 1] << name
      end
      table
    end

    #: (String) -> Array[[String, Array[String]]]
    def dynamic_gems(packages)
      specs.reject { File.directory?(File.join(packages, _1.name)) }.map do |s|
        root = "#{s.full_gem_path}/"
        [s.full_gem_path, s.full_require_paths.select { File.directory?(_1) && "#{_1}/".start_with?(root) }.map { _1.delete_prefix(root) }]
      end
    end

    private

    # The lines +script+ prints when CRuby runs it on the gem's feature and its own require paths.
    #: (String) -> Array[String]
    def ruby(script)
      own = spec.full_require_paths.select { File.directory?(_1) }.map { File.realpath(_1) }
      out, err, status = Open3.capture3(RbConfig.ruby, *includes.flat_map { ["-I", _1] }, "-e", script, feature, *own)
      raise Error, "ruby could not require #{feature}:\n#{err}" unless status.success?
      out.lines(chomp: true)
    end

    #: (?Gem::Specification, ?Hash[String, bool]) -> Array[Gem::Specification]
    def specs(from = spec, seen = {})
      return [] if seen[from.name] || from.default_gem?
      seen[from.name] = true
      [from, *from.runtime_dependencies.flat_map { specs(_1.to_spec, seen) }]
    end
  end
end
