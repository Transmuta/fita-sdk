// The screens of the session recording's test: each one is opened with a secret and then with another of the same length,
// and with other answers. e2e/react-native-replay.mjs takes the real screens, touches where this file says, and compares
// the pictures that leave.
import React, { useEffect, useRef, useState } from 'react';
import {
	Animated,
	Easing,
	FlatList,
	Image,
	Keyboard,
	Modal,
	PixelRatio,
	Platform,
	Pressable,
	ScrollView,
	Settings,
	StyleSheet,
	Switch,
	Text,
	TextInput,
	TouchableOpacity,
	View
} from 'react-native';
import { fita } from '@fita-sh/react-native';

import { navigationRef } from './navigation';
import { PHOTOS } from './photos';
import config from './generated/config.json';

// the same digits in another order, in each half, and `tabular-nums` in the text of the screens: in the iPhone's font they
// are not all of the same width
const SECRETS = { a: '47119034', b: '17414309' };
const STILL = [
	'shop',
	'answers',
	'colours',
	'bottom',
	'keypad',
	'modal',
	'keyboard',
	'shown',
	'pin'
];
const MOVING = ['scrolling', 'animating', 'moving-shown'];
export const REPLAY_ROUTES = [...STILL.flatMap((name) => [`${name}-a`, `${name}-b`]), ...MOVING];

/** What the test looks at in each screen: it stays this long. */
const LOOK_MS = 9000;
const wait = (ms) => new Promise((r) => setTimeout(r, ms));

const isIos = Platform.OS === 'ios';

/** Where to touch in each screen, by its name. */
const targets = {};
/** The place of a view, once it is there: in pixels of the screen, or in points on iOS. */
function aim(name) {
	return (view) => {
		if (!view) return;
		setTimeout(() => {
			view.measureInWindow((x, y, w, h) => {
				const px = (v) => (isIos ? v : Math.round(PixelRatio.getPixelSizeForLayoutSize(v)));
				(targets[name] ??= []).push([px(x + w / 2), px(y + h / 2)]);
			});
		}, 1500);
	};
}

function Tabs() {
	return (
		<View role="tablist" style={s.tabs}>
			{['Items', 'Delivery', 'Payment'].map((name, i) => (
				<View key={name} style={s.grow}>
					<Pressable role="tab" aria-selected={i === 0} style={s.tab}>
						<Text style={i === 0 ? s.blue : s.grey}>{name}</Text>
					</Pressable>
				</View>
			))}
		</View>
	);
}

function Row({ secret, i }) {
	return (
		<View style={s.row}>
			<Image source={{ uri: PHOTOS[secret] }} style={s.photo} />
			<View style={s.grow}>
				<Text style={s.title}>
					{i % 2 ? 'Notebook, dotted ' : 'Ceramic mug '}
					<Text style={s.bold}>{secret}</Text>
				</Text>
				<Text style={s.grey}>
					Document {secret}, card ending in {secret.slice(4)}
				</Text>
				<Text style={s.price}>R$ {secret}</Text>
			</View>
		</View>
	);
}

const ROWS = Array.from({ length: 40 }, (_, i) => i);

function Shop({ secret, name, list }) {
	return (
		<>
			<Tabs />
			<FlatList
				ref={list}
				data={ROWS}
				keyExtractor={String}
				renderItem={({ item }) => <Row secret={secret} i={item} />}
				style={s.grow}
			/>
			<TextInput defaultValue={`Coupon ${secret}`} style={s.field} />
			<Pressable ref={aim(name)} style={s.pay} onPress={() => {}}>
				<Text style={s.payText}>Pay {secret}</Text>
			</Pressable>
		</>
	);
}

/** Every thing to pick that says what it is. */
function Answers({ side, name }) {
	const first = side === 'a';
	return (
		<ScrollView style={s.grow} contentContainerStyle={s.pad}>
			<Text style={s.title}>Do you smoke?</Text>
			{['Yes', 'No'].map((text, i) => {
				const checked = first === (i === 0);
				return (
					<Pressable
						key={text}
						ref={i === 0 ? aim(name) : undefined}
						accessibilityRole="radio"
						accessibilityState={{ checked }}
						style={s.option}
					>
						<View style={s.ring}>{checked && <View style={s.dot} />}</View>
						<Text>{text}</Text>
					</Pressable>
				);
			})}
			<View style={s.line}>
				<Text style={s.grow}>I take medicines</Text>
				<Switch value={first} />
			</View>
			<Pressable
				role="checkbox"
				aria-checked={first}
				style={[s.option, first && { backgroundColor: '#1f4fd8' }]}
			>
				<Text>{first ? '✓' : ' '} Diabetes</Text>
			</Pressable>
			<View style={s.wrap}>
				{['Light', 'Medium', 'Heavy'].map((text, i) => {
					const selected = i === (first ? 0 : 2);
					return (
						// as in a FlatList: each one in a view of its own
						<View key={text}>
							<TouchableOpacity
								accessibilityState={{ selected }}
								style={[s.chip, selected && s.chosen]}
								onPress={() => {}}
							>
								<Text style={selected && s.white}>{text}</Text>
							</TouchableOpacity>
						</View>
					);
				})}
			</View>
			<View
				role="progressbar"
				accessibilityValue={{ min: 0, max: 100, now: first ? 20 : 90 }}
				style={s.bar}
			>
				<View style={{ width: first ? '20%' : '90%', height: 12, backgroundColor: '#1b7f3b' }} />
			</View>
		</ScrollView>
	);
}

/** The same, with nothing but the colours to say which one was picked. */
function Colours({ side, name }) {
	const first = side === 'a';
	return (
		<View style={s.pad}>
			<View style={s.wrap}>
				{['Morning', 'Noon', 'Night'].map((text, i) => (
					<Pressable
						key={text}
						ref={i === 0 ? aim(name) : undefined}
						style={[s.chip, i === (first ? 0 : 1) && s.chosen]}
					>
						<Text style={i === (first ? 0 : 1) && s.white}>{text}</Text>
					</Pressable>
				))}
			</View>
			{['Pix', 'Card', 'Cash'].map((text, i) => (
				<Pressable key={text} style={[s.card, i === (first ? 2 : 0) && s.edged]}>
					<Text>{text}</Text>
				</Pressable>
			))}
			<View>
				{['Alone', 'With someone'].map((text, i) => (
					<Pressable key={text} style={s.option}>
						<View style={s.ring}>{first === (i === 0) && <View style={s.dot} />}</View>
						<Text>{text}</Text>
					</Pressable>
				))}
			</View>
		</View>
	);
}

/**
 * A yes and a no at the bottom, from side to side, as tabs would be: the ones that say what they are, and the ones that
 * only have colours.
 */
function Bottom({ side, name }) {
	const first = side === 'a';
	return (
		<>
			<Text style={[s.title, s.grow]}>Do you smoke?</Text>
			{[true, false].map((says) => (
				<View key={String(says)} style={s.tabs}>
					{['Yes', 'No'].map((text, i) => {
						const mine = first === (i === 0);
						return (
							<Pressable
								key={text}
								ref={i === 0 ? aim(name) : undefined}
								accessibilityRole="button"
								accessibilityState={says ? { selected: mine } : undefined}
								style={[s.tab, s.grow, mine && s.chosen]}
							>
								<Text style={mine ? s.white : s.grey}>{text}</Text>
							</Pressable>
						);
					})}
				</View>
			))}
		</>
	);
}

function Keypad({ secret, name }) {
	const [digits] = useState(secret.slice(0, 4));
	return (
		<View style={s.pad}>
			<Text style={s.title}>Your PIN {digits}</Text>
			<View style={s.keys}>
				{['1', '2', '3', '4', '5', '6', '7', '8', '9', '', '0', '⌫'].map((key, i) => (
					<Pressable
						key={key + i}
						ref={key === secret[0] ? aim(name) : undefined}
						style={[s.key, key === secret[0] && { backgroundColor: '#1f4fd8' }]}
					>
						<Text style={s.keyText}>{key}</Text>
					</Pressable>
				))}
			</View>
		</View>
	);
}

function Sheet({ secret, name }) {
	return (
		<>
			<Shop secret={secret} />
			<Modal transparent visible animationType="none" onRequestClose={() => {}}>
				<View style={s.shade}>
					<View style={s.sheet}>
						<Text style={s.title}>Cancel order {secret}?</Text>
						<Text style={s.grey}>The refund goes to the card ending in {secret.slice(4)}.</Text>
						<Pressable ref={aim(name)} style={s.pay}>
							<Text style={s.payText}>Cancel {secret}</Text>
						</Pressable>
					</View>
				</View>
			</Modal>
		</>
	);
}

function Typing({ secret }) {
	const field = useRef(null);
	useEffect(() => {
		const later = setTimeout(() => field.current?.focus(), 500);
		return () => {
			clearTimeout(later);
			Keyboard.dismiss();
		};
	}, []);
	return (
		<View style={s.pad}>
			<TextInput ref={field} defaultValue={secret} keyboardType="number-pad" style={s.field} />
			<TextInput defaultValue={secret} secureTextEntry style={s.field} />
			<TextInput defaultValue={`${secret}\n${secret}`} multiline style={s.field} />
		</View>
	);
}

/** A piece the app shows, with what stays covered in it, and one that goes over it. */
function Shown({ secret, moves }) {
	const [y] = useState(() => new Animated.Value(0));
	useEffect(() => {
		if (!moves) return undefined;
		const loop = Animated.loop(
			Animated.timing(y, { toValue: -160, duration: 700, useNativeDriver: true })
		);
		loop.start();
		return () => loop.stop();
	}, [moves, y]);
	return (
		<View style={s.pad}>
			<View nativeID="fita-show" style={s.card}>
				<Text style={s.title}>Free delivery on this week&apos;s orders</Text>
				<Text>Until Sunday, in every city, for orders above 99.</Text>
				<TextInput defaultValue={secret} style={s.field} />
				<View testID="fita-cover" style={s.card}>
					<Text>Yours: {secret}</Text>
				</View>
			</View>
			<Animated.View style={{ transform: [{ translateY: y }] }}>
				<Text style={s.title}>Balance {secret}</Text>
			</Animated.View>
			{/* cut by its parent, over what comes before it: outside, nothing of it is on the screen */}
			<View style={s.cut}>
				<View style={s.long}>
					<Text style={s.title}>{secret}</Text>
				</View>
			</View>
		</View>
	);
}

function Moving({ secret }) {
	const [t] = useState(() => new Animated.Value(0));
	useEffect(() => {
		const loop = Animated.loop(
			Animated.timing(t, {
				toValue: 1,
				duration: 1500,
				easing: Easing.linear,
				useNativeDriver: true
			})
		);
		loop.start();
		return () => loop.stop();
	}, [t]);
	const to = (outputRange) => t.interpolate({ inputRange: [0, 0.5, 1], outputRange });
	return (
		<View style={s.pad}>
			{[0, 1, 2].map((i) => (
				<Animated.View
					key={i}
					style={{
						opacity: to([1, 0.4, 1]),
						transform: [
							{ translateX: to([0, 160, 0]) },
							{ rotate: to(['0deg', '180deg', '360deg']) },
							{ scale: to([1, 1.6, 1]) }
						]
					}}
				>
					<Row secret={secret} i={i} />
				</Animated.View>
			))}
		</View>
	);
}

function Scrolling({ secret }) {
	const list = useRef(null);
	useEffect(() => {
		let at = 0;
		const each = setInterval(() => {
			at = (at + 40) % 2400;
			list.current?.scrollToOffset({ offset: at, animated: false });
		}, 16);
		return () => clearInterval(each);
	}, []);
	return <Shop secret={secret} list={list} />;
}

const SCREENS = {
	shop: Shop,
	answers: Answers,
	colours: Colours,
	bottom: Bottom,
	keypad: Keypad,
	modal: Sheet,
	keyboard: Typing,
	shown: Shown,
	pin: Shop,
	scrolling: Scrolling,
	animating: Moving
};

export function ReplayScreen({ route: { name } }) {
	const [, what, side = 'a'] = /^(.*?)(?:-([ab]))?$/.exec(name);
	const secret = SECRETS[side];
	const Inside = SCREENS[what] ?? Shown;
	return (
		<View style={s.screen}>
			<View style={s.header}>
				<Text style={s.headerText}>Order {secret}</Text>
			</View>
			<Inside secret={secret} side={side} name={name} moves={what === 'moving-shown'} />
		</View>
	);
}

/** In the device log. On the iOS simulator that is out of the test's reach, and it goes to the test itself. */
async function say(what, data) {
	const line = `${what} ${JSON.stringify(data)}`;
	console.log(line);
	if (isIos) await fetch(`${config.shop}/look`, { method: 'POST', body: line }).catch(() => {});
}

/** Nothing outside touches the simulator: AppDelegate.swift does it, where this setting says. */
async function touch(name, taps) {
	for (const [x, y] of taps) {
		const said = `${x} ${y} ${Date.now()}`;
		Settings.set({ touch: said });
		for (let i = 0; i < 20 && Settings.get('touched') !== said; i++) await wait(100);
		if (Settings.get('touched') !== said)
			await say('FITA_LOST', { name, said, touched: Settings.get('touched') });
	}
}

/** Says `FITA_LOOK {"name", "taps", "at"}` in each screen, when the test may look at it and touch it. */
export async function replay(check) {
	for (let i = 0; i < 100 && !navigationRef.isReady(); i++) await wait(50);
	for (const name of REPLAY_ROUTES) {
		const at = Date.now();
		navigationRef.navigate(name);
		await wait(2500);
		const taps = targets[name] ?? [];
		await say('FITA_LOOK', { name, at, taps });
		const left = wait(LOOK_MS);
		if (isIos) {
			await wait(5000);
			await touch(name, taps);
		}
		await left;
		await say('FITA_LEFT', { name, at: Date.now() });
		if (name === 'shop-a') fita.captureError(new TypeError(`cart is empty, password=${SECRETS.a}`));
		await wait(100);
	}
	navigationRef.navigate('home');
	// what was recorded leaves in chunks of 10 s, one each 3 s
	await wait(25_000);
	check('close(10000): true', (await fita.close(10000)) === true);
}

const s = StyleSheet.create({
	screen: { flex: 1, backgroundColor: '#f4f5f7', paddingTop: 40, paddingBottom: 24 },
	header: { height: 56, backgroundColor: '#1f4fd8', justifyContent: 'center', paddingLeft: 16 },
	headerText: { color: '#fff', fontSize: 20, fontWeight: 'bold', fontVariant: ['tabular-nums'] },
	grow: { flex: 1 },
	pad: { padding: 16, gap: 12 },
	tabs: { flexDirection: 'row', backgroundColor: '#fff' },
	tab: { height: 48, alignItems: 'center', justifyContent: 'center' },
	blue: { color: '#1f4fd8' },
	white: { color: '#fff' },
	grey: { color: '#606770' },
	bold: { fontWeight: 'bold' },
	title: { fontSize: 17, color: '#1c1e21', fontVariant: ['tabular-nums'] },
	price: { fontSize: 16, color: '#1b7f3b', fontVariant: ['tabular-nums'] },
	row: {
		flexDirection: 'row',
		gap: 12,
		margin: 8,
		padding: 12,
		borderRadius: 10,
		backgroundColor: '#fff',
		overflow: 'hidden'
	},
	photo: { width: 72, height: 72 },
	field: { minHeight: 48, borderWidth: 1, borderColor: '#606770', backgroundColor: '#fff' },
	pay: {
		height: 52,
		margin: 12,
		borderRadius: 8,
		backgroundColor: '#1f4fd8',
		alignItems: 'center',
		justifyContent: 'center'
	},
	payText: { color: '#fff', fontSize: 16, fontVariant: ['tabular-nums'] },
	option: { flexDirection: 'row', gap: 8, height: 44, alignItems: 'center' },
	ring: {
		width: 22,
		height: 22,
		borderRadius: 11,
		borderWidth: 2,
		borderColor: '#1f4fd8',
		alignItems: 'center',
		justifyContent: 'center'
	},
	dot: { width: 12, height: 12, borderRadius: 6, backgroundColor: '#1f4fd8' },
	line: { flexDirection: 'row', alignItems: 'center' },
	wrap: { flexDirection: 'row', gap: 8 },
	chip: { height: 40, paddingHorizontal: 16, justifyContent: 'center', backgroundColor: '#e3e6ea' },
	chosen: { backgroundColor: '#1f4fd8' },
	bar: { height: 12, backgroundColor: '#e3e6ea' },
	card: { padding: 12, backgroundColor: '#fff', borderWidth: 2, borderColor: '#fff' },
	edged: { borderColor: '#b5533c' },
	keys: { flexDirection: 'row', flexWrap: 'wrap' },
	key: { width: '33.3%', height: 72, alignItems: 'center', justifyContent: 'center' },
	keyText: { fontSize: 28 },
	shade: { flex: 1, backgroundColor: '#0008', justifyContent: 'flex-end' },
	sheet: { backgroundColor: '#fff', padding: 24, gap: 8 },
	cut: { height: 40, overflow: 'hidden', backgroundColor: '#fff' },
	long: { position: 'absolute', top: -300, height: 600, left: 0, right: 0, paddingTop: 300 }
});
