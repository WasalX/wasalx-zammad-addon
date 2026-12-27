# Security policy

## Supported versions

Security fixes are made on `main` and on the latest published add-on release. The platform repository controls deployment and release promotion.

## Reporting a vulnerability

Use the repository's GitHub **Security** tab and choose **Report a vulnerability**. Keep vulnerability details out of public issues, pull requests, commits, and chat. Include a concise description, affected package version or commit, reproduction steps using synthetic data, and the impact. Do not attach credentials or real customer data.

If private reporting is unavailable, contact the repository owner through an existing private channel and ask for a secure reporting path. Do not test against a live customer or production system.

## Security boundaries

- Extend Zammad only through package-owned code and verified extension points. Never patch or replace Zammad core files.
- Treat identity, authorization, package configuration, uploads, webhooks, and outbound provider calls as trust boundaries. Validate inputs and fail closed when a boundary is uncertain.
- Keep secrets in the deployment environment. Never commit tokens, passwords, private hosts, personal data, or customer records.
- Logs and fixtures must use opaque IDs and synthetic values. Redact credentials and message contents from errors and diagnostics.
- Report suspected exposure of real data or credentials immediately through the private channel so access can be revoked and rotated.
