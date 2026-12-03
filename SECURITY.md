# Security policy

Chroma opens images, layered documents and color profiles that can come from anyone, so it treats every file as
untrusted. Sizes and offsets are checked before they are used, and a damaged file shows an error.

A file that makes Chroma crash, read or write memory it shouldn't, or run code is a security bug. Chroma makes no
network connections, so anything that sends data from your Mac is one too.

## Report a vulnerability

Use **Report a vulnerability** in this repository's **Security** tab. Please don't open a public issue. Include the
file or a way to make it, the steps you took, and your Chroma and macOS versions.

Fixes go into the latest release.
