---
name: spinel-mrbgem-dev
description: Use when changing spinel-mrbgem itself (anything under lib/spinel_mrbgem/) - running its tests, adding a fixture rubygem, adding a type the C contract carries, or adding a kind of value the class proxies carry.
---

# spinel-mrbgem-dev: change spinel-mrbgem and test it

Change the file that owns the concern and its test file together. CLAUDE.md lists the files, the test
split and the repo's rules.

## 1. Run the tests

- **All**: `bundle install`, then `bundle exec rake test`.
- **One file**: `bundle exec ruby -Ilib -Itest test/test_glue.rb`.
- **One test method**: add `-n test_method_name` to that command.

The unit tests need no external tool. README's Development table lists what each integration test
needs, and README "Requirements" the spinel it runs against. A test whose tool is missing is omitted,
which is not a pass: list the omitted tests with `bundle exec rake test 2>&1 | tee test.log; grep '^Omission' test.log`.
CI has every tool, runs the omitted test once the change is pushed, and fails the run on an omission.
Pushing is the user's decision.

To get PicoRuby at the commit CI uses:

```sh
ref=$(sed -n 's/^ *PICORUBY_REF: //p' .github/workflows/test.yml)
git init -q "$HOME/picoruby"
git -C "$HOME/picoruby" fetch -q --depth 1 https://github.com/picoruby/picoruby "$ref"
git -C "$HOME/picoruby" checkout -q FETCH_HEAD
git -C "$HOME/picoruby" submodule update --init --recursive
export PICORUBY_ROOT="$HOME/picoruby"
```

## 2. Add a fixture gem

A fixture rubygem lives in `test/fixtures/gem_home/`, laid out as `GEM_HOME` is. Copy an existing one.

1. Write `gems/<name>-<version>/lib/...` (and `sig/*.rbs` for signatures).
2. Write `specifications/<name>-<version>.gemspec` with `name`, `version`, `summary`, `authors`, `license`,
   `files` (every file added) and `require_paths = ["lib"]`.
3. In `test/test_helper.rb`, as the `tally` helpers do: load the spec with `Gem::Specification.load`, name the
   gem's directory by a constant, add a helper that runs `SpinelMrbgem::CLI.run(["--gem", ...], spinel:, gems:)`
   into a directory and returns `DIR/picoruby-<name with - as _>`, and for a gem of classes a helper that lists
   its `SpinelMrbgem::Klass` values, namespace and superclass first. `Fixtures::Gems` answers `find_by_name`
   from its specs, so no gem is installed. Give a test of the new gem its own `Gems`.
4. Test each stage where it lives: `test_rubygem.rb` (the reads of the spec), `test_cli.rb` (`CLI.run` with a
   stand-in spinel), `test_spinel_integration.rb` (the written gem), `test_picoruby_integration.rb` (a PicoRuby
   build on both VMs and a program run).

## 3. Add a type the C contract carries

Follow an existing type through the code: `grep -n "sp_bool\|:bool" lib/spinel_mrbgem/*.rb`.

1. `lib/spinel_mrbgem/glue.rb`: add the spinel C type, as spinel's library header states it, to `TYPES` as
   `Type.new(kind, c_type, ruby_class, spinel_type)`. `kind` is one of `:int`, `:float`, `:bool`, `:str`,
   `:void`; a type of a kind outside these also needs steps 2 and 3. A return that may be nil goes in
   `OPTIONAL_RETURNS` with the function that unwraps it.
2. `Glue.params` and `Glue.entry` assume one C value in (`<c> a<i>`) and one out (`<c> *ret`); `:str` is the
   kind with its own branch. Add a branch only when the new kind needs more than one C value.
3. `lib/spinel_mrbgem/binding.rb`: convert the kind in `Binding::Mruby.cfunc` (the `GET` format letter and C
   type, the `convert` case, the `give` case) and in `Binding::Mrubyc.cfunc` (the `CHECK` entry, the `locals`
   case, the `give` case and, for a range-checked kind, `ranges`).
4. Tests:
   - `test/test_glue.rb`: the header line, the glue source, `Glue.signature` and `Glue.carries?`, built with
     `Fixtures.entry` and `Fixtures.library`.
   - `test/test_binding.rb`: the mruby and mruby/c C that `Binding.render` writes for the kind.
   - Integration: add a method typed with `#:` to `test/fixtures/calc.rb` and its name to
     `Fixtures::CALC_ENTRIES`. Then update what follows from the entry list: `grep -n "CALC_ENTRIES\|Calc\." test/*.rb`
     finds the signature table and entry counts in `test_spinel_integration.rb`; also the C caller
     `test/fixtures/call_host.c` with `EXPECTED` in `test_call_integration.rb` (shared with
     `test_newlib_integration.rb`), and `CALC_PROGRAM` with `CALC_EXPECTED` in `test_picoruby_integration.rb`.
5. `README.md`: update the type table under "The kernel" and the "The C contract" section.

## 4. Add a kind of value the class proxies carry

All of it is in `lib/spinel_mrbgem/proxy.rb`. Follow an existing kind: `grep -n "SYM\|sym\|hash_" lib/spinel_mrbgem/proxy.rb`.
The C is one heredoc per VM, so a kind is added in `Proxy::Mruby.render` and in `Proxy::Mrubyc.render`.

1. `Proxy.bridge` (the bridge class's Ruby source): Array and Hash are built and read through singleton
   methods of the bridge, and `kind` returns a code that tells Array, Hash and String apart. For a new
   container add its constructor and accessors and a code in `kind`. The literals in `ary_new` and `hash_new`
   hold one value of each kind carried; add the new kind's value. A scalar spinel boxes itself needs no
   bridge method.
2. `sx_in` in each VM half converts a VM value into an `sp_RbVal`: a `switch` on the VM's type tag. Root each
   temporary with `SP_GC_ROOT_RBVAL`, and register a heap value with `sx_keep`.
3. `sx_out` in each VM half converts back: a `switch` on `v.tag`, with a container walked through the bridge's
   accessors (`sx_out_at`, `sx_out_pair`). A kind that reaches no case sets `c->err`, which the dispatcher
   raises as `TypeError`.
4. `sx_body` and, on mruby, `sx_yield` call `sx_in` and `sx_out` for each argument, keyword hash, block
   argument and result. Change them only when the kind changes how a call passes it.
5. Tests:
   - `test/test_proxy.rb`: what `Proxy.bridge` and `Proxy.render` write for the kind.
   - Integration: add a method that takes or returns the kind to the tally fixture (`lib/tally.rb` or
     `lib/tally/util.rb` under `test/fixtures/gem_home/gems/tally-0.1.0/`), and its call and output to
     `TALLY_PROGRAM` and `TALLY_EXPECTED` in `test_picoruby_integration.rb`. The tally program runs on both
     VMs and in CRuby, which shows the expected output is CRuby's. What only one VM supports goes in
     `TALLY_BLOCKS`.
   - A new class in the fixture also changes `Fixtures.tally_classes` and the assertions on it
     (`grep -n "tally_classes" test/*.rb`).
6. `README.md`: update the "Values" bullet of "A rubygem".
