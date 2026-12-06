---
name: spinel-mrbgem-gem
description: Use when asked to run the classes of an installed rubygem on a PicoRuby project (mruby or mruby/c VM) with spinel-mrbgem's `--gem`, and to check the result against CRuby.
---

# spinel-mrbgem-gem: run an installed rubygem's classes on PicoRuby

Names used below: `GEM` is the rubygem's name. `NAME` is the generated gem's name: `-o`'s value, else `GEM`
with each `-` as `_`. `DIR` is the `-d` directory, so the generated gem is `DIR/picoruby-NAME`, and mruby/c
requires `"NAME"`. `FEATURE` is what `require` loads `GEM` by: `GEM`, or `GEM` with each `-` as `/`,
whichever has a `.rb` file in the gem's require paths (`Rubygem#feature`).

Leave the gem's files unmodified throughout.

## 1. Check the fit

1. Follow README "Requirements": spinel at the commit in spinel-mrbgem's `spinel.pin`, found through
   `SPINEL` or `PATH` also when PicoRuby is built.
2. Read the program's calls into `GEM`. Report and stop when any of these holds:
   - `GEM` is not installed for the Ruby that runs `spinel-mrbgem.rb`, is a default gem of Ruby, or
     CRuby cannot `require` it. spinel-mrbgem reads the gem's classes from CRuby.
   - A call passes or returns a value README "Values" does not list, or an Integer the VM's or
     spinel's Integer cannot hold. Through the classes it raises `TypeError` at the call; for a result,
     after the gem's method ran. A typed entry raises `RangeError` for that Integer, and its Integer
     parameter takes an Integer only (README "Errors").
   - A call takes more than `Proxy::MAXARGS` arguments (`ArgumentError`).
   - A call passes a block on mruby/c (README "Blocks").
   - The project's build has a spinel-mrbgem gem already, or needs a second one.

## 2. Generate

```sh
SPINEL=/path/to/spinel ruby /path/to/spinel-mrbgem/spinel-mrbgem.rb --gem GEM -d DIR
```

- Options are in README "Usage". `Module.method` arguments after `GEM` name typed entries.
- Typed entries are top-level module methods only. With none listed, the CLI takes the gem's own
  (README "Typed entries"). A typed entry runs without conversion and with the stricter checks of step 1.
- stdout has `classes:` and `entries:` lines and a `wrote DIR/picoruby-NAME` line. A warning on stderr
  names a module method left out of the typed entries; the gem is written. Give its signature with
  `--rbs DIR` when the program needs it typed.
- An error ends with exit status 1. Report its message and stop.

## 3. Build PicoRuby with it

1. In the `MRuby::Build` block of the build config, add `conf.gem gemdir: "DIR/picoruby-NAME"`
   (absolute path). README "The gem" says what each VM needs. A project with no build config for the
   host takes the one in `VMS` of `test/test_picoruby_integration.rb`.
2. Build in the PicoRuby checkout (`PICORUBY_ROOT`):

   ```sh
   MRUBY_CONFIG=/abs/build_config.rb MRUBY_BUILD_DIR=/abs/build rake
   ```

3. The binaries are `/abs/build/host/bin/picoruby` (mruby) and `/abs/build/host/bin/femtoruby` (mruby/c).
   The gem `picoruby-bin-picoruby` builds them, which the `minimum` gembox adds on a POSIX build:
   `conf.picoruby` in the config gives `picoruby`, `conf.femtoruby` gives `femtoruby`.

## 4. Verify against CRuby

1. Write `prog.rb`, which calls `GEM`'s API as the project does. `p` each result. Wrap each call that
   should raise in `begin` / `rescue => e` and `p [e.class, e.message]`. Cover keyword arguments, a String
   the method changes in place, Array and Hash arguments and results, objects of the gem's classes, and
   a call with a block. The program does not `require` the gem.
2. Run `ruby -rFEATURE prog.rb`.
3. Run `picoruby prog.rb` on mruby. On mruby/c, run `femtoruby` on a copy of `prog.rb` that starts with
   `require "NAME"`.
4. Compare the outputs line by line. The differences by design are the ones README states: blocks on
   mruby/c, exceptions, typed-entry checks. Report any other difference to the user with the call that
   shows it.
