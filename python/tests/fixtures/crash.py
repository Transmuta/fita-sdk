# The error nobody handles: the SDK sends it, Python writes it to stderr and exits with 1.
import fita

fita.init()


def charge():
    raise TypeError("unhandled crash")


charge()
