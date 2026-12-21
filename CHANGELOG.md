# Changelog

User-facing changes to abc-flow. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/); versions follow
[Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [0.2.0] - 2026-12-21

### Added

- `abc --deps <task>` lists the files a task reads, without Vivado.
  `--kinds SRC,XDC` and `--paths` narrow the output.
- `abc --bundle <dir> <task>` and `abc --export <dir> <task>`. The old
  `abc-bundle` and `abc-export` commands still work.

### Changed

- The XSim and Verilator backends no longer stop at Vivado commands they
  don't know, such as `set_msg_config`.
- An `.abc` that asks for the Vivado version (`version`) fails outside Vivado
  when none is known, instead of getting 0.0. Set `vivado_sim`/`vivado_impl`
  in `.abc.config` or pass `--vivado-version`.

### Removed

- `abc-export --records-only`, `--source-tcl`, `--run-exec` and `--abc`
  (use `--generate-abc`).

### Fixed

- Rerunning without `-new` relaunches synthesis and implementation; Vivado
  used to refuse.
- `-bitgen` no longer aborts on projects without a block design.
- Arguments after `--` reach the task instead of being read by `abc`.

## [0.1.0] - 2026-06-04

First release.

[0.2.0]: https://github.com/accemic/abc-flow/compare/v0.1.0...v0.2.0
[0.1.0]: https://github.com/accemic/abc-flow/releases/tag/v0.1.0
