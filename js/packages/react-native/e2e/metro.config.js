// The packages come from this repository (link:), already built in dist/: Metro watches their folders (without
// the native code or what Gradle generates) and finds react-native and the rest in this app's node_modules.
const path = require('path');
const { getDefaultConfig, mergeConfig } = require('@react-native/metro-config');

const pkg = path.resolve(__dirname, '..');
// the session recording, which is a package of its own
const replay = path.resolve(pkg, '../react-native-replay');
const outside = (folder, of = pkg) =>
	new RegExp(`^${path.join(of, folder).replace(/[/\\.]/g, '\\$&')}([/\\\\].*)?$`);

module.exports = mergeConfig(getDefaultConfig(__dirname), {
	watchFolders: [pkg, replay],
	resolver: {
		nodeModulesPaths: [path.join(__dirname, 'node_modules')],
		blockList: [
			outside('android'),
			outside('ios'),
			outside('src'),
			outside('test'),
			outside('e2e/android'),
			outside('e2e/ios'),
			outside('android', replay),
			outside('ios', replay),
			outside('src', replay),
			outside('test', replay)
		]
	}
});
