// The root layout, with the browser SDK (app/fita.js) on every page. The files with JSX are .jsx: the linter reads
// plain JavaScript only.
import { Fita } from './fita.js';

export default function RootLayout({ children }) {
	return (
		<html lang="en">
			<body>
				<Fita />
				{children}
			</body>
		</html>
	);
}
