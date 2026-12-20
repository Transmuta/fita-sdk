//go:build !unix

package fita

// hookSIGTERM: outside Unix there is no way to give the signal back to the process, and the SDK does not take it.
func (c *Client) hookSIGTERM() {
	c.warn("init:sigterm", "HandleSIGTERM only works on Unix; use defer fita.Close(2*time.Second) in main.")
}
