# WA-JS link-preview compatibility proof of concept

This folder documents an experimental fix for a conflict between
WA-HQ-PTT, WA-JS 4.7.1, and WhatsApp Desktop link previews.

## Observed problem

With the normal WA-JS bundle injected, pasting a URL could cause the
active WhatsApp chat area to turn grey or disappear.

## Working result

The tested patch:

- Preserves HQ PTT voice-message sending.
- Preserves normal URL previews.
- Does not reload WhatsApp after sending.
- Does not reload after cancelling.
- Adds detailed client-side send errors to helper.log.

## Important

The modified WA-JS bundle is an experimental proof of concept.
A reproducible source-level patch is preferable to permanently
distributing a modified minified bundle.
