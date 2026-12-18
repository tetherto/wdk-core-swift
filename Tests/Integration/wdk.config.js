/**
 * Worklet configuration of this repository's integration tests.
 *
 * Scripts/test-with-frameworks.sh generates the package from it through
 * js/scripts/bootstrap-app.sh, into wdk-worklet next to this file.
 *
 * A network name is the blockchain identifier the worklet expects at runtime.
 */
module.exports = {
  transport: 'bare-rpc',
  language: 'swift',

  networks: {
    ethereum: { package: '@tetherto/wdk-wallet-evm' },
    polygon: { package: '@tetherto/wdk-wallet-evm' }
  },

  options: {
    targets: ['darwin-arm64', 'darwin-x64']
  }
}
