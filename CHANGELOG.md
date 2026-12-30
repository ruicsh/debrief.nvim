# Changelog

## [1.13.1](https://github.com/ruicsh/debrief.nvim/compare/v1.13.0...v1.13.1) (2026-12-30)


### Bug Fixes

* **debrief:** pass EmmyLua checks in prompt diff baking ([0bd86a6](https://github.com/ruicsh/debrief.nvim/commit/0bd86a688ac5a9f0295b1f95d1ce32e5322a7da5))

## [1.13.0](https://github.com/ruicsh/debrief.nvim/compare/v1.12.1...v1.13.0) (2026-12-30)


### Features

* **debrief:** drop agent duties agents perform badly ([e2bf1b1](https://github.com/ruicsh/debrief.nvim/commit/e2bf1b1f68c3fa92e0fb425a8e10d9dd07943e16))
* **debrief:** share numbered-diff budget, bake untracked files ([bfe771b](https://github.com/ruicsh/debrief.nvim/commit/bfe771b799285ac9824d3a31dfaaf8a1611e593c))
* **debrief:** validate tours locally and badge health in HUD ([ff36b2a](https://github.com/ruicsh/debrief.nvim/commit/ff36b2a737166aa711f9883374a915de9eada480))

## [1.12.1](https://github.com/ruicsh/debrief.nvim/compare/v1.12.0...v1.12.1) (2026-12-29)


### Bug Fixes

* **debrief:** report agents and sinks that write no tour as failures ([2e9f9b9](https://github.com/ruicsh/debrief.nvim/commit/2e9f9b9f102b75d7b27034f997258ca39806b9d3))

## [1.12.0](https://github.com/ruicsh/debrief.nvim/compare/v1.11.2...v1.12.0) (2026-12-24)


### Features

* **debrief:** restrict auto-detection to verified scoped adapters ([a072416](https://github.com/ruicsh/debrief.nvim/commit/a072416f5f3ef613619125dcc15b5ee46a8460c5))


### Bug Fixes

* **debrief:** fall back to vsplit when code window rejects buffer ([656dd58](https://github.com/ruicsh/debrief.nvim/commit/656dd58a41a7b653a3e1b95751bc2f5a38727fb9))

## [1.11.2](https://github.com/ruicsh/debrief.nvim/compare/v1.11.1...v1.11.2) (2026-12-24)


### Bug Fixes

* **debrief:** load tours whose steps omit why ([9109b7a](https://github.com/ruicsh/debrief.nvim/commit/9109b7a9e02e0461b21985b7a5f15066b4c6706f))


### Performance Improvements

* **debrief:** disable builtin MCPs for copilot runs ([335fae1](https://github.com/ruicsh/debrief.nvim/commit/335fae13c1adbf3c2e8e7153d93f818818b1745a))

## [1.11.1](https://github.com/ruicsh/debrief.nvim/compare/v1.11.0...v1.11.1) (2026-12-24)


### Bug Fixes

* **debrief:** remove stale tour before runs, surface reload failures ([5e4d5e0](https://github.com/ruicsh/debrief.nvim/commit/5e4d5e05787e53893c3e1e83301280460a9c9f92))

## [1.11.0](https://github.com/ruicsh/debrief.nvim/compare/v1.10.1...v1.11.0) (2026-12-24)


### Features

* **debrief:** timestamp debug lines with HH:MM:SS.mmm ([c2bcec7](https://github.com/ruicsh/debrief.nvim/commit/c2bcec7155095ad418ca08883c764a7d4423e3c3))

## [1.10.1](https://github.com/ruicsh/debrief.nvim/compare/v1.10.0...v1.10.1) (2026-12-24)


### Performance Improvements

* **debrief:** exclude lockfiles from the request prompt diff ([450c3f0](https://github.com/ruicsh/debrief.nvim/commit/450c3f03c1890cdb07957cb4318c4974739c4d9c))

## [1.10.0](https://github.com/ruicsh/debrief.nvim/compare/v1.9.0...v1.10.0) (2026-12-24)


### Features

* **debrief:** anchor-resolve step lines and bake numbered diffs ([2e79bcb](https://github.com/ruicsh/debrief.nvim/commit/2e79bcba49b73dcceed269a88ca5d10cadd96313))

## [1.9.0](https://github.com/ruicsh/debrief.nvim/compare/v1.8.0...v1.9.0) (2026-12-23)


### Features

* **debrief:** overhaul direct agent adapters ([6e1ac5f](https://github.com/ruicsh/debrief.nvim/commit/6e1ac5f4a7ce96499ca987d68c6d57855167f22d))


### Performance Improvements

* **debrief:** read only diff-hunk snippets in request prompt ([efe709d](https://github.com/ruicsh/debrief.nvim/commit/efe709deb14281d2e1b35e51036b6d668813cc3f))

## [1.8.0](https://github.com/ruicsh/debrief.nvim/compare/v1.7.0...v1.8.0) (2026-12-22)


### Features

* **debrief:** narrow agent permission grants ([272a752](https://github.com/ruicsh/debrief.nvim/commit/272a7524c057b41520376911ce6f36f011392247))


### Bug Fixes

* **debrief:** support Neovim 0.9 ([7d4eb63](https://github.com/ruicsh/debrief.nvim/commit/7d4eb6370842132719c00ec802e68a09b95ff243))


### Performance Improvements

* **debrief:** speed up request prompt agent turns ([d843ab7](https://github.com/ruicsh/debrief.nvim/commit/d843ab75622cea12656afea650bf84c4d7c69e97))

## [1.7.0](https://github.com/ruicsh/debrief.nvim/compare/v1.6.0...v1.7.0) (2026-12-21)


### Features

* **debrief:** make hud.devicons opt-in ([d9adcb9](https://github.com/ruicsh/debrief.nvim/commit/d9adcb91235639c9118f528bc2d1fede0b6cd725))

## [1.6.0](https://github.com/ruicsh/debrief.nvim/compare/v1.5.0...v1.6.0) (2026-12-21)


### Features

* **debrief:** add also annex entries and shorten tours ([c677d2a](https://github.com/ruicsh/debrief.nvim/commit/c677d2a65758ecc36c32ee8a4c4562b520ae9df0))
* **debrief:** dash-bullet also annex rows in HUD ([1f4faf1](https://github.com/ruicsh/debrief.nvim/commit/1f4faf105fee4e59a53b3dc94ce85f7c0608525b))
* **debrief:** show nvim-web-devicons icons in HUD ([15449e5](https://github.com/ruicsh/debrief.nvim/commit/15449e5d11a44ae0914e84950f56836ef3ac39d5))

## [1.5.0](https://github.com/ruicsh/debrief.nvim/compare/v1.4.1...v1.5.0) (2026-12-21)


### Features

* **debrief:** move status icons before filename and dim them ([440ea8c](https://github.com/ruicsh/debrief.nvim/commit/440ea8c5881a4c89c94061e20c0cdd4014b6b81b))

## [1.4.1](https://github.com/ruicsh/debrief.nvim/compare/v1.4.0...v1.4.1) (2026-12-21)


### Bug Fixes

* **debrief:** annotate HUD spans as integer for EmmyLua check ([cc924d6](https://github.com/ruicsh/debrief.nvim/commit/cc924d6808795e470a997aa745c70b68ae0386ee))

## [1.4.0](https://github.com/ruicsh/debrief.nvim/compare/v1.3.0...v1.4.0) (2026-12-21)


### Features

* **debrief:** add opts.debug logging to :messages ([9fb1742](https://github.com/ruicsh/debrief.nvim/commit/9fb1742deb0537b04d4c50c85837f73d8774da23))
* **debrief:** colour HUD filenames and dim line ranges ([4dc34d5](https://github.com/ruicsh/debrief.nvim/commit/4dc34d5779547bfb66ac2ba9cde31558e54d788a))
* **debrief:** handle renamed files and D/M status icons ([3267b06](https://github.com/ruicsh/debrief.nvim/commit/3267b0637ece7a21641096082846983e09e44448))

## [1.3.0](https://github.com/ruicsh/debrief.nvim/compare/v1.2.0...v1.3.0) (2026-12-20)


### Features

* **debrief:** support pi as a direct agent ([f63efa0](https://github.com/ruicsh/debrief.nvim/commit/f63efa0fd145796a34f70a707497d3c2de0d5171))

## [1.2.0](https://github.com/ruicsh/debrief.nvim/compare/v1.1.0...v1.2.0) (2026-12-20)


### Features

* **debrief:** fix review findings and add diff bases ([b98632e](https://github.com/ruicsh/debrief.nvim/commit/b98632ec23c7cfafbd0f97a01bdd30d5c7a964f4))
* **debrief:** tag deleted steps in HUD ([407a874](https://github.com/ruicsh/debrief.nvim/commit/407a8749de93b5d0dbfb81dc5609f09cddb3318e))

## [1.1.0](https://github.com/ruicsh/debrief.nvim/compare/v1.0.1...v1.1.0) (2026-12-20)


### Features

* **debrief:** bound agent runs and surface stale tours ([70f4f45](https://github.com/ruicsh/debrief.nvim/commit/70f4f4564521d21045c9640d32c0723ba9c0fc51))
* **debrief:** dim visited steps and box the why in code ([85b7ffe](https://github.com/ruicsh/debrief.nvim/commit/85b7ffe3f21daa5d0d3aa3a1893af7f8aa247644))

## [1.0.1](https://github.com/ruicsh/debrief.nvim/compare/v1.0.0...v1.0.1) (2026-12-20)


### Bug Fixes

* **hud:** substitute spinner glyph instead of redrawing popup ([dcb5c85](https://github.com/ruicsh/debrief.nvim/commit/dcb5c852a42923129166d3ac6b95eb809d4817c1))

## 1.0.0 (2026-12-20)


### Features

* **debrief:** add floating HUD debrief tour ([cf6b6bb](https://github.com/ruicsh/debrief.nvim/commit/cf6b6bb68ad047595cae16970bf3fa2cbd3a5c43))


### Bug Fixes

* **hud:** deduplicate normal-mode guicursor entry ([58ae358](https://github.com/ruicsh/debrief.nvim/commit/58ae358f45a9c3f4bff1e29f6ba855c0059182c9))
* **hud:** fall back to current window when ev.win absent ([85b78f4](https://github.com/ruicsh/debrief.nvim/commit/85b78f45b5e3b261385df8cf5420f93a7836c973))
* **tour:** treat leading-slash paths as rooted on Windows ([8c3fbfa](https://github.com/ruicsh/debrief.nvim/commit/8c3fbfa37ba7a6ec34ad301032f4af3510d4ef38))
