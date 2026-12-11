---
name: spinel-mrbgem-port
description: Use when asked whether an existing rubygem or a Ruby standard library can run on PicoRuby through spinel-mrbgem, and to carry it from that check to an mrbgem repository of its own.
---

# spinel-mrbgem-port: from a rubygem to an mrbgem repository

This skill checks whether spinel compiles a library, and carries a library that fits to its own
repository. Generating with `--gem`, building PicoRuby and comparing with CRuby are the steps of
`spinel-mrbgem-gem`; this skill calls them at step 3.

`LIB` is the rubygem. `FEATURE` is what `require` loads it by. `NAME` is the generated gem's name.
`WORK` is a directory outside every repository for the installed gems, the program and the logs.

Leave the library's files unmodified throughout.

## What a program decides and what you decide

The mrbgem itself comes from programs. `--gem` reads the gem's require paths, `sig/` and dependencies
from RubyGems, requires the gem under CRuby to list the classes and module methods its own files
define, writes the kernel (the `require` and the bridge class) from that list, and has spinel compile
it; spinel's type inference is part of its compiler. The PicoRuby build runs spinel again for its C
compiler. The same library and dependency versions, CRuby, spinel commit and spinel-mrbgem commit
give the same gem tree.

Your decisions are the steps around it, and each one has a check that does not rest on your judgment:

| Step | Your decision | What checks it |
|---|---|---|
| 1 | the library, its version, and what `prog.rb` calls | CRuby writes `prog.out` |
| 2 | whether a refusal is a property of the library's code | the construct and file spinel names |
| 3 | which core gems the build adds, and whether a difference is one README states | `diff` with `prog.out` |
| 4 | the license copies, the `Rakefile`, the README and the `LICENSE` of the repository | `rake test` in a fresh clone |

## 1. Pin the library and the expected output

1. Write `WORK/Gemfile` with `LIB` at one version, and install it with
   `GEM_HOME=WORK/gem_home GEM_PATH=WORK/gem_home bundle install`; `Gemfile.lock` pins every dependency.
   Every later command runs with `GEM_HOME` and `GEM_PATH` set to `WORK/gem_home`.
2. Write `WORK/prog.rb` from the library's README and tests: `p` each result, and cover its classes,
   keyword arguments, objects it returns, and errors (`begin` / `rescue => e` / `p [e.class, e.message]`).
   Set any wait the library does for show to zero. Pass blocks only where the program needs them, and
   write them as `{ |x| ... }`, not `&:sym`: mruby/c makes no block from a Symbol.
3. Run `ruby -rFEATURE WORK/prog.rb > WORK/prog.out`. This is the expected output.

## 2. Generate

Run `spinel-mrbgem.rb --gem LIB -d WORK/out` with the spinel of `spinel.pin` (README "A rubygem"),
output to a log.

- It writes `WORK/out/picoruby-NAME`: go to step 3.
- spinel refuses a file: the log names the construct and the file. A construct in the library or a
  dependency (`autoload`, `method_missing`, `define_method` with a computed name, `eval` of a String)
  is a property of that code. Report the construct and the file, and stop: the library does not fit
  spinel-mrbgem.
- A standard library: `--gem` refuses a default gem. When spinel has a package of it
  (`packages/NAME`), write a kernel file that requires it and exposes module methods, and generate
  from that file (README "The kernel").

## 3. Build into PicoRuby and compare

Follow steps 3 and 4 of `spinel-mrbgem-gem` with `WORK/prog.rb` and `WORK/prog.out`, on mruby and on
mruby/c. When the program calls a core method that the build's gems lack (`Array#count` needs
`mruby-enum-ext`), add that gem to the build. Each difference from `WORK/prog.out` that README does not
state is a finding: report it with the call that shows it.

## 4. Extract the mrbgem repository

The generated `picoruby-NAME` builds on its own: it holds its kernel, the require paths of the library
and of its dependencies in `kernel/load_path/<i>/`, and a copy of spinel-mrbgem in `spinel_mrbgem/`.
Its files name no path of the machine that generated it.

1. Copy `picoruby-NAME` into a new repository.
2. `kernel/load_path/<i>/` holds the files of a require path, without the gem's license. Copy the
   license file of each gem from `WORK/gem_home/gems/<gem>-<version>/` into its `kernel/load_path/<i>/`.
3. Add `test/prog.rb` and `test/prog.out`; a `Rakefile` whose `rake test` builds PicoRuby
   (`PICORUBY_ROOT`, `SPINEL`) with the gem for each VM into an ignored `build/`, runs `test/prog.rb` on
   each (`require "NAME"` prefixed on mruby/c), and `diff`s the output with `test/prog.out`;
   `spinel.pin` with the spinel commit the gem was generated with; and a `LICENSE` for the repository's
   own files.
4. Write the README with what the gem gives, how to add it to a build_config, how to run `rake test`,
   and the calls that differ from CRuby by design.
5. Clone the repository into a new directory and run `rake test` there before the first push.
