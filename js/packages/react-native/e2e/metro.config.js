// The package comes from the folder above (link:..), already built in dist/: Metro watches its folder (without
// the native code or what Gradle generates) and finds react-native and the rest in this app's node_modules.
const path = require('path');
const { getDefaultConfig, mergeConfig } = require('@react-native/metro-config');

const pkg = path.resolve(__dirname, '..');
const outside = (folder) =>
	new RegExp(`^${path.join(pkg, folder).replace(/[/\\.]/g, '\\$&')}([/\\\\].*)?$`);

module.exports = mergeConfig(getDefaultConfig(__dirname), {
	watchFolders: [pkg],
	resolver: {
		nodeModulesPaths: [path.join(__dirname, 'node_modules')],
		blockList: [
			outside('android'),
			outside('ios'),
			outside('src'),
			outside('test'),
			outside('e2e/android'),
			outside('e2e/ios')
		]
	}
});
