// The test screen: the step (scenario, crash or reopen) arrives in the initial props on Android (the Intent)
// and through the app's arguments on iOS (`-step scenario`, which NSUserDefaults reads), runs once and writes
// the result to the device log (FITA_E2E), which e2e/react-native.sh reads.
import React, { useEffect } from 'react';
import { Platform, Settings, Text } from 'react-native';
import { NavigationContainer } from '@react-navigation/native';

import { createStack, navigationRef } from './navigation';
import { ReplayScreen, REPLAY_ROUTES } from './replay';
import { run } from './steps';

const Stack = createStack();

function Screen({ route }) {
	return <Text>{route.name}</Text>;
}

// a screen that takes 300 ms to draw: the device traces have to say at least that
function Slow({ route }) {
	const until = Date.now() + 300;
	while (Date.now() < until);
	return <Text>{route.name}</Text>;
}

export default function App(props) {
	const step = props.step || (Platform.OS === 'ios' ? Settings.get('step') : '');
	useEffect(() => {
		run(step);
	}, [step]);
	return (
		<NavigationContainer ref={navigationRef}>
			<Stack.Navigator initialRouteName="home">
				<Stack.Screen name="home" component={Screen} />
				<Stack.Screen name="checkout" component={Screen} />
				<Stack.Screen name="slow" component={Slow} />
				{REPLAY_ROUTES.map((name) => (
					<Stack.Screen key={name} name={name} component={ReplayScreen} />
				))}
			</Stack.Navigator>
		</NavigationContainer>
	);
}
