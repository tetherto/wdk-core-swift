/**
 * Worklet configuration of this repository's integration tests on JavaScriptCore.
 *
 * The same as wdk.config.js, with the other engine. Run the tests on it with
 * WDK_TEST_CONFIG=wdk.config.javascriptcore.js Scripts/test-with-frameworks.sh
 */
module.exports = {
  transport: 'bare-rpc',
  language: 'swift',

  networks: {
    ethereum: { package: '@tetherto/wdk-wallet-evm' },
    polygon: { package: '@tetherto/wdk-wallet-evm' }
  },

  options: {
    engine: 'javascriptcore',
    targets: ['darwin-arm64', 'darwin-x64']
  }
}
