# spinel-mrbgem

spinel-mrbgem packs a Ruby kernel compiled by [spinel](https://github.com/matz/spinel) as a
PicoRuby mrbgem. The gem runs on both PicoRuby VMs: mruby (`conf.picoruby`)
and mruby/c (`conf.femtoruby`). It also gives the kernel a plain C contract, so C code
and callers with no Ruby VM can call it too.

spinel-mrbgem uses spinel's library output (`--ext-init`, `--ext-entry`, `--emit-symbol-map`,
`--print-build`) and adds what PicoRuby needs:

- **VM bindings**: each entry becomes a module method on the mruby and mruby/c VMs.
- **Typed C entries**: `int calc_Calc_add(intptr_t a0, intptr_t a1, intptr_t *ret)`, using plain C types only.
- **Glue**: another gem's C over the typed entries, such as picoruby-multicore's kernel table.
- **Build settings**: the runtime defines, cflags and libraries spinel reports, plus the kernel's
  `ffi_lib` / `ffi_cflags`, go into the gem's build.

## Choosing between picoruby-aot and spinel-mrbgem

| Need | Use |
|---|---|
| Speed up a gem on the mruby VM | picoruby-aot (`spec.aot = true`, or `g.aot = true` in your build_config) |
| Run a kernel fully native, as spinel compiles it | spinel-mrbgem |
| Speed up code on the mruby/c VM | spinel-mrbgem |
| Call a kernel from C | spinel-mrbgem (typed entries) |
| Call a kernel from a core with no VM | spinel-mrbgem with picoruby-multicore's glue |
| A CRuby extension | `spinel --ext cruby` / `spin ext` |

Start with picoruby-aot. Its methods stay ordinary VM methods that take and return VM
objects, and it needs no extra build step. Use spinel-mrbgem for a kernel whose picoruby-aot
time you have measured and found too slow.

## Requirements

- Ruby 3.2 or later.
- spinel from [matz/spinel](https://github.com/matz/spinel) at the commit in `spinel.pin`, built
  (`make deps && make`). spinel-mrbgem finds it through `SPINEL` or `PATH`, and the gem needs it again
  when it is built: the gem compiles the kernel for the C compiler of each build.

## Usage

```sh
ruby spinel-mrbgem.rb kernel.rb Calc.add Calc.greet -o calc -d build
```

- **Arguments**: the kernel file, then each exported method as `Module.method`.
- **`-o NAME`**: the gem name (`picoruby-NAME`) and the C prefix. The default is the kernel's basename.
- **`-d DIR`**: the output directory. The default is `.`.
- **`--license ID`**: `spec.license`. The default is `MIT`.
- **`--workers K`**, **`--no-vm`**: the callers outside the VM (see
  [Callers and instances](#callers-and-instances)).
- **`--glue FILE`**: C that another gem adds over the typed entries (see [Glue](#glue)).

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
resolves in `kernel/` too.

### The gem

```
picoruby-calc/
  mrbgem.rake
  kernel/                 the kernel's files
  spinel_mrbgem/                a copy of spinel-mrbgem
  glue/                   a copy of the --glue file
  mrblib/calc.rb          the kernel's modules
  src/.keep               an empty file
```

The gem's build runs spinel with the build's C compiler and generates the C into
`build/<target>/mrbgems/picoruby-calc/gen/`:

```
include/spinel_mrbgem/calc.h  the C contract
src/binding.c           mruby and mruby/c methods
src/calc_glue.c         typed entries
src/calc_spinel.c/.h    spinel's output
src/*.c, *.h            spinel's runtime and the kernel's packages
src/instances/          the glue and exported names of each sealed instance
src/glue/               the C the --glue file writes
```

A generated file is rewritten only when its bytes differ, so an unchanged kernel recompiles nothing.

Add it to your build_config:

```ruby
conf.gem gemdir: "/path/to/build/picoruby-calc"
```

On mruby, `Calc.add(2, 3)` works as soon as the VM starts. On mruby/c, call
`require "calc"` first; this needs `picoruby-require`.

A build links one spinel-mrbgem gem: spinel's runtime serves one compiled program, and each kernel
is its own program. Put all of a build's kernels into one kernel file (a top file can
`require_relative` the others). A second spinel-mrbgem gem stops the build with both gem names.

### Callers and instances

spinel's runtime holds its heap, GC and exception state once per copy, so one copy serves one
caller at a time. A caller is a core, a thread or a preemptive task; the VM is one caller, since
it runs its own tasks one at a time. The gem holds one instance (a copy of the kernel and the
runtime) per caller, chosen when the gem is generated:

| Option | Instances |
|---|---|
| none | one, for the VM |
| `--workers K` | one for the VM, plus one per worker `k` = 1..K |
| `--no-vm` | no VM methods and no VM instance; implies `--workers 1` when no count is given |

Each instance runs on its own: callers of different instances run the kernel at the same time.
Worker `k`'s entries are `<name>_w<k>_*`. Each instance belongs to one caller; that caller runs
its `init`.

The first instance builds from `gen/src/` as the gem's own code. Each further one compiles the same
sources into its own objects with `-fno-common`, links them into one relocatable object, and keeps
only its own entries global (`objcopy --keep-global-symbols` with GNU tools,
`-exported_symbols_list` with Apple's linker). Each instance adds another copy of the kernel and
the runtime to the code and static RAM.

`examples/accumulator` is a kernel with state, a C program (`main.c`) that runs its VM instance and
its worker instance side by side, and a PicoRuby program (`prog.rb`). `test_example_integration.rb`
builds them for both VMs and for a newlib board on `qemu-arm`, and checks their output.

### Glue

`--glue FILE` puts a copy of a Ruby file into the gem. At each build, after generating the C, the
gem evaluates the file and calls the value of its last expression with
`call(spec, lib, instances, dir)`:

- `spec`: the gem's `MRuby::Gem::Specification`, for settings such as `spec.add_dependency`.
- `lib`: the `SpinelMrbgem::Library`. Each of `lib.entries` has `mod`, `name` and `func`; the typed entry
  of instance `inst` is `<inst.api>_<func>`. `SpinelMrbgem::Glue.types(entry)` gives its argument and
  return `SpinelMrbgem::Type`s, and `SpinelMrbgem::Glue.signature(entry)` its RBS method type, such as
  `(Integer, Integer) -> Integer`.
- `instances`: the `SpinelMrbgem::Instance`s, each with `api` (the C prefix) and `worker` (`k`, or `nil`
  for the VM's).
- `dir`: the directory to write C files into. The gem compiles each one as its own object, outside
  the sealed instances.

picoruby-multicore's glue gives worker 1 the kernel table its other core looks kernels up in:

```sh
ruby spinel-mrbgem.rb kernel.rb Calc.add -o calc --workers 1 --glue /path/to/picoruby-multicore/spinel_mrbgem/glue.rb
```

```ruby
Calc.add(2, 3)                 # the VM instance
Multicore.run(:add, 2, 3)      # the worker instance, on the other core
```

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

- **Names**: the C name is `<name>_<Module>_<method>` for the VM instance and
  `<name>_w<k>_<Module>_<method>` for worker `k`. A trailing `?` becomes `_p`.
- **Typed entries**: return `0` on success and `1` when the kernel raised. They write the result
  through `ret`. A returned string stays valid until the next call into the library.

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
| `test_spinel_integration.rb` | spinel (`SPINEL` or `PATH`) |
| `test_call_integration.rb` | spinel, `cc` |
| `test_newlib_integration.rb` | spinel, `arm-none-eabi-gcc`; the board run also `qemu-arm` |
| `test_picoruby_integration.rb` | spinel, `cc`, a PicoRuby checkout in `PICORUBY_ROOT` |
| `test_example_integration.rb` | spinel, `cc`, `PICORUBY_ROOT`; the board build also `arm-none-eabi-gcc` with newlib, and the board run `qemu-arm` |

`rakelib/spinel.rake` tracks `spinel.pin`:

- `rake spinel:latest` prints matz/spinel's master.
- `rake spinel:check_pin[ref]` clones matz/spinel at `ref` and runs the suite against it.
- `rake spinel:bump_pin[ref]` writes `ref` to `spinel.pin` after the suite passes.
