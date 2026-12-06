# CLAUDE.md — spinel-mrbgem

spinel-mrbgem = spinel のライブラリ出力（`--ext-init` / `--ext-entry`）で compile した Ruby kernel を、
PicoRuby mrbgem（mruby VM / mruby/c VM 両対応）に包む外部ツール。
installed rubygem も `--gem` で kernel にでき、その class と module が VM の class と module になる（spinel の `--ext-class` 契約と kernel の bridge class 越し）。
kernel の plain C 契約（型付き entry）も同じ gem に入る。別の tool は `lib/spinel_mrbgem` を Ruby API として使い、
同じ kernel の上に自分の C を組む（README の「The Ruby API」）。
使い方と picoruby-aot との使い分けは `README.md`。

構成は 1関心=1ファイル:

- `lib/spinel_mrbgem/spinel.rb` — spinel を呼び、`Entry` / `Klass` / `Library` を組み立てる
- `lib/spinel_mrbgem/glue.rb` — C 契約: 公開 header（`include/spinel_mrbgem/<n>.h`）と glue TU
- `lib/spinel_mrbgem/binding.rb` — mruby / mruby/c の module method（`binding.c`）
- `lib/spinel_mrbgem/mrbgem.rb` — gem ディレクトリと `mrbgem.rake` の書き出し、build 時の C 生成（runtime の同梱を含む）と build 設定（`machine_flags` / `target_cc` / `compile_flags` / `add_flags` / `link`）
- `lib/spinel_mrbgem/proxy.rb` — rubygem の class: kernel の bridge class（Ruby）と、VM の class を定義して呼び出しを `sp_ext_send_kw` に渡す `proxy.c`
- `lib/spinel_mrbgem/rubygem.rb` — installed rubygem: `require` の解決先（依存 gem 込み）、feature、`sig/`、CRuby で読む公開 module method と class
- `lib/spinel_mrbgem/cli.rb` — コマンドライン（kernel か `--gem`）

テストも同じ区切り（`test/test_{glue,binding,proxy,mrbgem,rubygem,cli}.rb` + `test/test_*_integration.rb`）。fixture の rubygem は `test/fixtures/gem_home/`（GEM_HOME と同じ配置）。

> グローバル / 親ディレクトリの CLAUDE.md の規律はすべて継承する。

## この repo の規約

- **コミットメッセージは英語で書く**（本文・subject ともに）。
- **実装は Ruby**（No Python）。
- **コメントはrbs-inlineの型（`#:`）と、class・module・methodの説明だけを書く**。
  - 説明は、それが何をするか、つまり受け取るもの、返すもの、書き出すものを現在形で書く。
  - 理由、経緯、他repoのcodeへの言及は、commit messageの本文に書く。
  - Ruby以外のfile（C source、設定file）と、file名だけの見出しには、コメントを書かない。

  ```ruby
  # Writes `picoruby-<name>/` under +out_dir+ and returns its path. +newlib+ adds spinel's
  # lib/newlib layer for a board whose C library is newlib.
  #: (Library, String, ?newlib: bool) -> String
  def write(lib, out_dir, newlib: false)
  ```
- **spinel への依存は「外部ツール参照」に限る** — git submodule / vendoring / subtree は禁止。
  spinel バイナリは `SPINEL` / `PATH` で発見し、runtime の場所は `spinel --print-build` から得る。
  spinel ソースはテスト時の ephemeral な pinned clone でのみ用意する。
- **gem は kernel と spinel-mrbgem を同梱し、build のときに spinel（`SPINEL` / `PATH`）でその build の C compiler 向けに生成する** — spinel の出力は target ごとに違い、target が分かるのは build のときだけ。
- **spinel の VM 非依存な仕事は spinel に任せる** — spinel-mrbgem は PicoRuby 向けの binding、C 契約、
  build 設定の受け渡しのみ持つ。ボード向け runtime 層は spinel の `lib/newlib`。
- **spinelは常に1コミットへpinする**（`spinel.pin`）。pin 先は matz/spinel のコミット。追従は `spinel:latest` / `spinel:check_pin` /
  `spinel:bump_pin`（`rakelib/spinel.rake`）で行う — `check_pin` は検証のみ、`bump_pin` は
  検証green時のみ `spinel.pin` を書く。手順は `spinel-tracking` skill（`.claude/skills/spinel-tracking/`）。
  downstream consumer への pin 伝播は consumer 側の責務。
