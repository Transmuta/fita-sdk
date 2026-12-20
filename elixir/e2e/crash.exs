# The error that escapes unhandled (e2e/README.md): the process has to exit with 1, as it would
# without the SDK, and the error has to arrive.
FitaSh.init()
Process.sleep(50)
raise ArgumentError, "unhandled crash #{System.get_env("FITA_RELEASE", "")}"
