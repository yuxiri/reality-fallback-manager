# Changelog

## 0.1.6

- Preserve access through explicitly configured loopback listeners when the central allowlist changes.
- Show separate 3x-ui targets for remote and same-host nodes in central mode.

## 0.1.5

- Put the 3x-ui fields and client SNI at the end of the installation output.

## 0.1.4

- Fix Certbot strict directory checks and migrate directories created by earlier versions.
- Add a wizard option for existing 3x-ui domain certificates.

## 0.1.3

- Let users leave the contact email blank when enabling HTTP-01.

## 0.1.2

- Show HTTP-01 Certbot errors with contact emails and challenge values redacted.

## 0.1.1

- Interactive and unattended HTTP-01 certificate issuance and renewal for domains already pointed at the VPS.
- Online bootstrap can update an existing installation with a verified archive.

## 0.1.0

- Isolated Nginx local and central HTTPS targets, TCP source ACL and concurrency controls, HTTP request limits, static pages and dual-stack listeners.
- DNS-01 Certbot and external certificate support, snapshot validation and rollover, scheduled monitoring.
- CLI and bilingual menu, non-executable configuration, private logs, backups, release staging and rollback.
- Static, isolated integration and real Xray harnesses with a GitHub Actions matrix.
