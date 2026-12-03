// Copyright 2026 Tether Operations Limited
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.
'use strict'

// What wdk-core-swift adds to the package the bundler generates: the WdkCore initializer that
// starts the worklet of that package, and the dependency on this package. Passed to
// `wdk-worklet-bundler generate --client-extension` by scripts/bootstrap-app.sh.

/**
 * The oldest release of wdk-core-swift the generated package works with. Bump it at each
 * release that changes `WdkCore.init(start:)` or `WdkSession`.
 */
const CORE_VERSION = '1.0.0-beta.1'

const CORE_URL = 'https://github.com/tetherto/wdk-core-swift'

/** The seconds the generated initializer waits for the worklet to be ready, by default. */
const DEFAULT_START_TIMEOUT = 20

const source = `
@_exported import WdkCore

extension WdkCore {
  /// Creates a core that runs the worklet of this package.
  ///
  /// The worklet starts with the first call made on the instance.
  ///
  /// - Parameter startTimeout: The seconds to wait for the worklet to be ready.
  public convenience init(startTimeout: TimeInterval = ${DEFAULT_START_TIMEOUT}) {
    self.init(start: { register in
      let started = try await start(timeout: startTimeout, handlers: register)
      return WdkSession(rpc: started.rpc, ipc: started.ipc)
    })
  }
}
`

module.exports = {
  name: 'wdk-core-swift',
  languages: {
    swift: {
      /**
       * @returns {{ source: string, dependencies: Record<string, { url: string, from: string, products: string[] }> }}
       *   The Swift source appended to the generated client, and the packages it needs.
       */
      generate () {
        return {
          source,
          dependencies: {
            'wdk-core-swift': {
              url: CORE_URL,
              from: CORE_VERSION,
              products: ['WdkCore']
            }
          }
        }
      }
    }
  }
}
