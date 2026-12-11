# CLAUDE.md — spinel-mrbgem

spinel-mrbgem = spinelのライブラリ出力（`--ext-init` / `--ext-entry`）でcompileしたRuby kernelを、
PicoRuby mrbgem（mruby VM / mruby/c VM両対応）に包む外部ツール。
installed rubygemも`--gem`でkernelにでき、そのclassとmoduleがVMのclassとmoduleになる（spinelの`--ext-class`契約とkernelのbridge class越し）。
kernelのplain C契約（型付きentry）も同じgemに入る。別のtoolは`lib/spinel_mrbgem`をRuby APIとして使い、
同じkernelの上に自分のCを組む（READMEの「The Ruby API」）。
使い方とpicoruby-aotとの使い分けは`README.md`。

構成は1関心=1ファイル:

- `lib/spinel_mrbgem/spinel.rb` — spinelを呼び、`Entry` / `Klass` / `Library`を組み立てる
- `lib/spinel_mrbgem/glue.rb` — C契約: 公開header（`include/spinel_mrbgem/<n>.h`）とglue TU
- `lib/spinel_mrbgem/binding.rb` — mruby / mruby/cのmodule method（`binding.c`）
- `lib/spinel_mrbgem/mrbgem.rb` — gemディレクトリと`mrbgem.rake`の書き出し、build時のC生成（runtimeの同梱を含む）とbuild設定（`machine_flags` / `target_cc` / `compile_flags` / `add_flags` / `link`）
- `lib/spinel_mrbgem/proxy.rb` — rubygemのclass: kernelのbridge class（Ruby）と、VMのclassを定義して呼び出しを`sp_ext_send_kw`に渡す`proxy.c`
- `lib/spinel_mrbgem/rubygem.rb` — installed rubygem: `require`の解決先（依存gem込み）、feature、`sig/`、CRubyで読む公開module methodとclass、`--dynamic`のためのclassごとのmethodとgemごとのdirectory
- `lib/spinel_mrbgem/dynamic.rb` — `--gem --dynamic`: spinelが拒否するgemをfluxpinel（spinelのinterpreter）に任せるgem。bridge class（Ruby）、fluxpinelのhost library（`make host-lib`）のbuildとlink、`binding.c`、gemの書き出しと`mrbgem.rake`
- `lib/spinel_mrbgem/cli.rb` — コマンドライン（kernel、`--gem`、`--gem --dynamic`）
- `lib/spinel_mrbgem.rb` — `Error`と各fileのrequire
- `spinel-mrbgem.rb` — コマンドラインの入口

テストも同じ区切り:

- 関心ごとのunit test: `test/test_{glue,binding,proxy,mrbgem,rubygem,dynamic,cli}.rb`（外部toolを使わない）
- 生成したgemを実際に組み、走らせるintegration test: `test/test_*_integration.rb`（必要なtoolはtestごとに違う。READMEの「Development」）
- 共有のfixture: `test/test_helper.rb`の`Fixtures`。fixtureのrubygemは`test/fixtures/gem_home/`（GEM_HOMEと同じ配置）

> グローバル / 親ディレクトリのCLAUDE.mdの規律はすべて継承する。

## このrepoの規約

- **コミットメッセージは英語で書く**（本文・subjectともに）。
- **実装はRuby**（No Python）。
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
- **spinelへの依存は「外部ツール参照」に限る** — git submodule / vendoring / subtreeは禁止。
  spinelバイナリは`SPINEL` / `PATH`で発見し、runtimeの場所は`spinel --print-build`から得る。
  spinelソースはテスト時のephemeralなpinned cloneでのみ用意する。
- **gemはkernelとspinel-mrbgemを同梱し、buildのときにspinel（`SPINEL` / `PATH`）でそのbuildのC compiler向けに生成する** — spinelの出力はtargetごとに違い、targetが分かるのはbuildのときだけ。
- **spinelのVM非依存な仕事はspinelに任せる** — spinel-mrbgemはPicoRuby向けのbinding、C契約、
  build設定の受け渡しのみ持つ。ボード向けruntime層はspinelの`lib/newlib`。
- **spinelは常に1コミットへpinする**（`spinel.pin`）。pin先はmatz/spinelのコミット。追従は`spinel:latest` / `spinel:check_pin` /
  `spinel:bump_pin`（`rakelib/spinel.rake`）で行う — `check_pin`は検証のみ、`bump_pin`は
  検証green時のみ`spinel.pin`を書く。手順は`spinel-tracking` skill（`.claude/skills/spinel-tracking/`）。
  downstream consumerへのpin伝播はconsumer側の責務。

## 開発

- テストは`bundle exec rake test`で回す。
- 作業ごとに従うskill（`.claude/skills/`）:
  - このrepoを変える、テストを回す: `spinel-mrbgem-dev`
  - `spinel.pin`を動かす: `spinel-tracking`
  - PicoRuby projectでkernelをspinelで速くする: `spinel-mrbgem-aot`
  - PicoRuby projectでinstalled rubygemのclassを動かす: `spinel-mrbgem-gem`
  - 既存のrubygemや標準ライブラリがPicoRubyで動くかを確かめ、mrbgem repoへ切り出す: `spinel-mrbgem-port`
