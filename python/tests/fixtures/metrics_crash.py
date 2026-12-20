# The error nobody handles: excepthook and atexit share the same ending, and the process metrics go once.
import fita

fita.init()
fita.metric("orders", 1, type="counter")
fita.metric("orders", 1, type="counter")
raise TypeError("unhandled crash")
