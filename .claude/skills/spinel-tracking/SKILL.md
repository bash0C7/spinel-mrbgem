---
name: spinel-tracking
description: Use when checking whether spinel-mrbgem still tracks matz/spinel's current upstream, or when advancing spinel.pin to a newer spinel commit. Applies to this repo (spinel-mrbgem) only — downstream consumers (e.g. R2P2-darwin) have their own pin and their own tracking skill.
---

# spinel-tracking: keep spinel-mrbgem verified against one spinel commit

`spinel.pin` names the one commit of matz/spinel spinel-mrbgem is verified against. The rake tasks
(`spinel:latest`, `spinel:check_pin`, `spinel:bump_pin`) are described in README's Development section.

## Procedure

1. **Compare** `rake spinel:latest` with `spinel.pin`. When they match, tracking is current.
2. **Verify** with `rake spinel:check_pin[<latest sha>]`. A failing run keeps its clone and prints the path.
3. **When green**, run `rake spinel:bump_pin[<latest sha>]` and commit `spinel.pin`. The commit message
   names the spinel ref and any change it took to reach green.
4. **When red**, read the kept clone's actual output before changing code:
   - **A CLI flag or report line changed**: compare `spinel --help` and `spinel --print-build`
     with `Spinel#compile` and `Spinel#build_report` (`lib/spinel_mrbgem/spinel.rb`).
   - **An entry's C type is new**: compare the generated `<name>_spinel.h` with `TYPES`
     (`lib/spinel_mrbgem/glue.rb`).
   - **A runtime file moved or was added**: compare the clone's `lib/` with
     `Mrbgem::RUNTIME` (`lib/spinel_mrbgem/mrbgem.rb`).
   - **The glue fails to compile**: compare the runtime API the glue calls (`SP_GC_SAVE`,
     `SP_GC_ROOT`, `SP_STR_HDL`, `SP_STR_B`, `sp_str_from_bytes`, `sp_str_byte_len`,
     `sp_oint_arg_of`, `sp_ofloat_arg`, `sp_native_enter`, `sp_native_callback_enter`,
     `sp_native_callback_leave`, `<name>_spinel_try`) with the clone's `lib/spinel_rt.h` and `lib/sp_sched.h`.
   - **The class proxies fail to compile, or a call through them answers differently**: find the spinel
     functions and macros `lib/spinel_mrbgem/proxy.rb` calls with
     `grep -oE '\b(sp|SP)_[A-Za-z_0-9]+' lib/spinel_mrbgem/proxy.rb | sort -u`. Compare them with where
     the clone defines them: its `lib/` and the header spinel writes for `--ext-class`. The tally program
     in `test_picoruby_integration.rb` (needs `PICORUBY_ROOT`) shows a call that answers differently.
   - **The newlib test fails**: compare the clone's `lib/newlib` and `--print-build` with what
     `Mrbgem` copies and archives; a defect in `lib/newlib` itself is fixed in matz/spinel.
   - Re-run `check_pin` after each fix until green, then do step 3.

## Integration tests

`check_pin` runs every test whose tools are present, and omits the others. README's Development table
lists the tools each test needs. `.github/workflows/test.yml` runs the omitted tests on every push; after
the user pushes the commit that changes `spinel.pin`, read that run's result.

## Downstream

A consumer that pins both spinel and spinel-mrbgem advances spinel-mrbgem's pin first, after it is
verified green here, then re-verifies its own kernels against that pair.
