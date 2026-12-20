// The test screen: the step (scenario, crash or reopen) arrives in the initial props on Android (the Intent)
// and through the app's arguments on iOS (`-step scenario`, which NSUserDefaults reads), runs once and writes
// the result to the device log (FITA_E2E), which e2e/react-native.sh reads.
import React, { useEffect } from 'react';
import { Platform, Settings, Text } from 'react-native';
import { NavigationContainer } from '@react-navigation/native';

import { createStack, navigationRef } from './navigation';
import { run } from './steps';

const Stack = createStack();

function Screen({ route }) {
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
			</Stack.Navigator>
		</NavigationContainer>
	);
}
