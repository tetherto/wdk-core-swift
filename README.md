# WdkCore

A Swift package for the [Tether WDK](https://github.com/Tetherto/wdk) (Wallet Development Kit). It gives an app an async/await API for wallet operations, key management and multi-chain calls on iOS and macOS. The wallet code runs in a JavaScript worklet inside your app; `WdkCore` starts it, talks to it and replaces it when it stops.

For the broader WDK ecosystem, see the [WDK documentation](https://docs.wdk.tether.io/).

> **1.0.0-beta.1 is a new line.** It runs on [bare-stow](https://github.com/holepunchto/bare-stow) and replaces the 0.9 setup (bundle, addons and BareKit placed by hand). Coming from 0.9, read [Migrating from 0.9](#migrating-from-09).

## How it fits together

Your app uses two Swift packages:

| Package | Where it comes from | What it holds |
| --- | --- | --- |
| `WdkCore` | this repository, by version | The API, the errors, the worklet lifecycle |
| `WdkWorklet` | generated in your repository from `wdk.config.js` | The worklet bundle, the code that starts it, the native addons, and the dependency on Bare Kit |

Your code imports `WdkWorklet`, which brings `WdkCore` with it, and creates the client with `WdkCore()`.

## Requirements

- iOS 15+ or macOS 13+. Intel (x86_64) builds need bare-kit-swift 2.5.1 or newer, see [Known limitations](#known-limitations).
- Xcode 16.3 or newer. Developed and tested on Xcode 27.1.
- To generate the worklet package: Node.js `^22.21.0` or `>=24.9.0` with npm, and git.
- To run on a device with V8: the Extended Virtual Addressing capability, which needs a paid developer team. Without one, use JavaScriptCore. See [step 3](#3-for-a-device-enable-extended-virtual-addressing).

## Setup

### 1. Describe your networks

Create `wdk.config.js` next to your `Package.swift`, your `.xcodeproj` or your `project.yml`:

```js
module.exports = {
  transport: 'bare-rpc',
  language: 'swift',

  // A network name is the identifier you pass to initializeWDK() and getAddress().
  networks: {
    ethereum: { package: '@tetherto/wdk-wallet-evm' },
    bitcoin: { package: '@tetherto/wdk-wallet-btc' }
  },

  options: {
    engine: 'v8',
    targets: ['ios-arm64', 'ios-arm64-simulator']
  }
}
```

Leave `output` out: the bundler's default is `wdk-worklet/`, next to this file, and the plugin and the script expect the package there. For macOS the targets are `darwin-arm64` and `darwin-x64`. The wallet packages you name, and `@tetherto/wdk`, are installed at their latest version. Only the worklet, the bundler and the runtime are pinned, see [`js/README.md`](js/README.md#pinned-dependencies).

### 2. Generate the worklet package

Pick the form that matches your project. All three run the same script and write the same two folders: `wdk-worklet/` (the package) and `.wdk/` (the JavaScript toolchain, which ignores itself in git).

#### A Swift package

Add `WdkCore` to your `Package.swift`, then run the command plugin:

```swift
.package(url: "https://github.com/tetherto/wdk-core-swift", from: "1.0.0-beta.1")
```

```bash
swift package --allow-writing-to-package-directory --allow-network-connections all \
  generate-wdk-worklet
```

The plugin generates `wdk-worklet/` and adds it, with its product `WdkWorklet`, to your target. Pass `--target <name>` when several targets could take it, and `--generate-only` to leave `Package.swift` alone.

**Commit `wdk-worklet/`.** A manifest that names a folder that is not there does not resolve, so a fresh clone could not even run the plugin.

#### An Xcode app project

Add this repository under **File > Add Package Dependencies**. Then right-click the project in the navigator and choose **GenerateWdkWorklet**. Xcode asks for permission to write to the project folder and to use the network. The command generates `wdk-worklet/` and adds `WdkWorklet` to your app target. If the project file is not in the shape it expects, it changes nothing and prints the step to do by hand.

Commit `wdk-worklet/` here too.

#### XcodeGen

XcodeGen writes the project file again on every run, so declare the package in `project.yml` and generate it in the pre hook:

```yaml
packages:
  WdkWorklet:
    path: wdk-worklet

options:
  preGenCommand: |
    [ -d .wdk-core-swift/.git ] || git clone --quiet --branch v1.0.0-beta.1 https://github.com/tetherto/wdk-core-swift .wdk-core-swift
    .wdk-core-swift/js/scripts/bootstrap-app.sh --app-root . --core-ref v1.0.0-beta.1

targets:
  MyApp:
    dependencies:
      - package: WdkWorklet
        product: WdkWorklet
```

Here the hook regenerates the package, so ignore it: add `wdk-worklet/` and `.wdk-core-swift/` to your `.gitignore`. [wdk-starter-swift](https://github.com/Tetherto/wdk-starter-swift) is a complete app that uses this form.

> **Until `1.0.0-beta.1` is tagged**, use the branch instead: `feat/bare-stow-core` in both lines of the hook, and a `WdkCore` entry under `packages` with the same `url` and `branch`, so that it takes the place of the release the generated package asks for.

In all three forms a second run generates nothing again and works offline while the configuration and the pinned toolchain are unchanged. `WDK_REFRESH=1` forces a new generation.

### 3. For a device: enable Extended Virtual Addressing

With V8, an app that runs on a device must be signed with the Extended Virtual Addressing capability. Without it the app ends at the first worklet start with `Fatal process out of memory: Failed to reserve virtual memory for process-wide V8 pointer compression cage`. Simulators and macOS are not affected, so the first sign is a crash on a phone.

- **In Xcode:** the app target > **Signing & Capabilities** > **+ Capability** > **Extended Virtual Addressing**. This adds `com.apple.developer.kernel.extended-virtual-addressing` to the app's entitlements.
- **It needs a paid developer team.** Xcode does not offer the capability to a free personal team.
- **With XcodeGen** the project is written again on every run: declare the entitlement in `project.yml`, or add the capability again after generating.

The package cannot do this for you, because entitlements belong to the app target. The requirement comes from the V8 build inside Bare Kit, see [chromium-prebuilds](https://github.com/holepunchto/chromium-prebuilds#readme).

**Without a paid team, use JavaScriptCore.** Set `options.engine: 'javascriptcore'` in `wdk.config.js` and generate again. It needs no capability. What you trade:

| | V8 (default) | JavaScriptCore |
| --- | --- | --- |
| On a device | Needs Extended Virtual Addressing | Runs without it. Speed not measured yet |
| iOS simulator | Worklet start and first call in about 0.9 s | About 0.4 s with its JIT, about 2 s with the JIT off. Crashes on the iOS 26.3 runtime, see [Known limitations](#known-limitations) |
| macOS | Worklet start and first call in 0.17 s | 1.9 s, and about ten times slower across the test suite |
| App size (the starter app, device build) | About 38 MB | About 13 MB |

The macOS difference shows in this repository's tests: the worklet suite takes about a second on V8 and about a minute on JavaScriptCore. Do not read the faster simulator figure as a promise for a device: in the simulator JavaScriptCore uses its JIT, and an app on a device does not get one. The figure with the JIT off is the closest we have to a device, where nothing is measured yet. The measurements are in [`js/README.md`](js/README.md#engine).

## Quick start

```swift
import WdkWorklet

let wdk = WdkCore()

// Create a wallet and show the mnemonic for backup
let entropy = try await wdk.generateEntropyAndEncrypt(wordCount: 12)
let mnemonic = try await wdk.getMnemonicFromEntropy(
    encryptedEntropy: entropy.encryptedEntropyBuffer,
    encryptionKey: entropy.encryptionKey
)

// Initialize the wallet with your networks
let config = """
{
    "networks": {
        "ethereum": {
            "blockchain": "ethereum",
            "config": { "chainId": 1, "provider": "https://eth-mainnet.example.com" }
        }
    }
}
"""
try await wdk.initializeWDK(
    encryptionKey: entropy.encryptionKey,
    encryptedSeed: entropy.encryptedSeedBuffer,
    config: config
)

let address = try await wdk.getAddress(network: "ethereum")
let balance = try await wdk.getBalance(network: "ethereum")

// Lock the wallet: wipes the seed, keeps the worklet running
try await wdk.dispose()
```

## API

`WdkCore` is `Sendable`: one instance can be shared between tasks and actors. The worklet starts with the first call.

| Method | Description |
| --- | --- |
| `WdkCore(startTimeout:)` | Creates the client. `startTimeout` is how long a worklet may take to start (default 20 s) |
| `workletStart()` | Starts the worklet now instead of on the first call |
| `shutdown()` | Stops the worklet and returns its exit code. The next call starts a new one |
| `generateEntropyAndEncrypt(wordCount:)` | New mnemonic (12 or 24 words). Returns an `EntropyResult`: `encryptionKey`, `encryptedSeedBuffer`, `encryptedEntropyBuffer` |
| `getMnemonicFromEntropy(encryptedEntropy:encryptionKey:)` | Decrypts the entropy to the mnemonic phrase |
| `getSeedAndEntropyFromMnemonic(mnemonic:)` | Converts an existing mnemonic to the same three encrypted values |
| `initializeWDK(encryptionKey:encryptedSeed:config:)` | Initializes the wallet with keys and network configuration |
| `registerWallet(config:)` | Adds wallets to an initialized wallet. Returns the blockchains registered |
| `registerProtocol(config:)` | Adds a protocol to an initialized wallet |
| `resetWallets(config:)` | Registers some networks again with a new configuration, keeping the seed |
| `dispose(blockchains:)` | Wipes the seed and the wallets, or only the named blockchains. The worklet keeps running |
| `getAddress(network:accountIndex:timeout:)` | The account address, as a string |
| `getBalance(network:accountIndex:timeout:)` | The account balance, as a string |
| `callMethod(methodName:network:accountIndex:args:options:timeout:)` | Calls any method of an account |
| `callModule(methodName:module:args:timeout:)` | Calls a method of a module bundled with the worklet |
| `moduleEvents(module:)` | An `AsyncStream` of the events the modules send, of one module or of all |

Every method apart from the initializer is `async`, and all but `shutdown()` and `moduleEvents` can throw. `config`, `args` and `options` are JSON strings. `callMethod` and `callModule` return the result as parsed JSON (`Any`).

### Deadlines

| Calls | Deadline |
| --- | --- |
| `workletStart`, `generateEntropyAndEncrypt`, `getMnemonicFromEntropy`, `getSeedAndEntropyFromMnemonic` | 30 s (`WdkCore.defaultReadTimeout`) |
| `getAddress`, `getBalance` | `timeout`, 30 s by default |
| `callMethod`, `callModule` | `timeout`, none by default |
| `initializeWDK`, `registerWallet`, `registerProtocol`, `resetWallets`, `dispose` | none |

`callMethod` has no default because the core cannot tell a read from a send by the method name. Pass `timeout:` yourself for reads, and leave it out for anything that signs or sends.

`timeout` is in seconds. `nil` waits without a deadline, and a negative value counts as 0. A first call also waits for the worklet to start, which has its own limit (`startTimeout`).

A call that runs out of time throws `WDKError.timeout` and the worklet keeps running. **A send that timed out can still go out**: check the account before sending again.

### Cancelling a call

There is no cancel method: cancel the Swift task that awaits the call.

```swift
let balance = Task { try await wdk.getBalance(network: "ethereum") }

// later, for example when the user leaves the screen
balance.cancel()

do {
    _ = try await balance.value
} catch is CancellationError {
    // the call was cancelled; the worklet keeps running
}
```

The call throws `CancellationError`, not a `WDKError`, and the worklet is told to stop handling the request. A method that already started may still finish, so the rule for sends is the same as for a timeout. A call made in SwiftUI's `.task` is cancelled this way when its view goes away.

## Errors

```swift
public enum WDKError: Error {
    case worklet(WorkletFailure)       // the worklet answered with an error
    case timeout                       // no answer within the deadline
    case workletStopped(WorkletStop)   // the worklet could not start, died or was shut down
    case invalidResponse(String)       // an answer the core cannot read
}
```

A `WorkletFailure` carries `code`, `name`, `message`, `details` and `reason`, so you can branch without reading the message:

```swift
do {
    _ = try await wdk.callMethod(methodName: "sendTransaction", network: "bitcoin", args: args)
} catch WDKError.worklet(let failure) where failure.reason == "INSUFFICIENT_BALANCE" {
    // failure.code == .walletError, failure.name == "TransactionError"
} catch WDKError.worklet(let failure) where failure.code == .wdkManagerInit {
    // no wallet in the worklet: call initializeWDK again
}
```

The codes are `internalError`, `wdkManagerInit`, `badRequest`, `methodNotAllowed`, `decryptionFailed`, `walletError`, `protocolError` and `moduleError`. `details` holds the simple properties of the thrown error, for example the `code` and `shortMessage` of an ethers error.

A `WorkletStop` carries `message`, and where bare-stow reports them a `code` such as `"WORKER_EXITED"` and the `exitCode`. A cancelled call throws `CancellationError` instead of a `WDKError`.

## When the worklet stops

- **It is replaced on the next call**, not at once. The calls that were waiting, and the wallet changes queued behind them, throw `workletStopped`.
- **A new worklet has no wallet.** Every wallet call answers `wdkManagerInit` until you call `initializeWDK` again. The core does not keep your keys to do it for you.
- **The first call after a death either throws once or is already answered by the new worklet.** Handle both: treat `workletStopped` and `wdkManagerInit` as "initialize again". Initialize once for all the calls that are waiting: a second `initializeWDK` while reads are running can make a read fail with `walletError`.
- **`initializeWDK` can return while the worklet is going away.** If a shutdown or a death overlaps it, the call may succeed on a worklet that is gone a moment later. The next call then answers `wdkManagerInit`.
- **To lock or switch a wallet, use `dispose()`**, which keeps the worklet. `shutdown()` is for releasing the worklet itself.
- **Wallet changes run in order.** `initializeWDK`, `registerWallet`, `registerProtocol`, `resetWallets` and `dispose` made on one instance are sent one after another. Other calls run concurrently.

## Known limitations

- **JavaScriptCore crashes on the iOS 26.3 simulator runtime.** On runtime 26.3.1 (23D8133) the starter app ended inside the system JavaScriptCore within a second of launch in 3 of 6 runs, two of them in `JSRopeString::resolveToBuffer`. A build that crashed there finished 25 of 25 runs on the iOS 26.5 runtime, and it ran on a device. With JavaScriptCore, use another simulator runtime. Details in [`js/README.md`](js/README.md#engine).
- **JavaScriptCore is about ten times slower than V8 on macOS.** See [step 3](#3-for-a-device-enable-extended-virtual-addressing).
- **Intel (x86_64) needs bare-kit-swift 2.5.1.** The generated package also accepts 2.5.0, which does not link for x86_64; if your `Package.resolved` has 2.5.0, update your packages. x86_64 builds link on 2.5.1 but have not been run.
- **A worklet that ends without `shutdown()` leaves about one thread behind.** Ten worklets ended from outside the core left 11 more threads on V8 and 13 on JavaScriptCore (iOS 26.5 simulator). `shutdown()` does not: 200 stop and start cycles added about four threads in all, and the memory came back.
- **A worklet that fails while loading ends the app.** A damaged bundle aborts the process before Swift can catch anything. Errors in a running worklet do not.
- **Module events have not been run against a real module yet.** `callModule` and `moduleEvents` are tested against a stand-in worklet, and events are not guaranteed to arrive in the order they were sent.
- **Not run yet:** V8 on a physical device with Extended Virtual Addressing (the one V8 run so far was signed without it and ended at the worklet start; the device runs that passed used JavaScriptCore), Xcode 16.3 itself.
- **The command plugin is compiled in every build** of an app that depends on this package. It does not run during a build.

## Migrating from 0.9

| 0.9 | 1.0.0-beta.1 |
| --- | --- |
| Bundle, addon frameworks and `BareKit.xcframework` placed in the app | One generated package, `wdk-worklet/` |
| `import WdkCore`, `WdkCore(bundleName:bundlePath:)` | `import WdkWorklet`, `WdkCore()` |
| `transport: 'jsonrpc'` in `wdk.config.js` | `transport: 'bare-rpc'`, `language: 'swift'` |
| `WDKError.ipcError`, `.rpcError(code:message:)`, `.bundleNotFound` | `.workletStopped`, `.worklet`, and nothing for the bundle |
| A call with no answer waits forever | Read calls throw `.timeout` after 30 s |
| An instance is never torn down; a failed one is dead | `shutdown()`; a stopped worklet is replaced on the next call |
| `nonisolated(unsafe)` to share an instance in Swift 6 | `WdkCore` is `Sendable` |
| iOS 14 | iOS 15, Xcode 16.3 or newer |
| No capability needed on a device | Extended Virtual Addressing on the app, see [step 3](#3-for-a-device-enable-extended-virtual-addressing) |
| `bootstrap-app.sh --platform … --engine …` | `bootstrap-app.sh --app-root`; the engine and the hosts come from `options` |

Every other method keeps its name, its parameters and its result type. The texts of `localizedDescription` are unchanged.

## Running the tests

```bash
./Scripts/test-with-frameworks.sh
```

It runs the unit tests, which need no worklet, then generates the worklet package of [`Tests/Integration`](Tests/Integration) and runs the tests against a real worklet on macOS. Arguments are passed on to `swift test`. `WDK_TEST_CONFIG=wdk.config.javascriptcore.js` runs the worklet tests on JavaScriptCore. The pinned toolchain is described in [`js/README.md`](js/README.md).

## License

Apache-2.0
