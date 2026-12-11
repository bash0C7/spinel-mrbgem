---
name: spinel-mrbgem-port
description: Use when asked whether an existing rubygem or a Ruby standard library can run on PicoRuby through spinel-mrbgem, and to carry it from that check to an mrbgem repository of its own.
---

# spinel-mrbgem-port: from a rubygem to an mrbgem repository

This skill chooses the route for a library and carries it to its own repository. Generating with
`--gem`, building PicoRuby and comparing with CRuby are the steps of `spinel-mrbgem-gem`; this skill
calls them at step 4.

`LIB` is the rubygem. `FEATURE` is what `require` loads it by. `WORK` is a directory outside every
repository for the installed gems, the program and the logs.

Leave the library's files unmodified throughout. A fix goes into the tool that runs the library.

## 1. Pin the library and the expected output

1. Write `WORK/Gemfile` with `LIB` at one version, and install it with
   `GEM_HOME=WORK/gem_home GEM_PATH=WORK/gem_home bundle install`; `Gemfile.lock` pins every dependency.
   Every later command runs with `GEM_HOME` and `GEM_PATH` set to `WORK/gem_home`.
2. Write `WORK/prog.rb` from the library's README and specs: `p` each result, and cover its classes,
   keyword arguments, objects it returns, and errors (`begin` / `rescue => e` / `p [e.class, e.message]`).
   Set any wait the library does for show to zero. Pass blocks only where the program needs them, and
   write them as `{ |x| ... }`, not `&:sym`: mruby/c makes no block from a Symbol.
3. Run `ruby -rFEATURE WORK/prog.rb > WORK/prog.out`. This is the expected output of every route.

## 2. Try the static route

Run `spinel-mrbgem.rb --gem LIB -d WORK/out` with the spinel of `spinel.pin` (README "A rubygem"),
output to a log.

- It writes `WORK/out/picoruby-NAME`: go to step 4 with `--gem`.
- spinel refuses a file: the log names the construct and the file. A construct in the library or a
  dependency (`autoload`, `method_missing`, `define_method` with a computed name, `eval` of a String)
  is a property of that code, and the static route ends there. Go to step 3.
- A standard library: `--gem` refuses a default gem. When spinel has a package of it
  (`packages/NAME`), write a kernel file that requires it and exposes module methods, and generate
  from that file (README "The kernel").

## 3. The dynamic route

Run `WORK/prog.rb` under Fluxpinel, spinel's interpreter, with `--disable=frozen-string-literal`
(literals as `ruby` gives them to files without a magic comment) and a `-I` for each require path
CRuby loads for `FEATURE` that has no spinel package. Compare its stdout with `WORK/prog.out`.

Take the first difference each time and find its cause in the source:

| Cause | Where the fix goes | How |
|---|---|---|
| Fluxpinel lacks a builtin | `fluxpinel/` of spinel | One commit per gap with a test in `test/m3`, each cherry-pickable alone onto spinel master, following fluxpinel's CONTRIBUTING |
| spinel or its packages | spinel | One commit shaped for its own pull request |
| Neither can take it | a wrapper gem | A gem that keeps the library's names in code spinel compiles and holds the library's data as literals; generate from it at step 2 |

Pull requests to spinel go from a subagent or another session. When the output matches, generate with
`spinel-mrbgem.rb --gem LIB --dynamic -d WORK/out`, `SPINEL` naming the spinel checkout whose
Fluxpinel matched. README "A rubygem that spinel refuses" gives its requirements, the PicoRuby build
settings, and how values and blocks cross.

## 4. Build into PicoRuby and compare

Follow steps 3 and 4 of `spinel-mrbgem-gem` with `WORK/prog.rb` and `WORK/prog.out`, on mruby and on
mruby/c. When the program calls a core method that the build's gems lack (`Array#count` needs
`mruby-enum-ext`), add that gem to the build. `examples/rubicure` and
`test/test_rubicure_integration.rb` are a worked dynamic case.

## 5. Extract the mrbgem repository

The generated `picoruby-NAME` builds on its own: it holds its kernel or `dynamic.json`, the library and
its dependencies in `kernel/load_path/`, and a copy of spinel-mrbgem in `spinel_mrbgem/`.

1. Copy `picoruby-NAME` into a new repository. Add `test/prog.rb` and `test/prog.out`, a `Rakefile`
   whose `rake test` builds PicoRuby (`PICORUBY_ROOT`, `SPINEL`) with the gem for each VM the program
   runs on into an ignored `build/`, runs `test/prog.rb` on each, and `diff`s the output with
   `test/prog.out`; `spinel.pin` with the spinel commit the gem was generated with; a `LICENSE` for the
   repository's own files.
2. Check that each directory of `kernel/load_path/` carries its gem's license text, and that the gem's
   files name no absolute path of the machine that generated it (`dynamic.json`, `mrbgem.rake`).
3. Write the README with what the gem gives, how to add it to a build_config, how to run `rake test`,
   and the calls that differ from CRuby by design.
4. Clone the repository into a new directory and run `rake test` there before the first push. A build
   reads `kernel/load_path/` from where the gem is when it is built, so a built binary does not move.
