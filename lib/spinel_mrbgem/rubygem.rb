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
    def entries
      own = spec.full_require_paths.select { File.directory?(_1) }.map { File.realpath(_1) }
      out, err, status = Open3.capture3(RbConfig.ruby, *includes.flat_map { ["-I", _1] }, "-e", ENTRIES, feature, *own)
      raise Error, "ruby could not require #{feature}:\n#{err}" unless status.success?
      out.lines(chomp: true)
    end

    private

    #: (?Gem::Specification, ?Hash[String, bool]) -> Array[Gem::Specification]
    def specs(from = spec, seen = {})
      return [] if seen[from.name] || from.default_gem?
      seen[from.name] = true
      [from, *from.runtime_dependencies.flat_map { specs(_1.to_spec, seen) }]
    end
  end
end
