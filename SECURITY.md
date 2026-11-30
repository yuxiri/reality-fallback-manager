# Security policy

Supported release series is 0.1.x. Privately report suspected vulnerabilities through the hosting repository's GitHub private vulnerability reporting once it exists. Enable private reporting before making a public release. Until then, contact the person who supplied the distribution through a private channel.

Include the RFM version, distribution, steps, expected behavior and impact. Remove credentials, keys, unredacted Xray configs, raw IPs and unrelated service data from attachments.

Keep root-controlled configuration, certificate sources and HTML within the administrator trust boundary. Verify release archives with independently known SHA-256 values. Keep the operating system, packages and Xray patched. Direct network flooding can exhaust capacity before application-level limits run. See [operational boundaries](docs/operations.md).
