// The real React Navigation, with a minimal stack navigator (its own stack router, without
// react-native-screens): the SDK catches the screens through the `ref`, as in a customer's app.
import React from 'react';
import {
	createNavigationContainerRef,
	createNavigatorFactory,
	StackRouter,
	useNavigationBuilder
} from '@react-navigation/native';

export const navigationRef = createNavigationContainerRef();

function Stack({ id, initialRouteName, children, screenOptions }) {
	const { state, descriptors, NavigationContent } = useNavigationBuilder(StackRouter, {
		id,
		initialRouteName,
		children,
		screenOptions
	});
	const route = state.routes[state.index];
	return <NavigationContent>{descriptors[route.key].render()}</NavigationContent>;
}

export const createStack = createNavigatorFactory(Stack);
