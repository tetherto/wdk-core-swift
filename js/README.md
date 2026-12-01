# js: the worklet toolchain

This directory pins the JavaScript side of `WdkCore` and generates the Swift package an app needs next to it: `wdk-worklet`, with the worklet bundle, the code that starts it and the native addons.

You rarely run anything here by hand. The command plugin, an XcodeGen pre hook and this repository's tests all call `scripts/bootstrap-app.sh` (see the [setup](../README.md#setup)).

## Files

| File | Purpose |
| ---- | ------- |
| `package.json`, `package-lock.json` | The pinned toolchain: bundler, worklet, runtime. See [Pinned dependencies](#pinned-dependencies). |
| `client-extension.js` | What this package adds to the generated client: the `WdkCore()` initializer and the dependency on `wdk-core-swift`. |
| `scripts/bootstrap-app.sh` | Generates the package for an app. `--help` lists the options. |

## What a run does

`bootstrap-app.sh --app-root <dir> [--config <file>] [--core-ref <ref>]`:

1. Copies the pinned `package.json` and lockfile into `<dir>/.wdk` and installs them there. The folder holds a `.gitignore` of its own.
2. Runs [`@tetherto/wdk-worklet-bundler`](https://github.com/tetherto/wdk-worklet-bundler) on `<dir>/wdk.config.js` with `client-extension.js`. The bundler first installs `@tetherto/wdk` and the packages the configuration names into `.wdk`, then writes the package to `wdk-worklet`, next to the configuration.

Nothing is written into this checkout. Things worth knowing:

- **Repeat runs are instant and work offline** while the configuration, the pinned toolchain and the scripts are unchanged and the package is in place. `WDK_REFRESH=1` skips that check.
- **`--core-ref`** is for a clone the app's build keeps for itself: the checkout is switched to that branch, tag, version or commit first. It refuses a checkout with local changes.
- **The generated package brings Bare Kit** through [bare-kit-swift](https://github.com/holepunchto/bare-kit-swift). Nothing is downloaded by this script apart from the npm packages.

## The worklet configuration

| Field | Meaning |
| ----- | ------- |
| `transport` | `'bare-rpc'`. It is the transport `WdkCore` speaks. |
| `language` | `'swift'`. |
| `networks` | The key is the network name you use at runtime (`initializeWDK`, `getAddress(network:)`). `package` is the wallet package that serves it. |
| `options.targets` | The hosts to build for. iOS: `ios-arm64`, `ios-arm64-simulator`, `ios-x64-simulator`. macOS: `darwin-arm64`, `darwin-x64`. |
| `options.engine` | `'v8'` (default) or `'javascriptcore'`, see below. |

A configuration must not have an `output` section.

## Engine

**V8** is the default. On a device it needs the Extended Virtual Addressing capability, which a free personal team cannot enable, see [the setup](../README.md#3-for-a-device-enable-extended-virtual-addressing).

**JavaScriptCore** needs no capability, so it is the engine to use when your team cannot enable one. Set `options.engine: 'javascriptcore'`; the generated package then needs Swift tools 6.1 and selects the engine with a package trait of bare-kit-swift. Checked on 2026-11-30:

- A device (iPhone 15 Pro, iOS 27.2.1, signed by a free personal team): the flows of the starter app pass, time in the background included. No timing was taken.
- iOS simulator: a worklet start and a first call take 0.3 to 0.7 s, against 0.8 to 1.1 s on V8. JavaScriptCore uses its JIT there, which an app on a device does not get, so do not expect this figure on a device. With the JIT switched off (`SIMCTL_CHILD_JSC_useJIT=false`) the same step takes 1.9 to 2.1 s, about twice the time of V8.
- macOS: this repository's worklet suite passes, about ten times slower than V8 (one worklet start and a first call take 1.9 s against 0.17 s; the suite takes about a minute against a second).
- iOS 26.3 simulator (runtime 26.3.1, build 23D8133, under Xcode 27.1): the starter app crashes inside the system JavaScriptCore within a second of launch, in 3 of 6 runs: two in `JSRopeString::resolveToBuffer`, one on a pointer authentication trap. A build that crashed there finished 25 of 25 runs on the iOS 26.5 runtime (23F77). The same crash was seen on the 0.9 line; [#22](https://github.com/tetherto/wdk-core-swift/issues/22), now closed, has that investigation.
- On the 26.3.1 runtime Safari's own web content process crashed once in the same function, with no Bare code in it, so the fault is likely in that simulator runtime.

An app can only include one engine.

## Pinned dependencies

[`package.json`](./package.json) pins what the generated package and `WdkCore` must agree on, and `package-lock.json` is committed, so a fresh clone resolves the same toolchain. Run `./Scripts/test-with-frameworks.sh` before changing any of them.

- **`@tetherto/wdk-worklet-bundler` and `@tetherto/pear-wrk-wdk` are pinned to commits** until the releases with the bare-stow work are published. They decide the commands `WdkCore` sends and the package it runs.
- **`bare-stow-runtime` 0.1.2 and `bare-wdk-runtime` 3.0.2** are the runtime the worklet runs on.
- **`bare-node-runtime` is redirected to `bare-wdk-runtime`** by an override. The published wallet packages still import the old name, which does not run on JavaScriptCore.

**`@tetherto/wdk` and the wallet and protocol packages are not pinned.** The bundler installs the ones your configuration needs at their latest version, the first time it runs. They stay at that version in `.wdk` until the pinned toolchain changes or you delete the folder. To hold one at a version, add it to `package.json` in a fork of this repository.

Last run with `@tetherto/wdk` 1.0.0-beta.23, `@tetherto/wdk-wallet-evm` 1.0.0-beta.27 and `@tetherto/wdk-wallet-btc` 1.0.0-beta.18.
