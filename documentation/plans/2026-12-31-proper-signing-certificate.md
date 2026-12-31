# Proper code signing certificate for the Windows app

> **Status:** PENDING. Nothing bought yet. The Windows installer is signed with a
> self signed certificate until this is done.

Researched 2026-12-31. Prices move, so check them again before buying.

## Why

A self signed certificate proves nothing to a PC that has not been told to trust
it. Windows shows "Unknown publisher" and SmartScreen warns. That is fine while
only Sahil installs the app. Before the app is given to anyone else, sign it with
a certificate that Windows already trusts, issued to the Norwegian AS.

## Options

| Option | Cost | Renewal |
|---|---|---|
| **Azure Artifact Signing** (recommended) | About $9.99 a month, so about $120 a year | Microsoft manages the certificates. Keep the subscription and the company validation current. |
| Certum OV | About €209 a year, cloud signing included (reseller comparison, not checked with Certum) | Roughly every 15 months at most |
| SSL.com OV | About $129 a year, possibly plus a hardware token or cloud signing fee | Same |
| Sectigo or DigiCert OV | About $219 a year and up | Same |
| EV | $400 a year and up | Not worth it: it no longer skips the SmartScreen warning |

The 15 month figure comes from resellers, which quote a maximum validity of 458 or
460 days. It has not been checked against the CA/Browser Forum text.

## Recommendation

Azure Artifact Signing (formerly Trusted Signing). It is the cheapest option with
no hardware token, and it works from a script.

- **Norway is eligible.** Microsoft's quickstart lists Norway for organizations
  (Public Trust). Another Microsoft page, "Code signing options", still shows an
  older list without it. The quickstart is the sign up path.
- **SmartScreen can still warn at first**, with every option above. Reputation
  builds up over releases signed by the same publisher.
- **Old releases keep working** after a certificate expires, as long as they were
  signed with a timestamp. The signing script always timestamps.

## Steps

1. [ ] Decide that the app will be shared. Until then this is not needed.
2. [ ] Have ready: the organization number, a website and a monitored personal
   mailbox on a domain the AS owns, a second address on the same domain, and a
   passport or other government ID for the person representing the company.
   Check that the company's public register entry is up to date.
3. [ ] Create a paid Azure subscription (free, trial and sponsored ones are
   reported as not accepted) and an Artifact Signing account.
4. [ ] Submit the organization identity validation (Public). Microsoft states 1 to
   30 business days.
5. [ ] Create a Public Trust certificate profile and give the signing role to the
   account that builds the installer.
6. [ ] Point the signing script at it. All signing goes through
   `scripts/windows/sign.ps1`, so this is the only script that changes.
7. [ ] Build, then check the result on a PC that has never trusted the self signed
   certificate: `signtool verify /pa /v <installer>`.
8. [ ] Remove the self signed certificate from any PC that was told to trust it.

## Sources

- [Code signing options for Windows app developers](https://learn.microsoft.com/windows/apps/package-and-deploy/code-signing-options)
- [Quickstart: Set up Artifact Signing](https://learn.microsoft.com/azure/artifact-signing/quickstart)
- [Artifact Signing FAQ](https://learn.microsoft.com/azure/artifact-signing/faq)
- [Code signing cost comparison](https://costgoat.com/compare/code-signing) (reseller comparison)
- [Artifact Signing compared with SSL.com, DigiCert and Sectigo](https://shattered.io/code-signing-certificate-azure-artifact-signing-vs-ssl-com-digicert-sectigo-2026/) (third party)
- [SSL Dragon code signing prices](https://www.ssldragon.com/ssl-certificates/code-signing/) (reseller)
