# spinel-mrbgem

spinel-mrbgem packs a Ruby kernel compiled by [spinel](https://github.com/matz/spinel) as a
PicoRuby mrbgem, so the kernel's methods run as native code. The gem runs on both PicoRuby VMs:
mruby (`conf.picoruby`) and mruby/c (`conf.femtoruby`).

spinel-mrbgem uses spinel's library output (`--ext-init`, `--ext-entry`, `--emit-symbol-map`,
`--print-build`) and adds what PicoRuby needs:

- **VM bindings**: each entry becomes a module method on the mruby and mruby/c VMs.
- **Typed C entries**: `int calc_Calc_add(intptr_t a0, intptr_t a1, intptr_t *ret)`, using plain C types only.
  The bindings call these, and so can C code in the same build.
- **Build settings**: the runtime defines, cflags and libraries spinel reports, plus the kernel's
  `ffi_lib` / `ffi_cflags`, go into the gem's build.

## Choosing between picoruby-aot and spinel-mrbgem

| Need | Use |
|---|---|
| Speed up a gem on the mruby VM | picoruby-aot (`spec.aot = true`, or `g.aot = true` in your build_config) |
| Run a kernel fully native, as spinel compiles it | spinel-mrbgem |
| Speed up code on the mruby/c VM | spinel-mrbgem |
| Call a kernel from C | spinel-mrbgem (typed entries) |
| Run a rubygem's classes and methods natively | spinel-mrbgem (`--gem`) |
| Run a rubygem that spinel refuses on the host build | spinel-mrbgem (`--gem --dynamic`) |
| Run a kernel on another core | picoruby-multicore (`spec.kernel`) |
| A CRuby extension | `spinel --ext cruby` / `spin ext` |

Start with picoruby-aot. Its methods stay ordinary VM methods that take and return VM
objects, and it needs no extra build step. Use spinel-mrbgem for a kernel whose picoruby-aot
time you have measured and found too slow.

## Requirements

- Ruby 3.2 or later.
- spinel from [matz/spinel](https://github.com/matz/spinel) at the commit in `spinel.pin`, built
  (`make deps && make`). spinel-mrbgem finds it through `SPINEL` or `PATH`, and so does the PicoRuby
  build of the gem.

## Usage

```sh
ruby spinel-mrbgem.rb kernel.rb Calc.add Calc.greet -o calc -d build
```

- **Arguments**: the kernel files, then each exported method as `Module.method`. Several kernel files
  compile as one program, each loaded by its file name, so their file names differ.
- **`-o NAME`**: the gem name (`picoruby-NAME`) and the C prefix. The default is the first kernel's basename.
- **`-d DIR`**: the output directory. The default is `.`.
- **`--rbs DIR`**: a directory of RBS signatures for the kernel's methods. Repeat it for more directories.
- **`--license ID`**: `spec.license`. The default is `MIT`.

### The kernel

A kernel is a module of `def self.` methods, each typed with an inline `#:` RBS comment:

```ruby
module Calc
  #: (Integer, Integer) -> Integer
  def self.add(a, b) = a + b

  #: (String) -> String
  def self.greet(name) = "hi, " + name
end
```

Entries cross the contract in these types:

| RBS | C contract | spinel |
|---|---|---|
| `Integer` | `intptr_t` | `sp_int` |
| `Float` | `double` | `sp_float` |
| `bool` | `bool` | `sp_bool` |
| `String` | `const char *s, size_t n` | `sp_String *` |
| `void` / `nil` (return) | none | `void` |

An entry typed `-> Integer` or `-> Float` may return a value spinel can only prove maybe-nil, such
as an Array element (`sp_oint` / `sp_ofloat`). It crosses as `intptr_t` / `double`, and a `nil`
raises `TypeError`. spinel gives `Integer?` and `Float?` the same C types, so a return typed
`Integer?` or `Float?` raises `TypeError` on `nil` too: the typed entries carry no `nil`.

The kernel calls C through spinel's FFI (`ffi_func`, see spinel's `docs/FFI.md`) and uses spin
packages through `require` (`base64`, `json`, `strscan`, ...). spinel-mrbgem carries what spinel's build
needs into the gem:

- **Compile flags** (`ffi_cflags` and spinel's own): `-I` and `-D` go to the gem's include paths
  and defines, and the rest to its flags.
- **Libraries** (`ffi_lib` and spinel's own): added to the build's linker libraries. Every binary
  the PicoRuby build links gets them, and they appear in `libmruby.flags.mak`.
- **Packages**: each package's C source is generated into `gen/src/` and built for the target.

```ruby
module Hw
  ffi_lib "hw"
  ffi_cflags "-I/opt/hw/include"
  ffi_cflags "-DHW_BOARD=3"
  ffi_func :hw_scale, [:long], :long
end

module Native
  #: (Integer) -> Integer
  def self.mag(n) = Hw.hw_scale(n)
end
```

Set the library's directory in your build_config with `conf.linker.library_paths << "/opt/hw/lib"`.
A firmware that links `libmruby.a` with its own build system links the library there.

The gem's `kernel/` holds the Ruby files spinel loads and each directory under the kernel's directory
that an `-I` or `-L` flag names, at the same relative path, so `File.expand_path("hw", __dir__)`
resolves in `kernel/` too. The `--rbs` directories go to `kernel/sig/`.

### A rubygem

```sh
ruby spinel-mrbgem.rb --gem base64 -d build
```

`--gem NAME` takes the place of the kernel file. The kernel is a `require` of the installed gem `NAME`
(`require "a/b"` for a gem named `a-b` without an `a-b.rb`), and spinel compiles the gem with its
runtime dependencies. A default gem of Ruby is refused.

When spinel refuses the gem's code, the result depends on the refusal. With no entries listed, a module
method that spinel refuses for changing its argument is left out with a warning, and the generation goes
on. Any other refusal stops spinel-mrbgem with the spinel command and its output.

The VM gets the gem's classes and modules, and a program uses them as it does in CRuby:

```ruby
c = Tally::Counter.new("c", start: 5)
c.bump(2).label(":")                 # => "c:7"
c.steps(3) { |x| x * 10 }            # mruby only
Tally::Util.pairs({ "a" => 1 })      # => ["a=1"]
```

- **Classes**: each class and module defined in the gem's files that a constant reaches from a
  top-level module the `require` defines, with the same name, namespace and superclass. Their methods
  are the public methods spinel's `--ext-class` table lists, singleton and instance, `new` and the
  `attr_*` methods among them; a method takes optional arguments and keywords as in the gem.
- **Values**: `nil`, `true`, `false`, Integer, Float, Symbol and String cross as themselves, Array and
  Hash element by element, and an object of a class of the gem as that object. A String argument the
  method changes in place is changed in the caller too.
- **Exceptions**: a raise in the gem raises the gem's exception class. The superclass of its VM class is
  the gem's superclass when the gem defines it, else the VM's builtin class of the superclass's name, else
  `StandardError`. An exception the block raises reaches the gem with its message, as an exception of its
  class or of the nearest superclass that is a class of the gem or a builtin exception class. It reaches
  the caller as itself while it is among the last 64 that blocks raised, and after that as a new exception
  of its class and message.
- **Blocks**: on mruby, a method yields to the caller's block, and the gem can keep the block and call it
  later, from its threads too. Every block runs on the VM's thread:
  - In a gem that starts threads, each call from the VM runs on one thread of the gem that stands for the
    VM, and a call a block makes runs on the thread that called the block. The VM's thread waits for the
    call and meanwhile runs the blocks the gem's threads call.
  - A block that a thread calls while the VM is outside every call into the gem runs during the VM's next
    call into the gem.
  - A `break` or `return` in a block passes through the gem as an exception of class `Exception`, which
    the gem's `rescue Exception` catches.
  - A call whose thread ends before the call returns raises `ThreadError`.
  - An exception that a thread of the gem raises into the VM's thread while it waits reaches the VM once
    the call returns.

  On mruby/c, a call with a block raises `NotImplementedError`.
- **Typed entries**: the module methods whose arguments and return are Integer, Float, bool or String
  are typed entries too, which skip the conversion. List them as for a kernel, or list none to take
  the gem's: the public singleton methods of its top-level modules whose parameters are all required
  positional ones, less the ones spinel refuses for changing an argument and the ones that cross no
  contract. spinel types them from the `sig/` of the gem and of its dependencies, and from each
  `--rbs DIR`.
- **Defaults**: `-o` is the gem's name with each `-` as `_`, and `--license` is the gem's license.

The gem's `kernel/` holds `<name>.rb` with the `require` and the bridge class through which the VM
reaches the gem's classes, the gem's files that spinel loads in `load_path/<i>/` (one directory for
each require path of the gem and its dependencies), and the signatures in `sig/`. The build generates
`src/proxy.c`, which defines the VM's classes.

### A rubygem that spinel refuses

```sh
SPINEL=/path/to/spinel ruby spinel-mrbgem.rb --gem rubicure --dynamic -d build
```

`--gem NAME --dynamic` takes a gem whose code spinel refuses (`autoload`, `method_missing`,
`define_method`, ...). The gem runs unmodified under Fluxpinel, spinel's interpreter, which the gem
links into the PicoRuby host binary. The VM gets the same classes and modules as `--gem NAME`, and a
program uses them in the same way:

```ruby
Rubicure::Girl.sleep_sec = 0
p Cure.peace.name
```

- **Requirements**: `SPINEL` names a spinel checkout whose `fluxpinel` has embed mode
  (`fluxpinel/src/fluxpinel_embed.h`) and is built (`make -C fluxpinel`). The PicoRuby build is a host
  build (POSIX), and the gem runs `make host-lib` in that `fluxpinel` when it is built.
- **Classes**: the VM's classes are those of `--gem NAME`. Each defines the public instance and singleton
  methods that CRuby has after it requires the gem, less the ones `Object`, `Kernel` and `BasicObject`
  own, so a method that `require` defines with `define_method` is among them. A call to any other method,
  and `respond_to?` of it, goes to the gem's own `method_missing` and `respond_to_missing?`.
- **Values**: as for `--gem NAME`; an object is converted by its class's name first, so an object of a
  gem's class derived from `Hash` or `Array` crosses as that object.
- **Blocks**: on mruby, a block runs on the VM's thread; one that a thread of the gem calls raises
  `ThreadError`. On mruby/c, a call with a block raises `NotImplementedError`, and `method_missing` works
  but `respond_to?` does not ask `respond_to_missing?`.
- **Output**: Fluxpinel's `$stdout` is flushed when a call into the gem returns and before a block runs, so
  the output of the gem and of the VM stay in order.
- **No typed entries**: `Module.method` arguments and `--rbs` are refused.
- **PicoRuby build**: `conf.picoruby(alloc_estalloc: false)` and `conf.femtoruby(alloc_libc: false)`, so the
  VM leaves libc's allocation to Fluxpinel. Values cross as the VM's own classes, so a program that calls
  `Array#count` on a result needs `mruby-enum-ext` in the build.
- **One `--dynamic` gem**: a build links one `--dynamic` gem.

The gem's `kernel/load_path/<i>/` holds the whole directory of the gem and of each of its dependencies,
except a dependency of which spinel has a package (`packages/<name>`). The binary reads those directories,
and spinel's `packages/`, from where they are when the gem is built. `dynamic.json` holds the feature, the
require paths, the classes and their methods. The build writes `gen/<name>_kernel.rb`, the bridge class
through which the VM reaches the gem's objects, builds it with Fluxpinel into `gen/host/embed.o`, and
generates `src/proxy.c` and `src/binding.c`. The gem's init starts Fluxpinel with
`--disable=frozen-string-literal` and a `-I` for each require path, and the gem's end ends it.

`examples/rubicure` runs rubicure 4.2.3 this way. `Gemfile.lock` pins it and its dependencies; install them into
the directory that git ignores, then generate the gem:

```sh
cd examples/rubicure
GEM_HOME=$PWD/gem_home GEM_PATH=$PWD/gem_home bundle install
GEM_HOME=$PWD/gem_home GEM_PATH=$PWD/gem_home SPINEL=/path/to/spinel ruby ../../spinel-mrbgem.rb --gem rubicure --dynamic -d build
```

Build it into PicoRuby as above. `prog.rb` runs on mruby and, after `require "rubicure"`, on mruby/c; `prog.out` is its output.

### The gem

```
picoruby-calc/
  mrbgem.rake
  kernel/                 the kernel's files
  spinel_mrbgem/          a copy of spinel-mrbgem
  mrblib/calc.rb          the kernel's modules
  src/.keep               an empty file
```

The gem's build runs spinel with the build's C compiler and generates the C into
`build/<target>/mrbgems/picoruby-calc/gen/`:

```
include/spinel_mrbgem/calc.h  the C contract
src/binding.c                 mruby and mruby/c methods
src/calc_glue.c               typed entries
src/calc_spinel.c/.h          spinel's output
src/*.c, *.h                  spinel's runtime and the kernel's packages
```

A generated file is rewritten only when its bytes differ, so an unchanged kernel recompiles nothing.

Add it to your build_config:

```ruby
conf.gem gemdir: "/path/to/build/picoruby-calc"
```

On mruby, `Calc.add(2, 3)` works as soon as the VM starts. On mruby/c, call
`require "calc"` first; this needs `picoruby-require`.

The build links the gem's objects into one object, `build/<target>/mrbgems/picoruby-calc/calc_sealed.o`,
whose only global symbols are the VM's init of the gem and the C contract below. Each gem so holds its own
copy of spinel's runtime, and a build links several spinel-mrbgem gems. Each copy adds the runtime's size
to the image; kernels that ship together share one copy when they are one gem's kernel files.

`examples/accumulator` is a kernel with state, a PicoRuby program (`prog.rb`) and a C program
(`main.c`) that calls the kernel through its typed entries. `test_example_integration.rb` builds
them for both VMs and for a newlib board on `qemu-arm`, and checks their output.

### Errors

When the kernel raises, the VM raises the same class name if that class exists, and
`RuntimeError` otherwise. The message is the kernel's. Arguments of the wrong type raise
`TypeError`: an `Integer` parameter takes an Integer only, and a `Float` parameter takes a Float
or an Integer. An Integer that `intptr_t` or the VM's Integer cannot hold raises `RangeError`.

## The C contract

`include/spinel_mrbgem/calc.h` uses plain C types only. It includes only `<stdbool.h>`, `<stddef.h>` and
`<stdint.h>`, so it works next to any VM's headers. A C caller outside the VM adds
`build/<target>/mrbgems/picoruby-calc/gen/include` to its include path.

```c
void calc_init(void);                       /* call once before any entry */
const char *calc_error_class(void);         /* the class the last call raised, or "" */
const char *calc_error_message(void);       /* the message the last call raised, or "" */

int calc_Calc_add(intptr_t a0, intptr_t a1, intptr_t *ret);
int calc_Calc_greet(const char *s0, size_t n0, const char **ret, size_t *ret_len);
```

- **Names**: the C name is `<name>_<Module>_<method>`. A trailing `?` becomes `_p`.
- **Typed entries**: return `0` on success and `1` when the kernel raised. They write the result
  through `ret`. A returned string stays valid until the next call into the library.
- **One caller at a time**: the VM and C code call the gem's one copy of its kernel and spinel's runtime,
  which holds its heap, GC and exception state once.

## The Ruby API

Another tool builds its own C over a kernel with `lib/spinel_mrbgem`:

| Call | Gives |
|---|---|
| `SpinelMrbgem::Spinel.new.compile(kernel, entries, name:, cc:, includes:, rbs:, classes:)` | the `SpinelMrbgem::Library`: the kernel compiled for the C compiler `cc`, its entries and build settings; a `require` also resolves in each directory of `includes`, `rbs` is a directory of RBS signatures, and spinel exports `classes` (each a `SpinelMrbgem::Klass`) through the bridge the kernel holds |
| `SpinelMrbgem::Spinel.new.threads?(kernel, name:, classes:, includes:, rbs:)` | whether that library starts threads |
| `SpinelMrbgem::Mrbgem.generate(lib, dir)` | the C tree above, in `dir` |
| `SpinelMrbgem::Mrbgem.machine_flags(build)` | the `-m` flags (without `-mllvm`) and the `--target=` flag of an mruby build's compiler flags |
| `SpinelMrbgem::Mrbgem.target_cc(build)` | the `cc:` for an mruby build: its C compiler with those flags |
| `SpinelMrbgem::Mrbgem.compile_flags(lib, dir)` | the defines, include paths and flags that compile that C |
| `SpinelMrbgem::Mrbgem.add_flags(cc, lib, dir)` | the mruby compiler `cc` with those added, a newlib library's layer ahead of its own include paths |
| `SpinelMrbgem::Mrbgem.link(spec, lib, stub)` | the libraries and linker flags of `spec`'s build, and the newlib stub archive from the object `stub`, which the caller's compile rule builds from `dir/src/newlib/sp_newlib.c` |
| `SpinelMrbgem::Glue.types(entry)`, `SpinelMrbgem::Glue.signature(entry)` | an entry's argument and return types, and its RBS method type such as `(Integer, Integer) -> Integer` |
| `SpinelMrbgem::Glue.carries?(entry)` | whether each argument and the return of an entry cross the contract |
| `SpinelMrbgem::Rubygem.new(spec)` | an installed gem: `includes` (its and its dependencies' require paths), `feature` (what `require` loads it by), `sigs` (their `sig/` directories), `entries` (its module methods, as `--gem` takes them) and `classes` (its classes and modules) |
| `SpinelMrbgem::Proxy.bridge(classes, threads:)`, `SpinelMrbgem::Proxy.render(lib)` | the bridge class's Ruby source for a kernel, with the mailbox of a library that starts threads when `threads`, and `proxy.c`, the VM's classes over `lib.classes` |

Each of `lib.entries` has `mod`, `name` and `func`; its typed entry is `<lib.name>_<func>`.

## Boards with newlib

The board build's C compiler decides it; there is nothing to pass. When that compiler is a newlib
compiler, spinel's `--print-build` reports the newlib build, and the gem's build copies spinel's
`lib/newlib` into `gen/src/newlib`. With a host compiler, spinel emits C for the host's 64-bit Integer
and accepts programs that use `Thread`, `Mutex`, `Queue` or `ConditionVariable`, which newlib cannot run.

For a newlib compiler the gem's build:

- puts `gen/src/newlib` first on the include path;
- defines what `--print-build` reports (`SP_NO_DIRENT` where the compiler has no `<dirent.h>`);
- force-includes `sp_newlib_config.h`, which turns off signal handlers and sizes the runtime's tables and
  first GC trigger for a small heap;
- archives spinel's stubs for the calls newlib leaves to the board as `lib/libspinel_newlib.a`, beside
  `libmruby.a`.

The firmware links `libmruby.a` only, with `--gc-sections`:

```sh
arm-none-eabi-gcc ... -Wl,--gc-sections main.c build/board/lib/libmruby.a -lc -lm
```

A kernel that reaches a call the board leaves out also needs `libspinel_newlib.a`, which goes last, after
`libmruby.a`, the C library and every library of the board or its SDK:

```sh
arm-none-eabi-gcc ... main.c build/board/lib/libmruby.a -lc -lm build/board/lib/libspinel_newlib.a
```

In an ESP-IDF project, append it to `CMAKE_CXX_STANDARD_LIBRARIES` in the project's `CMakeLists.txt`.
spinel's `docs/newlib.md` describes the settings, the stubs and how to override them.

## Development

```sh
bundle install
bundle exec rake test
```

The integration tests run when their tools are present:

| Test | Needs |
|---|---|
| `test_spinel_integration.rb` | spinel (`SPINEL` or `PATH`); the board compiler test also `arm-none-eabi-gcc` |
| `test_call_integration.rb` | spinel, `cc` |
| `test_newlib_integration.rb` | spinel, `arm-none-eabi-gcc`; the board run also `qemu-arm` |
| `test_picoruby_integration.rb` | spinel, `cc`, a PicoRuby checkout in `PICORUBY_ROOT` |
| `test_dynamic_integration.rb` | `FLUXPINEL_SPINEL` (a built spinel whose `fluxpinel` has `src/fluxpinel_embed.h`), `cc`, `PICORUBY_ROOT` |
| `test_rubicure_integration.rb` | `FLUXPINEL_SPINEL`, `cc`, `PICORUBY_ROOT`, and the gems of `examples/rubicure` installed in its `gem_home` |
| `test_example_integration.rb` | spinel, `cc`, `PICORUBY_ROOT`; the board build also `arm-none-eabi-gcc` with newlib, and the board run `qemu-arm` |

`qemu-arm` runs on a Linux host only.

`rakelib/spinel.rake` tracks `spinel.pin`:

- `rake spinel:latest` prints matz/spinel's master.
- `rake spinel:check_pin[ref]` clones matz/spinel at `ref` and runs the suite against it.
- `rake spinel:bump_pin[ref]` writes `ref` to `spinel.pin` after the suite passes.
