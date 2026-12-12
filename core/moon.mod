// Learn more about moon.mod configuration:
// https://docs.moonbitlang.com/en/latest/toolchain/moon/module.html
//
// To add a dependency, run this command in your terminal:
//   moon add moonbitlang/x
//
// Or manually declare it in `import`, for example:
// import {
//   "moonbitlang/x@0.4.6",
// }
import {
  "moonbitlang/async@0.22.10",
  "moonbitlang/moonback@0.8.11",
  "moonbitlang/x@0.5.9",
  "KKKIIO/slog@0.1.0",
  "moonbitstack/mooncred@0.9.0",
  "moonbitstack/mooncrypt@0.5.3",
}

preferred_target = "native"

name = "KKKIIO/moondark"

version = "0.3.0"

readme = "README.mbt.md"

repository = "https://github.com/kkkiio/moondark"

license = "Apache-2.0"

keywords = [ "web", "backend", "framework", "http", "server" ]

description = "A Django-inspired backend framework for MoonBit, built on moonback"
