// How a customer's app starts Fita: in index.js, before AppRegistry, with React Navigation's `ref`. The
// public key, the host and the run come from the test (generated/config.json, written by
// e2e/react-native.sh before building the app).
import { AppRegistry } from 'react-native';
import { fita } from '@fita-sh/react-native';

import App from './App';
import { navigationRef } from './navigation';
import { before } from './steps';
import config from './generated/config.json';

fita.init({
	key: config.key,
	host: config.host,
	release: config.release,
	navigation: navigationRef,
	tracePropagationTargets: config.shop ? [config.shop] : []
});
// right after init, before the flags arrive: the scenario checks this answer
before.newCheckout = fita.flag('new-checkout', false);

AppRegistry.registerComponent('FitaScenario', () => App);
