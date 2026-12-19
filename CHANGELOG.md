# Changelog

## [0.2.0](https://github.com/GodSpeedAI/swe_seed/compare/v0.1.0...v0.2.0) (2026-12-19)


### Features

* **federation:** ask the Context Kernel for context from the command line ([#21](https://github.com/GodSpeedAI/swe_seed/issues/21)) ([a774b27](https://github.com/GodSpeedAI/swe_seed/commit/a774b276c7977aa86f20591a978adaa2b81f01c8))

## 0.1.0 (2026-12-19)


### Features

* canonicalize SEA federation envelopes ([e6242cc](https://github.com/GodSpeedAI/swe_seed/commit/e6242cc93033aebcf3abc7944a6868730fda94f1))
* **cep:** consume and bind the canonical godspeed.context_bundle ([02b3810](https://github.com/GodSpeedAI/swe_seed/commit/02b38108af24e18e401eaeb5160e482aa3d0c845))
* Enhance harness with eval functionality and validation checks ([211b44a](https://github.com/GodSpeedAI/swe_seed/commit/211b44aab5e0dbb1ff1a3cd021ad7c19a9c660b0))
* **eval:** export a command_check as a digest-pinned proof (eval proof) ([#6](https://github.com/GodSpeedAI/swe_seed/issues/6)) ([082d41b](https://github.com/GodSpeedAI/swe_seed/commit/082d41b1b26b8550403a6fee14e07208fa67d652))
* **federation:** pin world_ref across E1-E7 and surface context completeness ([a1a3c3d](https://github.com/GodSpeedAI/swe_seed/commit/a1a3c3d2499b540e0c17b62aacdddc7880b2df55))
* Implement context budget and hooks runtime ([276d885](https://github.com/GodSpeedAI/swe_seed/commit/276d885dda40daad8f7425940fdc48abaf26e13d))
* implement ProjectSeed and SeedRegeneration functionality ([cc3249d](https://github.com/GodSpeedAI/swe_seed/commit/cc3249d419dd76b547d296cd02d49dabf5a01cc9))
* **native:** swe-seed init, native candidate workflow, clean-room smoke ([#13](https://github.com/GodSpeedAI/swe_seed/issues/13)) ([f893a47](https://github.com/GodSpeedAI/swe_seed/commit/f893a473050647ba655938602e9b54426881c5b7))
* Update .gitignore and add configuration files for agent tracking and Serena project setup ([dd1f82d](https://github.com/GodSpeedAI/swe_seed/commit/dd1f82d84f01e4a18a30485c2a936c3a80b336be))


### Bug Fixes

* add evidence and recommendations for critical project audit findings ([869fa0c](https://github.com/GodSpeedAI/swe_seed/commit/869fa0cda82941e091333f3786e5aa1bd9777c1a))
* address registry provenance review ([a3d6ef4](https://github.com/GodSpeedAI/swe_seed/commit/a3d6ef4f5ccf43897b7abb760486b4a241e75dc0))
* Ensure consistent formatting across template files and scripts ([924800e](https://github.com/GodSpeedAI/swe_seed/commit/924800e4a7f994ed3c35622fd7152d51122a5760))
* **eval:** artifact_consistency verifies the recorded sha256, fails closed without one ([#5](https://github.com/GodSpeedAI/swe_seed/issues/5)) ([6d43dd0](https://github.com/GodSpeedAI/swe_seed/commit/6d43dd0762c20adb091944697c86964070c647db))
* **federation:** hash bundle integers exactly as Context Kernel does ([#12](https://github.com/GodSpeedAI/swe_seed/issues/12)) ([232e02d](https://github.com/GodSpeedAI/swe_seed/commit/232e02d577f333b79e14fc8432716c1842045c77))
* include ruff in python dependencies ([e379d1a](https://github.com/GodSpeedAI/swe_seed/commit/e379d1a3f3cadb5914ccf3d182776d7b4034c9ef))
* **ledger:** anchor trace chains to detect truncation ([#9](https://github.com/GodSpeedAI/swe_seed/issues/9)) ([15ff259](https://github.com/GodSpeedAI/swe_seed/commit/15ff2590e9a7f7f7dcbe18e3a0be7a81d315c5ef))
* **ledger:** refuse append over a mismatched head anchor ([9fc0dc0](https://github.com/GodSpeedAI/swe_seed/commit/9fc0dc0eafa94c9594aba45404935a53c81a02f6))
* normalize doctor golden baseline state ([74da38a](https://github.com/GodSpeedAI/swe_seed/commit/74da38a477cc8ccb6186644124ae2fd8c8082833))
* pin pnpm for github actions ([b0ce153](https://github.com/GodSpeedAI/swe_seed/commit/b0ce153c7f72cb36dbc4bb7c3ab33033b4012cba))
* restore portable rust harness install flow ([7603dbb](https://github.com/GodSpeedAI/swe_seed/commit/7603dbb34a4cc2f066f708f9133f1d1ed103a2bd))
* **trace-ledger:** self-healing two-phase anchors and signed anchor file ([#11](https://github.com/GodSpeedAI/swe_seed/issues/11)) ([596b20f](https://github.com/GodSpeedAI/swe_seed/commit/596b20f0d88ba52e73b54b68e30fb93b48437c51))
* use committed route golden fixture ([7f2b7a7](https://github.com/GodSpeedAI/swe_seed/commit/7f2b7a7a37542338dde8fe72e43c7936c1468943))
